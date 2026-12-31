import Foundation
import OSLog

enum MotionTracePoint: String, Sendable {
    case reserved, speechStarted, eligible, sent, startObserved, completed, discarded
}
enum MotionTraceResult: String, Sendable {
    case success, reserved, unavailable, invalidArguments, invalidated, budgetExceeded, noStart, completionTimedOut, sendFailed
}
struct MotionTraceEvent: Sendable {
    let turn: MotionTurnID?
    let cycle: UUID?
    let point: MotionTracePoint
    let at: TimeInterval
    let result: MotionTraceResult?
    let speechToSend: TimeInterval?
    let previousCycleWait: TimeInterval?
}

struct OSMotionTraceSink {
    private let logger = Logger(subsystem: "com.kamby.CatRobot", category: "RobotMotion")
    func record(_ event: MotionTraceEvent) {
        logger.info("motion turn=\(event.turn?.rawValue.uuidString ?? "-", privacy: .public) cycle=\(event.cycle?.uuidString ?? "-", privacy: .public) point=\(event.point.rawValue, privacy: .public) at=\(event.at) result=\(event.result?.rawValue ?? "-", privacy: .public) speechToSend=\(event.speechToSend ?? -1) previousCycleWait=\(event.previousCycleWait ?? -1)")
    }
}

@MainActor
final class MotionCoordinator: RobotMotionControlling {
    private struct PlannedCycle {
        let id = UUID()
        let request: RobotMotionRequest
        let ordinal: Int
        var predicted: TimeInterval
    }
    private struct Turn {
        let id: MotionTurnID
        var valid = true
        var speechAt: TimeInterval?
        var speechDone = false
        var generationDone = false
        var accepted = 0
        var completedSeconds: TimeInterval = 0
        var pending: [PlannedCycle] = []
        var waitingSince: TimeInterval?
        var cycleWait: TimeInterval = 0
    }
    private struct RunningCycle {
        let plan: PlannedCycle
        let turn: MotionTurnID
        let token: UUID
        let command: RobotCommand
        let admittedStatusVersion: UInt64
        let requiresStart: Bool
        let speechAt: TimeInterval?
        let previousWait: TimeInterval
        var writtenAt: TimeInterval?
        var startedAt: TimeInterval?
    }
    private struct StrengthAttempt: Equatable { let connection: UUID; let strength: RobotMotionStrength }
    /// One asynchronous operation. A replaced or cancelled operation finds another ticket and leaves the state alone.
    private struct PendingOperation { let id: UUID; let task: Task<Void, Never> }
    private struct AutomaticMotion { let kind: AutomaticMotionKind; let token: UUID; let task: Task<Void, Never> }
    private struct StrengthUpdate {
        let token: UUID
        let task: Task<Void, Never>
        var isReading = false
        var wasCancelled = false
    }

    private let link: any RobotLinkControlling
    private let clock: any RobotClock
    private let preferences: RobotPreferences
    private let trace: @MainActor @Sendable (MotionTraceEvent) -> Void
    private var snapshot: RobotLinkSnapshot
    private var statusVersion: UInt64 = 0
    private var mode: RobotControlMode = .conversation
    private var phase: ConversationPhase = .paused
    private var turn: Turn?
    private var active: RunningCycle?
    private var nextTiltLeft = true
    private var observer: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var sending: Task<Void, Never>?
    private var resynchronization: PendingOperation?
    private var automatic: AutomaticMotion?
    private var trackingState: RobotTrackingState = .disabled
    private var automaticOwnerConnection: UUID?
    private var automaticOwnerToken: UUID?
    private var yawnOwnerToken: UUID?
    private var lastTrackingCommand: RobotCommand?
    private var lastTrackingWriteAt = -TimeInterval.infinity
    private var lastTrackingAttemptAt = -TimeInterval.infinity
    private var trackingReturnIssued = false
    private var automaticMotionSuspended = false
    private var strengthUpdate: StrengthUpdate?
    private var failedStrength: StrengthAttempt?
    private var stopping: PendingOperation?
    private var restSince: TimeInterval?
    private var powerOffIssued = false
    private var powerOff: PendingOperation?

    init(link: any RobotLinkControlling, clock: any RobotClock, preferences: RobotPreferences,
         trace: @escaping @MainActor @Sendable (MotionTraceEvent) -> Void = { OSMotionTraceSink().record($0) }) {
        self.link = link
        self.clock = clock
        self.preferences = preferences
        self.trace = trace
        snapshot = link.snapshot
        let updates = link.updates()
        observer = Task { [weak self] in
            for await _ in updates {
                guard !Task.isCancelled else { return }
                self?.refreshLinkState()
            }
        }
        updateTimer()
        service()
    }

