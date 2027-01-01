import AVFAudio
import Foundation
import Speech

protocol SpeechCaptureDriving: Sendable {
    func prepare(with transcriber: SpeechTranscriber) async throws
    func start(
        onEvent: @escaping @Sendable (SpeechRecognitionEvent) -> Void,
        onFailure: @escaping @Sendable (ConversationServiceError) -> Void
    ) async throws
    func stop() async throws
    func cancel() async
}

actor LiveSpeechCaptureDriver: SpeechCaptureDriving {
    private let audioEngine = AVAudioEngine()
    private var engineObserver: AudioEngineConfigurationObserver?
    private let audioTurnService: SmartTurnService?
    private var audioTurnCapture: AudioTurnEndCapture?

    private var inputNode: AVAudioInputNode?
    private var transcriber: SpeechTranscriber?
    private var analyzer: SpeechAnalyzer?
    private var analyzerInputs: AsyncStream<AnalyzerInput>?
    private var sourceFormat: AVAudioFormat?
    private var tapBridge: SpeechTapBridge?
    private var analysisTask: Task<Void, Error>?
    private var resultTask: Task<Void, Error>?
    private var eventHandler: (@Sendable (SpeechRecognitionEvent) -> Void)?
    private var failureHandler: (@Sendable (ConversationServiceError) -> Void)?
    private var runPhase = SpeechCaptureRunPhase()
    private let cancellationCoordinator = SpeechCaptureCancellationCoordinator()
    private var tapInstalled = false

    init(audioTurnService: SmartTurnService? = nil) {
        self.audioTurnService = audioTurnService
    }

    func prepare(with transcriber: SpeechTranscriber) async throws {
        if runPhase.isPrepared { return }
        guard runPhase.canPrepare else {
            throw ConversationServiceError.speechCaptureFailed
        }

        let analyzer = SpeechAnalyzer(
            modules: [transcriber],
            options: .init(
                priority: .userInitiated,
                modelRetention: .lingering
            )
        )
        let inputNode = audioEngine.inputNode
        let sourceFormat = inputNode.outputFormat(forBus: 0)
        guard let analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [transcriber],
            considering: sourceFormat
        ) else {
            throw ConversationServiceError.speechAssetsUnavailable
        }
        let converter = try SpeechAudioConverter(sourceFormat: sourceFormat, analyzerFormat: analyzerFormat)
        let (inputs, inputContinuation) = AsyncStream<AnalyzerInput>.makeStream()
        let tapBridge = SpeechTapBridge(
            converter: converter,
            inputContinuation: inputContinuation,
            onFailure: { [weak self] error in
                Task {
                    await self?.backgroundFailed(error)
                }
            }
        )

        do {
            try await analyzer.prepareToAnalyze(in: analyzerFormat)
        } catch is CancellationError {
            throw ConversationServiceError.cancelled
        } catch {
            throw ConversationServiceError.speechCaptureFailed
        }

        let audioTurnCapture: AudioTurnEndCapture?
        do {
            audioTurnCapture = try await audioTurnService?.makeCapture(
                sourceFormat: sourceFormat,
                onEndpoint: { [weak self] signal in
                    Task { await self?.emit(.audioEnded(signal)) }
                },
                onFailure: { [weak self] _ in
                    Task { await self?.backgroundFailed(.speechEndpointingFailed) }
                }
            )
        } catch is CancellationError {
            throw ConversationServiceError.cancelled
        } catch {
            throw ConversationServiceError.speechEndpointingFailed
        }
        guard !Task.isCancelled, runPhase.canPrepare else {
            audioTurnCapture?.cancel()
            throw ConversationServiceError.cancelled
        }
        self.audioTurnCapture = audioTurnCapture
        self.transcriber = transcriber
        self.analyzer = analyzer
        self.inputNode = inputNode
        self.sourceFormat = sourceFormat
        analyzerInputs = inputs
        self.tapBridge = tapBridge
        runPhase.didPrepare()
    }

    func start(
        onEvent: @escaping @Sendable (SpeechRecognitionEvent) -> Void,
        onFailure: @escaping @Sendable (ConversationServiceError) -> Void
    ) async throws {
        guard runPhase.canStart,
              let inputNode,
              let transcriber,
              let analyzer,
              let analyzerInputs,
              let sourceFormat,
              let tapBridge else {
            throw ConversationServiceError.speechCaptureFailed
        }

        eventHandler = onEvent
        failureHandler = onFailure
        runPhase.didStart()

        let audioTurnCapture = self.audioTurnCapture
        try inputNode.installCaptureTap(format: sourceFormat) { buffer, time in
            // Register new audio before either consumer copies it, while the previous pause is still being scored.
            audioTurnCapture?.consume(buffer, at: ProcessInfo.processInfo.systemUptime)
            tapBridge.consume(AVAudioPCMBuffer(copying: buffer), at: time)
        }
        tapInstalled = true

        analysisTask = Task { [weak self, analyzer, analyzerInputs] in
            do {
                _ = try await analyzer.analyzeSequence(analyzerInputs)
            } catch {
                let mapped = mapSpeechCaptureError(error)
                await self?.backgroundFailed(mapped)
                throw mapped
            }
        }
        resultTask = Task { [weak self, transcriber] in
            do {
                for try await result in transcriber.results {
                    let event = SpeechRecognitionEvent(
                        text: String(result.text.characters),
                        isFinal: result.isFinal
                    )
                    await self?.emit(event)
                }
            } catch {
                let mapped = mapSpeechCaptureError(error)
                await self?.backgroundFailed(mapped)
                throw mapped
            }
        }

        engineObserver = AudioEngineConfigurationObserver(engine: audioEngine) { [weak self] in
            Task { await self?.checkCaptureEngine() }
        }
        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            throw ConversationServiceError.speechCaptureFailed
        }
    }

    private func checkCaptureEngine() {
        guard runPhase.acceptsFailures, engineObserver != nil, !audioEngine.isRunning else { return }
        engineObserver = nil
        backgroundFailed(.speechCaptureFailed)
    }

    func stop() async throws {
        guard runPhase.canFinalize else { return }
        runPhase.beginGracefulFinalization()

        audioTurnCapture?.cancel()
        removeTapIfNeeded()
        audioEngine.stop()
        audioEngine.reset()

        guard let tapBridge, let analyzer else {
            throw ConversationServiceError.speechCaptureFailed
        }
        do {
            try tapBridge.flushAndFinish()
            try await analyzer.finalizeAndFinishThroughEndOfInput()
            if let analysisTask {
                try await analysisTask.value
            }
            if let resultTask {
                try await resultTask.value
            }
            clearRunState()
        } catch {
            throw mapSpeechCaptureError(error)
        }
    }

    func cancel() async {
        runPhase.beginImmediateCancellation()
        await cancellationCoordinator.cancel { [weak self] in
            await self?.performImmediateCancellation()
        }
    }

    private func performImmediateCancellation() async {
        audioTurnCapture?.cancel()
        removeTapIfNeeded()
        audioEngine.stop()
        audioEngine.reset()
        tapBridge?.finishWithoutFlush()
        analysisTask?.cancel()
        resultTask?.cancel()
        if let analyzer {
            await analyzer.cancelAndFinishNow()
        }
        clearRunState()
    }

    private func emit(_ event: SpeechRecognitionEvent) {
        guard runPhase.acceptsEvents else { return }
        eventHandler?(event)
    }

    private func backgroundFailed(_ error: ConversationServiceError) {
        guard runPhase.acceptsFailures else { return }
        failureHandler?(error)
    }

    private func removeTapIfNeeded() {
        engineObserver = nil
        guard tapInstalled else { return }
        inputNode?.removeTap(onBus: 0)
        tapInstalled = false
    }

    private func clearRunState() {
        audioTurnCapture?.cancel()
        audioTurnCapture = nil
        inputNode = nil
        transcriber = nil
        analyzer = nil
        analyzerInputs = nil
        sourceFormat = nil
        tapBridge = nil
        analysisTask = nil
        resultTask = nil
        eventHandler = nil
        failureHandler = nil
        runPhase.finish()
    }
}

