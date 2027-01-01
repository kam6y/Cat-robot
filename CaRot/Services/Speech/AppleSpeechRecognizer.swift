import Foundation

actor AppleSpeechRecognizer: SpeechRecognizing {
    private struct Preparation {
        let id: UUID
        let driver: any SpeechCaptureDriving
        let task: Task<Void, Error>
    }

    private struct PreparedCapture {
        let preparationID: UUID
        let driver: any SpeechCaptureDriving
    }

    private struct RunningCapture {
        let id: UUID
        let preparationID: UUID
        let driver: any SpeechCaptureDriving
        let output: SpeechCaptureOutputGate
        let startTask: Task<Void, Error>
    }

    private enum State {
        case unprepared
        case preparing(Preparation)
        case prepared(PreparedCapture)
        case starting(RunningCapture)
        case running(RunningCapture)
        case stopping(UUID)
        case shuttingDown(UUID)
    }

    private let assetPreparer: SpeechAssetPreparer
    private let driverFactory: @Sendable () -> any SpeechCaptureDriving
    private var state: State = .unprepared
    private var shutdownOwnedPreparationIDs: Set<UUID> = []
    private var startTeardownOwnership = SpeechStartTeardownOwnership()
    private var failureOwnedStarts: [UUID: ConversationServiceError] = [:]
    private var lifecycleWaiters: [UUID: [CheckedContinuation<Void, Never>]] = [:]

    init(assetPreparer: SpeechAssetPreparer = SpeechAssetPreparer(),
         audioTurnService: SmartTurnService? = nil) {
        self.assetPreparer = assetPreparer
        driverFactory = {
            LiveSpeechCaptureDriver(audioTurnService: audioTurnService)
        }
    }

    init(
        assetPreparer: SpeechAssetPreparer = SpeechAssetPreparer(),
        driverFactory: @escaping @Sendable () -> any SpeechCaptureDriving
    ) {
        self.assetPreparer = assetPreparer
        self.driverFactory = driverFactory
    }

    func prepare() async throws {
        _ = try await preparedDriver()
    }

    func start() async throws -> AsyncThrowingStream<SpeechRecognitionEvent, Error> {
        switch state {
        case .starting, .running, .stopping, .shuttingDown:
            throw ConversationServiceError.speechCaptureAlreadyRunning
        case .unprepared, .preparing, .prepared:
            break
        }

        let prepared = try await preparedDriver()
        if case .shuttingDown = state {
            throw ConversationServiceError.cancelled
        }
        guard case .prepared(let current) = state,
              current.preparationID == prepared.preparationID else {
            throw ConversationServiceError.speechCaptureAlreadyRunning
        }

        let id = UUID()
        let (stream, continuation) = AsyncThrowingStream<SpeechRecognitionEvent, Error>.makeStream()
        let output = SpeechCaptureOutputGate(continuation: continuation)
        continuation.onTermination = { [weak self] termination in
            guard case .cancelled = termination else { return }
            Task {
                await self?.consumerTerminated(captureID: id)
            }
        }
        let startTask = Task {
            try await prepared.driver.start(
                onEvent: { event in
                    output.yield(event)
                },
                onFailure: { [weak self] error in
                    Task {
                        await self?.captureFailed(error, captureID: id)
                    }
                }
            )
        }
        let capture = RunningCapture(
            id: id,
            preparationID: prepared.preparationID,
            driver: prepared.driver,
            output: output,
            startTask: startTask
        )
        state = .starting(capture)

        let startResult = await startTask.result
        if let failure = failureOwnedStarts.removeValue(forKey: id) {
            await waitForLifecycle(id)
            throw failure
        }
        if let lifecycleID = startTeardownOwnership.takeLifecycleID(forStartID: id) {
            await waitForLifecycle(lifecycleID)
            throw ConversationServiceError.cancelled
        }

        switch startResult {
        case .success:
            guard case .starting(let active) = state,
                  active.id == id else {
                throw ConversationServiceError.cancelled
            }
            state = .running(capture)
            return stream
        case .failure(let error):
            let mappedError = mapSpeechCaptureError(error)
            guard case .starting(let active) = state,
                  active.id == id else {
                throw mappedError
            }
            await handleStartFailure(
                mappedError,
                capture: capture
            )
            throw mappedError
        }
    }

    func stop() async {
        switch state {
        case .unprepared:
            return
        case .stopping(let id), .shuttingDown(let id):
            await waitForLifecycle(id)
        case .preparing(let preparation):
            let lifecycleID = UUID()
            state = .stopping(lifecycleID)
            preparation.task.cancel()
            _ = await preparation.task.result
            await preparation.driver.cancel()
            completeLifecycle(lifecycleID)
        case .prepared(let prepared):
            let lifecycleID = UUID()
            state = .stopping(lifecycleID)
            await prepared.driver.cancel()
            completeLifecycle(lifecycleID)
        case .starting(let capture):
            state = .stopping(capture.id)
            startTeardownOwnership.record(
                lifecycleID: capture.id,
                forStartID: capture.id
            )
            let startResult = await capture.startTask.result
            await stopCapture(capture, startResult: startResult)
            completeLifecycle(capture.id)
        case .running(let capture):
            state = .stopping(capture.id)
            await stopCapture(capture)
            completeLifecycle(capture.id)
        }
    }

    func shutdown() async {
        waitForActiveLifecycle: while true {
            switch state {
            case .stopping(let id):
                await waitForLifecycle(id)
            case .shuttingDown(let id):
                await waitForLifecycle(id)
                return
            case .unprepared, .preparing, .prepared, .starting, .running:
                break waitForActiveLifecycle
            }
        }

        let shutdownID = UUID()
        switch state {
        case .starting(let capture):
            state = .shuttingDown(shutdownID)
            startTeardownOwnership.record(
                lifecycleID: shutdownID,
                forStartID: capture.id
            )
            let startResult = await capture.startTask.result
            await stopCapture(capture, startResult: startResult)
        case .running(let capture):
            state = .shuttingDown(shutdownID)
            await stopCapture(capture)
        case .prepared(let prepared):
            state = .shuttingDown(shutdownID)
            await prepared.driver.cancel()
        case .preparing(let preparation):
            state = .shuttingDown(shutdownID)
            shutdownOwnedPreparationIDs.insert(preparation.id)
            preparation.task.cancel()
            if case .success = await preparation.task.result {
                await preparation.driver.cancel()
            }
        case .unprepared:
            state = .shuttingDown(shutdownID)
        case .stopping, .shuttingDown:
            return
        }

        await assetPreparer.releaseReservation()
        completeLifecycle(shutdownID)
    }

    private func preparedDriver() async throws -> PreparedCapture {
        switch state {
        case .prepared(let prepared):
            return prepared
        case .preparing(let preparation):
            return try await resolvePreparation(preparation)
        case .running(let capture), .starting(let capture):
            return PreparedCapture(
                preparationID: capture.preparationID,
                driver: capture.driver
            )
        case .stopping, .shuttingDown:
            throw ConversationServiceError.speechCaptureAlreadyRunning
        case .unprepared:
            break
        }

        let preparationID = UUID()
        let driver = driverFactory()
        let task = Task {
            let transcriber = try await assetPreparer.makePreparedTranscriber()
            try await driver.prepare(with: transcriber)
        }
        let preparation = Preparation(
            id: preparationID,
            driver: driver,
            task: task
        )
        state = .preparing(preparation)
        return try await resolvePreparation(preparation)
    }

    private func resolvePreparation(
        _ preparation: Preparation
    ) async throws -> PreparedCapture {
        let result = await withTaskCancellationHandler {
            await preparation.task.result
        } onCancel: {
            preparation.task.cancel()
        }
        guard !Task.isCancelled else { throw ConversationServiceError.cancelled }
        guard !shutdownOwnedPreparationIDs.contains(preparation.id) else {
            throw ConversationServiceError.cancelled
        }
        switch result {
        case .success:
            let prepared = PreparedCapture(
                preparationID: preparation.id,
                driver: preparation.driver
            )
            switch state {
            case .preparing(let active) where active.id == preparation.id:
                state = .prepared(prepared)
                return prepared
            case .prepared(let active) where active.preparationID == preparation.id:
                return active
            case .running(let active) where active.preparationID == preparation.id,
                 .starting(let active) where active.preparationID == preparation.id:
                return prepared
            default:
                throw ConversationServiceError.cancelled
            }
        case .failure(let error):
            if case .preparing(let active) = state,
               active.id == preparation.id {
                state = .unprepared
            }
            throw mapSpeechCaptureError(error)
        }
    }

    private func handleStartFailure(
        _ error: ConversationServiceError,
        capture: RunningCapture
    ) async {
        switch state {
        case .starting(let active) where active.id == capture.id,
             .running(let active) where active.id == capture.id:
            state = .stopping(capture.id)
            capture.output.beginImmediateCancellation()
            capture.output.finish(throwing: error)
            await capture.driver.cancel()
            completeLifecycle(capture.id)
        case .stopping(let id) where id == capture.id:
            await waitForLifecycle(id)
        case .shuttingDown(let id):
            await waitForLifecycle(id)
        default:
            break
        }
    }

    private func captureFailed(
        _ error: ConversationServiceError,
        captureID: UUID
    ) async {
        switch state {
        case .starting(let capture) where capture.id == captureID:
            state = .stopping(captureID)
            failureOwnedStarts[captureID] = error
            capture.output.beginImmediateCancellation()
            capture.output.finish(throwing: error)
            _ = await capture.startTask.result
            await capture.driver.cancel()
            completeLifecycle(captureID)
        case .running(let capture) where capture.id == captureID:
            state = .stopping(captureID)
            capture.output.beginImmediateCancellation()
            capture.output.finish(throwing: error)
            await capture.driver.cancel()
            completeLifecycle(captureID)
        case .stopping(let id) where id == captureID:
            await waitForLifecycle(id)
        default:
            break
        }
    }

    private func consumerTerminated(captureID: UUID) async {
        guard case .running(let capture) = state,
              capture.id == captureID else { return }
        state = .stopping(captureID)
        capture.output.beginImmediateCancellation()
        await capture.driver.cancel()
        completeLifecycle(captureID)
    }

    private func waitForLifecycle(_ id: UUID) async {
        guard ownsLifecycle(id) else { return }
        await withCheckedContinuation { continuation in
            lifecycleWaiters[id, default: []].append(continuation)
        }
    }

    private func stopCapture(
        _ capture: RunningCapture,
        startResult: Result<Void, Error>? = nil
    ) async {
        if let startResult, case .failure(let error) = startResult {
            capture.output.beginImmediateCancellation()
            await capture.driver.cancel()
            capture.output.finish(throwing: mapSpeechCaptureError(error))
            return
        }

        do {
            try await capture.driver.stop()
            capture.output.finish()
        } catch {
            capture.output.beginImmediateCancellation()
            await capture.driver.cancel()
            capture.output.finish(throwing: mapSpeechCaptureError(error))
        }
    }

    private func completeLifecycle(_ id: UUID) {
        guard ownsLifecycle(id) else { return }
        state = .unprepared
        let waiters = lifecycleWaiters.removeValue(forKey: id) ?? []
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func ownsLifecycle(_ id: UUID) -> Bool {
        switch state {
        case .stopping(let activeID), .shuttingDown(let activeID):
            return activeID == id
        case .unprepared, .preparing, .prepared, .starting, .running:
            return false
        }
    }
}

struct SpeechStartTeardownOwnership: Sendable {
    private var lifecycleIDsByStartID: [UUID: UUID] = [:]

    mutating func record(
        lifecycleID: UUID,
        forStartID startID: UUID
    ) {
        lifecycleIDsByStartID[startID] = lifecycleID
    }

    mutating func takeLifecycleID(forStartID startID: UUID) -> UUID? {
        lifecycleIDsByStartID.removeValue(forKey: startID)
    }
}

private final class SpeechCaptureOutputGate: @unchecked Sendable {
    private enum State: Equatable {
        case running
        case immediatelyCancelling
        case finished
    }

    private let lock = NSLock()
    private let continuation: AsyncThrowingStream<SpeechRecognitionEvent, Error>.Continuation
    private var state: State = .running

    init(
        continuation: AsyncThrowingStream<SpeechRecognitionEvent, Error>.Continuation
    ) {
        self.continuation = continuation
    }

    func yield(_ event: SpeechRecognitionEvent) {
        lock.withLock {
            guard state == .running else { return }
            _ = continuation.yield(event)
        }
    }

    func beginImmediateCancellation() {
        lock.withLock {
            guard state != .finished else { return }
            state = .immediatelyCancelling
        }
    }

    func finish(throwing error: (any Error)? = nil) {
        lock.withLock {
            guard state != .finished else { return }
            state = .finished
            continuation.finish(throwing: error)
        }
    }
}