    deinit {
        observer?.cancel(); timer?.cancel(); sending?.cancel(); automatic?.task.cancel()
        strengthUpdate?.task.cancel(); stopping?.task.cancel(); powerOff?.task.cancel(); resynchronization?.task.cancel()
    }

    func beginTurn(_ id: MotionTurnID) {
        refreshLinkState()
        guard turn?.id != id else { return }
        if active?.writtenAt == nil { discardActive() }
        turn = Turn(id: id)
    }

    func reserve(_ request: RobotMotionRequest, for id: MotionTurnID) -> MotionReservationResult {
        refreshLinkState()
        guard turn?.id == id else { return rejected(.invalidated, for: id) }
        if case .background = mode { return rejected(.invalidated, for: id) }
        guard mode == .conversation else { return rejected(.unavailable, for: id) }
        guard turn?.valid == true else { return rejected(.invalidated, for: id) }
        guard ready, let limits = snapshot.limits, let status = snapshot.status else { return rejected(.unavailable, for: id) }
        guard (1...3).contains(request.repeats) else { return rejected(.invalidArguments, for: id) }
        let repeats = request.effectiveRepeats
        var expectedStatus = status
        if let pending = turn?.pending.last { expectedStatus = restAfter(command(for: pending.request, current: status), current: status) }
        else if let active { expectedStatus = restAfter(active.command, current: status) }
        var count = 0
        for _ in 0..<repeats {
            let predicted = estimate(request, limits: limits, current: expectedStatus)
            let inFlight = active?.turn == id ? max(active!.plan.predicted, clock.now - (active!.writtenAt ?? clock.now)) : 0
            let reserved = turn!.pending.reduce(0) { $0 + $1.predicted }
            let total = turn!.completedSeconds + inFlight + reserved + predicted
            guard turn!.accepted == 0 || total <= 4 + 0.000_001 else { break }
            turn!.accepted += 1
            turn!.pending.append(.init(request: request, ordinal: turn!.accepted, predicted: predicted))
            count += 1
            expectedStatus = restAfter(command(for: request, current: expectedStatus), current: expectedStatus)
        }
        guard count > 0 else {
            record(.reserved, turn: id, result: .budgetExceeded)
            return .budgetExceeded
        }
        if turn?.speechAt != nil || request.startsBeforeSpeech, active != nil, turn?.waitingSince == nil { turn?.waitingSince = clock.now }
        record(.reserved, turn: id, result: .reserved)
        cancelAuto()
        service()
        return .reserved(cycles: count)
    }

    func speechStarted(_ id: MotionTurnID) {
        refreshLinkState()
        guard turn?.id == id, turn?.valid == true, turn?.speechAt == nil else { return }
        turn?.speechAt = clock.now
        if active != nil { turn?.waitingSince = clock.now }
        record(.speechStarted, turn: id)
        cancelAuto()
        resetPowerOff()
        service()
    }

    func speechFinished(_ id: MotionTurnID) {
        refreshLinkState()
        guard turn?.id == id else { return }
        turn?.speechDone = true
        closeFinishedTurn()
    }

    func generationFinished(_ id: MotionTurnID, outcome: MotionGenerationOutcome) {
        refreshLinkState()
        guard turn?.id == id, turn?.valid == true else { return }
        switch outcome {
        case .success: turn?.generationDone = true; closeFinishedTurn()
        case .failed: cancelTurn(id, reason: .fallback)
        }
    }

    func cancelTurn(_ id: MotionTurnID, reason: MotionCancellationReason) {
        refreshLinkState()
        // Cancellation from a retired playback worker cannot interrupt a newer turn or its handoff cycle.
        guard turn?.id == id else { return }
        invalidateTurn()
        let hadAutonomousMotion = automatic != nil || ownsTracking
        cancelAuto()
        resetPowerOff()
        if case .playbackCancelled = reason, preservesStartedCycle {
            if active?.writtenAt == nil { discardActive() }
            return
        }
        let wasRunning = active?.turn == id
        if wasRunning { discardActive() }
        switch reason {
        case .background, .linkLost: break
        default: if wasRunning || hadAutonomousMotion { sendStop() }
        }
    }

    func setControlMode(_ mode: RobotControlMode) {
        refreshLinkState()
        guard self.mode != mode else { return }
        self.mode = mode
        cancelAuto()
        resetPowerOff()
        switch mode {
        case .background: stopAll(reason: .background)
        case .settings, .calibration, .inactive:
            trackingState = .disabled
            settleOwnedAutomaticMotion()
            invalidateTurn()
            if active?.writtenAt == nil { discardActive() }
            if mode != .settings, let update = strengthUpdate, !update.isReading {
                strengthUpdate?.wasCancelled = true
                link.invalidate(update.token)
            }
        case .conversation: break
        }
        service()
    }