extension AVAudioNode {
    func installCaptureTap(
        format: AVAudioFormat,
        consume: @escaping @Sendable (AVReadOnlyAudioPCMBuffer, AVAudioTime) -> Void
    ) throws(ConversationServiceError) {
        do {
            try installAudioTap(onBus: 0, bufferSize: 1_024, format: format, tapProvider: consume)
        } catch {
            throw .speechCaptureFailed
        }
    }
}

private final class SpeechTapBridge: @unchecked Sendable {
    private let lock = NSLock()
    private let converter: SpeechAudioConverter
    private let inputContinuation: AsyncStream<AnalyzerInput>.Continuation
    private let onFailure: @Sendable (ConversationServiceError) -> Void
    private var isAcceptingBuffers = true
    private var didFinishInput = false
    private var didFail = false

    init(
        converter: SpeechAudioConverter,
        inputContinuation: AsyncStream<AnalyzerInput>.Continuation,
        onFailure: @escaping @Sendable (ConversationServiceError) -> Void
    ) {
        self.converter = converter
        self.inputContinuation = inputContinuation
        self.onFailure = onFailure
    }

    func consume(_ buffer: AVAudioPCMBuffer, at time: AVAudioTime?) {
        var failure: ConversationServiceError?
        lock.lock()
        if isAcceptingBuffers {
            do {
                for chunk in try converter.convert(buffer, at: time) {
                    _ = inputContinuation.yield(chunk.analyzerInput)
                }
            } catch {
                isAcceptingBuffers = false
                didFail = true
                finishInputLocked()
                failure = .speechCaptureFailed
            }
        }
        lock.unlock()

        if let failure {
            onFailure(failure)
        }
    }