    func setConversationPhase(_ phase: ConversationPhase) {
        refreshLinkState()
        self.phase = phase
        if !isWaiting { cancelDecorativeMotion() }
        if !permitsTrackingPhase, automatic?.kind == .tracking { cancelAuto(); settleOwnedAutomaticMotion() }
        service()
    }

    /// The app's face planner owns quiet intervals; tracking remains autonomous.
    /// Admit a cue only now. Rejected cues are not saved for later.
    func requestIdleFaceMotion(yaw: Double, pitch: Double) {
        guard yaw.isFinite, pitch.isFinite else { return }
        refreshLinkState()
        guard mode == .conversation, isWaiting, atRest,
              preferences.idleEnabled, !automaticMotionSuspended,
              automatic == nil, !hasPriorityWork, let status = snapshot.status else { return }
        if preferences.trackingEnabled {
            switch trackingState {
            case .following, .holding, .returnToCenter: return
            case .disabled, .searching: break
            }
        }
        clearAutomaticOwnership()
        startColumn(.idle(from: status.pose, yaw: yaw, pitch: pitch))
    }

    func requestYawnMotion(pitch: Double) {
        guard pitch.isFinite else { return }
        refreshLinkState()
        guard mode == .conversation, isWaiting, canReplacePose,
              preferences.idleEnabled, !automaticMotionSuspended, !hasPriorityWork,
              automatic?.kind != .yawn, automatic?.kind != .acknowledgement,
              let status = snapshot.status,
              let column = AutomaticMotionColumn.yawn(from: status.pose, pitch: pitch) else { return }
        // Keep the previous written owner until the yawn writes, so an early cancellation can settle it.
        cancelAuto()
        if trackingState == .returnToCenter { trackingReturnIssued = false }
        yawnOwnerToken = startColumn(column)
    }

    func cancelIdleFaceMotion() {
        // A tracking write may already be replacing the last idle ownership ticket.
        // The face must never cancel that higher-priority task while it waits to send.
        guard automatic?.kind == .idle || automatic?.kind == .yawn
                || (automatic == nil && (ownsIdle || ownsYawn)) else { return }
        cancelAuto()
        settleOwnedAutomaticMotion(includingIdle: true)
    }

    /// Stop a running face-driven column: a yawn settles the pose it owns, an ordinary idle column just stops.
    private func cancelDecorativeMotion() {
        switch automatic?.kind {
        case .yawn: cancelIdleFaceMotion()
        case .idle: cancelAuto()
        default: break
        }
    }

    func utteranceConfirmed() {
        refreshLinkState()
        guard mode == .conversation, atRest || ownsTracking, !hasPriorityWork, !automaticMotionSuspended,
              let status = snapshot.status else { return }
        // A brief detection gap must not turn an acknowledgement into a trip to neutral.
        if preferences.trackingEnabled {
            guard let column = AutomaticMotionColumn.trackedAcknowledgement(from: status.pose) else { return }
            cancelAuto()
            startColumn(column)
        } else {
            guard atRest else { return }
            cancelAuto()
            clearAutomaticOwnership()
            startColumn(.neutralAcknowledgement(from: status.pose))
        }
    }

    func stopAll(reason: MotionCancellationReason) {
        let hadMotion = active != nil || automatic != nil || ownsTracking
        invalidateTurn()
        discardActive()
        cancelAuto()
        resetPowerOff()
        trackingState = .disabled
        clearAutomaticOwnership()
        trackingReturnIssued = false
        lastTrackingWriteAt = -.infinity
        lastTrackingAttemptAt = -.infinity
        switch reason {
        case .background, .linkLost:
            resynchronization?.task.cancel(); resynchronization = nil
            if case .background = reason { mode = .background }
            if let update = strengthUpdate { link.invalidate(update.token); update.task.cancel() }
            strengthUpdate = nil
            if let stop = stopping { link.invalidate(stop.id); stop.task.cancel() }
            stopping = nil
        case .userStop, .newConversation: sendStop()
        default: if hadMotion { sendStop() }
        }
    }

    func setTrackingState(_ state: RobotTrackingState) {
        refreshLinkState()
        if case let .following(target) = state {
            guard target.yaw.isFinite, target.pitch.isFinite, target.validUntil.isFinite,
                  target.validUntil > clock.now else {
                setTrackingState(.holding)
                return
            }
        }
        let enteringHold = state == .holding && trackingState != .holding
        if state != .returnToCenter { trackingReturnIssued = false }
        trackingState = state
        // Keep the newest camera state, but let the yawn finish before tracking sends again.
        if automatic?.kind == .yawn { return }
        let interruptsIdle: Bool
        switch state {
        case .following, .holding, .returnToCenter: interruptsIdle = true
        case .disabled, .searching: interruptsIdle = false
        }
        if automatic?.kind == .tracking || (automatic?.kind == .idle && interruptsIdle) { cancelAuto() }
        if state == .disabled || (enteringHold && automatic?.kind != .acknowledgement) {
            settleOwnedAutomaticMotion(includingIdle: enteringHold)
        }
        service()
    }

    func setAutomaticMotionSuspended(_ suspended: Bool) {
        refreshLinkState()
        guard automaticMotionSuspended != suspended else { return }
        automaticMotionSuspended = suspended
        if suspended { cancelAuto(); settleOwnedAutomaticMotion() }
        service()
    }

    private var ownsTracking: Bool { ownsAutomaticMotion && snapshot.automaticWrite?.priority == .tracking }
    private var ownsIdle: Bool { ownsAutomaticMotion && snapshot.automaticWrite?.priority == .idleMotion }
    private var ownsYawn: Bool { ownsAutomaticMotion && automaticOwnerToken == yawnOwnerToken }
    private var ownsAutomaticMotion: Bool {
        ready && automaticOwnerConnection != nil && automaticOwnerConnection == snapshot.connectionID
            && automaticOwnerToken != nil && automaticOwnerToken == snapshot.automaticWrite?.token
            && snapshot.status?.isFreeOfOwnedMotion == true
    }

    private func clearAutomaticOwnership() {
        automaticOwnerConnection = nil
        automaticOwnerToken = nil
        yawnOwnerToken = nil
        lastTrackingCommand = nil
    }

    private func settleOwnedAutomaticMotion(includingIdle: Bool = false) {
        guard ownsTracking || (includingIdle && ownsIdle), active == nil, let owner = automaticOwnerToken else {
            clearAutomaticOwnership()
            return
        }
        cancelAuto()
        startSettling(replacing: owner)
    }

    private var ready: Bool { resynchronization == nil && snapshot.isMotionReady(at: clock.now) }
    private var atRest: Bool { ready && snapshot.status?.isAtRest == true }
    /// The head is still, or moves only under an automatic write that another one may replace.
    private var canReplacePose: Bool { atRest || ownsTracking || ownsIdle }
    private var hasCommandInFlight: Bool { active != nil || strengthUpdate != nil || stopping != nil }
    /// A requested gesture, a strength update or STOP goes before any automatic motion.
    private var hasPriorityWork: Bool { hasCommandInFlight || turn?.pending.isEmpty == false }
    private var isWaiting: Bool { phase == .idle || phase == .listening }
    private var permitsTrackingPhase: Bool { phase.permitsFaceTracking }
    private var preservesStartedCycle: Bool {
        switch mode { case .settings, .calibration, .inactive: true; default: false }
    }
    private var freshTracking: RobotTrackingTarget? {
        guard case let .following(target) = trackingState, target.validUntil > clock.now else { return nil }
        return target
    }

    private func refreshLinkState() {
        let current = link.snapshot
        if current != snapshot { receive(current) }
    }

    private func rejected(_ result: MotionReservationResult, for id: MotionTurnID) -> MotionReservationResult {
        let traceResult: MotionTraceResult
        switch result {
        case .unavailable: traceResult = .unavailable
        case .invalidArguments: traceResult = .invalidArguments
        default: traceResult = .invalidated
        }
        record(.reserved, turn: id, result: traceResult)
        return result
    }

    private func updateTimer() {
        guard snapshot.state == .connected else {
            timer?.cancel()
            timer = nil
            return
        }
        guard timer == nil else { return }
        timer = Task { [weak self, clock] in
            do {
                while !Task.isCancelled {
                    try await clock.sleep(until: clock.now + 0.05)
                    self?.tick()
                }
            } catch { }
        }
    }

    private func receive(_ next: RobotLinkSnapshot) {
        let connectionChanged = snapshot.connectionID != next.connectionID
        if next.wakeMotionDeadline > snapshot.wakeMotionDeadline {
            // Do not replay an earlier gesture when speech or a pending limits read finally starts.
            turn?.pending.removeAll()
            turn?.waitingSince = nil
            cancelAuto()
            trackingState = .disabled
        }
        let newStatus = snapshot.status != next.status || snapshot.statusReceivedAt != next.statusReceivedAt
        snapshot = next
        updateTimer()
        if let write = next.automaticWrite, let automatic, write.token == automatic.token, automatic.kind != .settling {
            automaticOwnerConnection = next.connectionID
            automaticOwnerToken = write.token
            if write.priority == .tracking {
                lastTrackingCommand = write.command
                lastTrackingWriteAt = write.at
            }
        }
        if newStatus { statusVersion &+= 1 }
        if connectionChanged { failedStrength = nil }
        if connectionChanged || next.state != .connected || !next.motionAvailable {
            stopAll(reason: .linkLost)
        }
        if newStatus { processActiveStatus() }
        service()
    }