    func flushAndFinish() throws {
        lock.lock()
        defer { lock.unlock() }
        guard !didFail else {
            throw ConversationServiceError.speechCaptureFailed
        }
        guard isAcceptingBuffers else {
            finishInputLocked()
            return
        }
        isAcceptingBuffers = false
        do {
            for chunk in try converter.flush() {
                _ = inputContinuation.yield(chunk.analyzerInput)
            }
            finishInputLocked()
        } catch {
            finishInputLocked()
            throw ConversationServiceError.speechCaptureFailed
        }
    }

    func finishWithoutFlush() {
        lock.withLock {
            isAcceptingBuffers = false
            finishInputLocked()
        }
    }

    private func finishInputLocked() {
        guard !didFinishInput else { return }
        didFinishInput = true
        inputContinuation.finish()
    }
}

struct SpeechCaptureRunPhase: Sendable {
    private enum State: Equatable, Sendable {
        case idle
        case prepared
        case running
        case gracefullyFinalizing
        case immediatelyCancelling
        case finished
    }

    private var state: State = .idle

    var canPrepare: Bool {
        state == .idle
    }

    var isPrepared: Bool {
        state == .prepared
    }

    var canStart: Bool {
        state == .prepared
    }

    var canFinalize: Bool {
        state == .running
    }

    var acceptsEvents: Bool {
        state == .running || state == .gracefullyFinalizing
    }

    var acceptsFailures: Bool {
        state == .running
    }

    mutating func didPrepare() {
        guard state == .idle else { return }
        state = .prepared
    }

    mutating func didStart() {
        guard state == .prepared else { return }
        state = .running
    }

    mutating func beginGracefulFinalization() {
        guard state == .running else { return }
        state = .gracefullyFinalizing
    }

    mutating func beginImmediateCancellation() {
        guard state != .finished else { return }
        state = .immediatelyCancelling
    }

    mutating func finish() {
        state = .finished
    }
}

actor SpeechCaptureCancellationCoordinator {
    private var cancellationTask: Task<Void, Never>?

    func cancel(
        operation: @escaping @Sendable () async -> Void
    ) async {
        if let cancellationTask {
            await cancellationTask.value
            return
        }

        let task = Task {
            await operation()
        }
        cancellationTask = task
        await task.value
    }
}

func mapSpeechCaptureError(_ error: any Error) -> ConversationServiceError {
    ConversationServiceError(error, otherwise: .speechCaptureFailed)
}