    private func tick() {
        refreshLinkState()
        if let active, let written = active.writtenAt {
            if active.startedAt == nil, clock.now - written >= 1 - 0.000_001 {
                record(.discarded, turn: active.turn, cycle: active.plan.id, result: .noStart)
                if turn?.id == active.turn { invalidateTurn() }
                discardActive()
            } else if active.startedAt != nil,
                      clock.now - written >= min(active.plan.predicted + 2, 20) - 0.000_001 {
                resynchronizeAfterTimeout(active)
            }
        }
        service()
    }

    private func resynchronizeAfterTimeout(_ cycle: RunningCycle) {
        record(.discarded, turn: cycle.turn, cycle: cycle.plan.id, result: .completionTimedOut)
        invalidateTurn()
        discardActive()
        cancelAuto()
        resetPowerOff()
        let id = UUID(), connection = snapshot.connectionID, link = link
        resynchronization = PendingOperation(id: id, task: Task { [weak self] in
            var synchronizedRest = false
            do {
                try Task.checkCancellation()
                guard link.snapshot.connectionID == connection else { throw RobotLinkFailure.disconnected }
                let status = try RobotProtocol.decodeStatus(try await link.read(.status))
                synchronizedRest = status.isOperational && status.isAtRest
            } catch { }
            guard let self, self.resynchronization?.id == id else { return }
            self.refreshLinkState()
            guard self.resynchronization?.id == id else { return }
            self.resynchronization = nil
            if !synchronizedRest, link.snapshot.connectionID == connection {
                // A failed read or a still-busy robot recovers through disconnect, without STOP.
                link.suspend()
                link.resume()
                self.refreshLinkState()
            }
            self.service()
        })
    }

    private func service() {
        // A read continuation may resume before the snapshot observer. Use the authoritative value first.
        let current = link.snapshot
        if current != snapshot { receive(current); return }
        if !preferences.idleEnabled { cancelDecorativeMotion() }
        if automatic == nil, !hasCommandInFlight, atRest,
           mode == .conversation || mode == .settings { applyStrengthIfNeeded() }
        if automatic == nil, !hasCommandInFlight,
           mode == .conversation, atRest || ownsTracking, turn?.valid == true,
           var next = turn?.pending.first, turn?.speechAt != nil || next.request.startsBeforeSpeech,
           let limits = snapshot.limits, let status = snapshot.status {
            let prediction = estimate(next.request, limits: limits, current: status)
            if next.ordinal > 1, turn!.completedSeconds + prediction > 4 + 0.000_001 {
                record(.discarded, turn: turn?.id, cycle: next.id, result: .budgetExceeded)
                turn?.pending.removeAll()
                closeFinishedTurn()
            } else {
                turn?.pending.removeFirst()
                next.predicted = prediction
                startCycle(next, status: status)
            }
        }
        serviceAutonomous()
        servicePowerOff()
    }

    private func startCycle(_ plan: PlannedCycle, status: RobotStatus) {
        guard let turn else { return }
        resetPowerOff()
        cancelAuto()
        let command = command(for: plan.request, current: status)
        clearAutomaticOwnership()
        let token = UUID()
        let requiresStart: Bool
        switch command {
        case .gestureAt: requiresStart = true
        case .center: requiresStart = abs(Int(status.yawDeci)) > 1 || abs(Int(status.pitchDeci)) > 1
        case let .move(yaw, pitch, _): requiresStart = abs(Int(yaw) - Int(status.yawDeci)) > 1 || abs(Int(pitch) - Int(status.pitchDeci)) > 1
        default: requiresStart = false
        }
        active = .init(plan: plan, turn: turn.id, token: token, command: command, admittedStatusVersion: statusVersion,
                       requiresStart: requiresStart, speechAt: turn.speechAt, previousWait: turn.cycleWait)
        if !turn.pending.isEmpty { self.turn?.waitingSince = clock.now }
        record(.eligible, turn: turn.id, cycle: plan.id, previousWait: turn.cycleWait)
        let link = link, connection = snapshot.connectionID
        let expiresAt = min(clock.now + 0.3, plan.request.gesture == .lookAtUser ? freshTracking?.validUntil ?? .infinity : .infinity)
        sending = Task { [weak self] in
            do {
                try Task.checkCancellation()
                guard link.snapshot.connectionID == connection else { throw RobotLinkFailure.disconnected }
                try await link.send(command, priority: .toolMotion, token: token, expiresAt: expiresAt)
                self?.cycleWritten(plan.id)
            } catch { self?.cycleFailed(plan.id) }
        }
    }

    private func cycleWritten(_ id: UUID) {
        guard active?.plan.id == id else { return }
        active?.writtenAt = clock.now
        sending = nil
        let active = active!
        if active.plan.request.gesture == .tilt { nextTiltLeft.toggle() }
        record(.sent, turn: active.turn, cycle: id, speechToSend: active.speechAt.map { clock.now - $0 },
               previousWait: active.previousWait)
        processActiveStatus()
    }

    private func processActiveStatus() {
        guard var current = active, current.writtenAt != nil, statusVersion > current.admittedStatusVersion,
              ready, let status = snapshot.status else { return }
        if !status.flags.intersection([.gesture, .moving]).isEmpty {
            if current.startedAt == nil {
                current.startedAt = clock.now
                active = current
                record(.startObserved, turn: current.turn, cycle: current.plan.id)
            }
        } else if atRest, current.startedAt != nil || !current.requiresStart {
            if current.startedAt == nil { record(.startObserved, turn: current.turn, cycle: current.plan.id) }
            finishCycle(current)
        }
    }

    private func finishCycle(_ current: RunningCycle) {
        record(.completed, turn: current.turn, cycle: current.plan.id, result: .success)
        if turn?.id == current.turn { turn?.completedSeconds += max(0, clock.now - current.writtenAt!) }
        if let since = turn?.waitingSince { turn?.cycleWait += max(0, clock.now - since); turn?.waitingSince = nil }
        active = nil
        sending = nil
        closeFinishedTurn()
    }

    private func cycleFailed(_ id: UUID) {
        guard let active, active.plan.id == id else { return }
        record(.discarded, turn: active.turn, cycle: id, result: .sendFailed)
        if turn?.id == active.turn { invalidateTurn() }
        discardActive()
        service()
    }

    /// The turn accepts no further cycles. waitingSince only feeds the next cycle's wait
    /// accounting, and an invalid turn never starts one, so clearing it is unobservable.
    private func invalidateTurn() {
        turn?.valid = false
        turn?.pending.removeAll()
        turn?.waitingSince = nil
    }

    private func discardActive() {
        if let active { link.invalidate(active.token) }
        sending?.cancel()
        sending = nil
        active = nil
    }

    private func closeFinishedTurn() {
        if let turn, turn.generationDone, turn.speechDone, turn.pending.isEmpty, active?.turn != turn.id { self.turn = nil }
    }

    private func gestureOrigin(for current: RobotStatus) -> RobotStatus {
        preferences.trackingEnabled ? current : current.with(yawDeci: 0, pitchDeci: 0)
    }

    private func aim(at target: RobotTrackingTarget) -> (yawDeci: Int16, pitchDeci: Int16) {
        (.init(deciDegrees: target.yaw, cap: 45), .init(deciDegrees: target.pitch, cap: 20))
    }

    private func command(for request: RobotMotionRequest, current: RobotStatus) -> RobotCommand {
        let id: UInt8
        switch request.gesture {
        case .nod: id = 1
        case .shake: id = 2
        case .tilt: id = nextTiltLeft ? 3 : 4
        case .lookUp: id = 5
        case .lookDown: id = 6
        case .center: return .center(speed: 100)
        case .lookAtUser:
            guard let target = freshTracking else { return .center(speed: 100) }
            let aim = aim(at: target)
            return .move(yawDeci: aim.yawDeci, pitchDeci: aim.pitchDeci, speed: 100)
        }
        let origin = gestureOrigin(for: current)
        return .gestureAt(id: id, ampDeci: request.amplitudeDeci, repeats: 1, speed: 100,
                          yawDeci: origin.yawDeci, pitchDeci: origin.pitchDeci)
    }

    private func estimate(_ request: RobotMotionRequest, limits: RobotLimits, current: RobotStatus) -> TimeInterval {
        guard request.gesture == .lookAtUser, let target = freshTracking else {
            return GestureTiming.estimate(request: request, limits: limits, current: current,
                                          anchor: gestureOrigin(for: current).pose)
        }
        let aim = aim(at: target)
        let delta = current.with(yawDeci: Int16(clamping: Int(current.yawDeci) - Int(aim.yawDeci)),
                                 pitchDeci: Int16(clamping: Int(current.pitchDeci) - Int(aim.pitchDeci)))
        return GestureTiming.estimate(request: request, limits: limits, current: delta)
    }

    private func restAfter(_ command: RobotCommand, current: RobotStatus) -> RobotStatus {
        switch command {
        case let .move(y, p, _), let .gestureAt(_, _, _, _, y, p): current.with(yawDeci: y, pitchDeci: p)
        default: current.with(yawDeci: 0, pitchDeci: 0)
        }
    }

    private func applyStrengthIfNeeded() {
        guard let connection = snapshot.connectionID, let actual = snapshot.limits else { return }
        let desired = preferences.strength
        let attempt = StrengthAttempt(connection: connection, strength: desired)
        guard !desired.matches(actual), failedStrength != attempt else { return }
        resetPowerOff()
        let token = UUID()
        let link = link, clock = clock
        strengthUpdate = StrengthUpdate(token: token, task: Task { [weak self] in
            do {
                try Task.checkCancellation()
                guard link.snapshot.connectionID == connection else { throw RobotLinkFailure.disconnected }
                try await link.send(.setLimits(desired.velocityLimits), priority: .calibration,
                                    token: token, expiresAt: clock.now + 0.3)
                guard let self, self.strengthUpdate?.token == token, self.snapshot.connectionID == connection else { return }
                self.strengthUpdate?.isReading = true
                let confirmed = try RobotProtocol.decodeLimits(try await link.read(.limits))
                guard self.strengthUpdate?.token == token, self.snapshot.connectionID == connection else { return }
                if !desired.matches(confirmed) { self.failedStrength = attempt }
                self.finishStrength(token)
            } catch {
                guard let self, let update = self.strengthUpdate, update.token == token else { return }
                if !update.wasCancelled { self.failedStrength = attempt }
                self.finishStrength(token)
            }
        })
    }

    private func finishStrength(_ token: UUID) {
        guard strengthUpdate?.token == token else { return }
        strengthUpdate = nil
        service()
    }

    private func serviceAutonomous() {
        guard mode == .conversation, permitsTrackingPhase, !automaticMotionSuspended,
              automatic == nil, !hasPriorityWork, preferences.trackingEnabled else { return }
        switch trackingState {
        case .following:
            if let target = freshTracking, canReplacePose,
               let command = stabilizedTrackingCommand(for: target), trackingCadenceReady {
                startTracking(command, validUntil: target.validUntil)
            }
        case .returnToCenter:
            if !trackingReturnIssued, canReplacePose, trackingCadenceReady {
                startTracking(.move(yawDeci: 0, pitchDeci: 0, speed: 10), validUntil: clock.now + 0.3)
            }
        case .holding, .disabled, .searching: break
        }
    }

    private func stabilizedTrackingCommand(for target: RobotTrackingTarget) -> RobotCommand? {
        var yaw = Int16(deciDegrees: target.yaw, cap: 45), pitch = Int16(deciDegrees: target.pitch, cap: 10)
        if ownsTracking, case let .move(previousYaw, previousPitch, speed)? = lastTrackingCommand, speed == 20 {
            // Compare against the last actual write so slow movement accumulates, while
            // detection noise cannot repeatedly restart the same physical motion.
            if abs(Int(yaw) - Int(previousYaw)) < 20 { yaw = previousYaw }
            if abs(Int(pitch) - Int(previousPitch)) < 20 { pitch = previousPitch }
            if yaw == previousYaw, pitch == previousPitch { return nil }
        }
        return .move(yawDeci: yaw, pitchDeci: pitch, speed: 20)
    }

    private var trackingCadenceReady: Bool {
        clock.now - lastTrackingWriteAt >= 0.2 - 0.000_001
            && clock.now - lastTrackingAttemptAt >= 0.2 - 0.000_001
    }

    @discardableResult
    private func startColumn(_ column: AutomaticMotionColumn) -> UUID {
        resetPowerOff()
        let token = UUID(), start = clock.now
        let link = link, clock = clock, connection = snapshot.connectionID
        automatic = AutomaticMotion(kind: column.kind, token: token, task: Task { [weak self] in
            do {
                var next = start
                while true {
                    try await clock.sleep(until: next)
                    guard let self, self.automatic?.token == token, self.mode == .conversation,
                          link.snapshot.connectionID == connection, self.ready else { break }
                    let progress = column.progress(at: clock.now - start)
                    let command = column.command(at: progress)
                    try await link.send(command, priority: column.priority, token: token, expiresAt: clock.now + 0.3)
                    if column.priority.isAutomatic, self.automatic?.token == token {
                        self.automaticOwnerConnection = connection
                        self.automaticOwnerToken = token
                        if column.kind == .acknowledgement {
                            self.lastTrackingCommand = command
                            self.lastTrackingWriteAt = clock.now
                        }
                    }
                    if progress >= 1 { break }
                    // Missed deadlines skip samples rather than emitting an old burst.
                    next = clock.now + 0.05
                }
            } catch { }
            self?.finishAuto(token)
        })
        return token
    }

    private func startTracking(_ command: RobotCommand, validUntil: TimeInterval) {
        resetPowerOff()
        lastTrackingAttemptAt = clock.now
        let token = UUID(), returning = trackingState == .returnToCenter
        let link = link, clock = clock, connection = snapshot.connectionID
        automatic = AutomaticMotion(kind: .tracking, token: token, task: Task { [weak self] in
            do {
                try Task.checkCancellation()
                guard link.snapshot.connectionID == connection else { throw RobotLinkFailure.disconnected }
                try await link.send(command, priority: .tracking, token: token, expiresAt: min(validUntil, clock.now + 0.3))
                if let self, self.automatic?.token == token, self.snapshot.connectionID == connection {
                    self.lastTrackingWriteAt = clock.now
                    self.automaticOwnerConnection = connection
                    self.automaticOwnerToken = token
                    self.lastTrackingCommand = command
                    if returning { self.trackingReturnIssued = true }
                }
            } catch { }
            self?.finishAuto(token)
        })
    }

    /// Replaces the automatic MOVE this coordinator still owns with one that holds the current pose.
    private func startSettling(replacing owner: UUID) {
        let validUntil = clock.now + 0.3
        resetPowerOff()
        lastTrackingAttemptAt = clock.now
        let token = UUID()
        let link = link, clock = clock, connection = snapshot.connectionID
        automatic = AutomaticMotion(kind: .settling, token: token, task: Task { [weak self] in
            do {
                try Task.checkCancellation()
                guard link.snapshot.connectionID == connection else { throw RobotLinkFailure.disconnected }
                try await link.settleAutomaticMotion(replacing: owner, token: token, expiresAt: validUntil)
                if let self, self.automatic?.token == token, self.snapshot.connectionID == connection {
                    self.lastTrackingWriteAt = clock.now
                    self.clearAutomaticOwnership()
                }
            } catch { }
            self?.finishAuto(token)
        })
    }

    private func finishAuto(_ token: UUID) {
        guard automatic?.token == token else { return }
        automatic = nil
        service()
    }

    private func cancelAuto() {
        guard let automatic else { return }
        link.invalidate(automatic.token)
        automatic.task.cancel()
        self.automatic = nil
    }

    private func servicePowerOff() {
        let permitted: Bool
        switch mode { case .conversation, .settings: permitted = true; default: permitted = false }
        // Reattaching PWM can visibly jump. Keep it continuous while idle motion is enabled,
        // including a trip through settings before returning to the conversation.
        guard permitted, preferences.allowsIdlePowerOff, atRest, snapshot.status?.isActiveAtRest == true,
              automatic == nil, !hasCommandInFlight else {
            if restSince != nil || powerOff != nil { resetPowerOff() }
            return
        }
        if restSince == nil { restSince = clock.now }
        guard !powerOffIssued, clock.now - restSince! >= 2 - 0.000_001 else { return }
        powerOffIssued = true
        let ticket = UUID(), connection = snapshot.connectionID
        let link = link, clock = clock
        powerOff = PendingOperation(id: ticket, task: Task { [weak self] in
            guard let self, self.preferences.allowsIdlePowerOff, self.powerOff?.id == ticket,
                  self.snapshot.connectionID == connection, link.snapshot.connectionID == connection,
                  self.atRest, self.snapshot.status?.isActiveAtRest == true else { return }
            do {
                try await link.send(.torque(false), priority: .idlePowerOff, token: ticket, expiresAt: clock.now + 0.3)
            } catch {
                if self.powerOff?.id == ticket {
                    self.restSince = clock.now
                    self.powerOffIssued = false
                }
            }
            if self.powerOff?.id == ticket { self.powerOff = nil }
        })
    }

    private func resetPowerOff() {
        if let powerOff { link.invalidate(powerOff.id); powerOff.task.cancel() }
        powerOff = nil
        restSince = nil
        powerOffIssued = false
    }

    private func sendStop() {
        clearAutomaticOwnership()
        guard snapshot.state == .connected, stopping == nil else { return }
        let token = UUID()
        let link = link, clock = clock, connection = snapshot.connectionID
        stopping = PendingOperation(id: token, task: Task { [weak self] in
            do {
                try Task.checkCancellation()
                guard link.snapshot.connectionID == connection else { throw RobotLinkFailure.disconnected }
                try await link.send(.stop, priority: .manualStop, token: token, expiresAt: clock.now + 0.3)
            } catch { }
            guard let self, self.stopping?.id == token else { return }
            self.stopping = nil
            self.service()
        })
    }

    private func record(_ point: MotionTracePoint, turn: MotionTurnID? = nil, cycle: UUID? = nil,
                        result: MotionTraceResult? = nil, speechToSend: TimeInterval? = nil,
                        previousWait: TimeInterval? = nil) {
        trace(.init(turn: turn, cycle: cycle, point: point, at: clock.now, result: result,
                    speechToSend: speechToSend, previousCycleWait: previousWait))
    }
}
