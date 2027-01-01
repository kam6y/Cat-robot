import Foundation

enum VolumeRequest: Equatable, Sendable {
    case steps(Int), percent(Int), points(Int), invalid
}

enum VolumeResult: Equatable, Sendable {
    case changed, atLimit, alreadyNear, unavailable, unconfirmed
}

/// The BLE queue needs a synchronous reading immediately before it writes.
protocol VolumeOutputReading: AnyObject {
    @MainActor var outputVolume: Float { get }
    @MainActor var events: AsyncStream<AudioSessionEvent> { get }
}

extension AppleAudioSessionController: VolumeOutputReading {}

@MainActor
final class VolumeController: ReplyTurnObserving {
    private let link: any RobotLinkControlling
    private let audio: any VolumeOutputReading
    private let clock: any RobotClock
    private var active: UUID?
    private var turn: (id: MotionTurnID, connection: UUID?)?

    func beginTurn(_ id: MotionTurnID) { turn = (id, link.snapshot.connectionID) }
    func speechStarted(_ id: MotionTurnID) {}
    func speechFinished(_ id: MotionTurnID) {}
    func generationFinished(_ id: MotionTurnID, outcome: MotionGenerationOutcome) {
        if turn?.id == id { turn = nil }
    }
    func cancelTurn(_ id: MotionTurnID, reason: MotionCancellationReason) {
        if turn?.id == id { turn = nil }
    }

    init(link: any RobotLinkControlling, audio: any VolumeOutputReading, clock: any RobotClock) {
        self.link = link
        self.audio = audio
        self.clock = clock
    }

    func adjust(_ request: VolumeRequest) async throws -> VolumeResult {
        try Task.checkCancellation()
        guard active == nil, link.snapshot.isVolumeReady(at: clock.now),
              let connection = link.snapshot.connectionID else { return .unavailable }
        // A newly opened conversation can finish connecting. Never carry a request across a reconnect.
        if let id = MotionTurnContext.current {
            guard let turn, turn.id == id, turn.connection == nil || turn.connection == connection else {
                return .unavailable
            }
        }
        var level = audio.outputVolume
        let target: Float
        let count: Int
        switch request {
        case .steps(let steps) where (-16...16).contains(steps) && steps != 0:
            target = steps > 0 ? 1 : 0
            count = abs(steps)
        case .percent(let percent) where (0...100).contains(percent):
            target = Float(percent) / 100
            if Self.near(level, target) { return .alreadyNear }
            count = 20
        case .points(let points) where (-100...100).contains(points) && points != 0:
            target = min(1, max(0, level + Float(points) / 100))
            count = 20
        default: return .unconfirmed
        }
        guard target != level else { return .atLimit }
        let key: VolumeKey = target > level ? .up : .down
        let token = UUID()
        active = token
        // One step took 0.30–0.45 s on an iPhone. Leave room for all 16; a silent step still ends after 0.75 s.
        let end = clock.now + 10
        let events = audio.events
        let observer = Task {
            for await event in events {
                guard active == token, !Task.isCancelled else { return }
                if event == .routeChanged || event == .interruptionBegan {
                    active = nil
                    link.invalidate(token)
                    return
                }
            }
        }
        defer {
            observer.cancel()
            if Task.isCancelled { link.invalidate(token) }
            if active == token { active = nil }
        }

        for index in 1...count {
            try checkActive(token)
            let deadline = min(end, clock.now + 0.75)
            guard clock.now < deadline else { return .unconfirmed }
            let before = level
            do {
                try await link.sendVolume(key, token: token, expiresAt: deadline) { [self] in
                    active == token && link.snapshot.connectionID == connection && audio.outputVolume == before
                }
            } catch {
                try checkActive(token)
                return index == 1 && error as? RobotLinkFailure == .notReady ? .unavailable : .unconfirmed
            }

            // Read back even without a notification. A successful BLE write proves nothing about iOS.
            while audio.outputVolume == before && clock.now < deadline {
                try checkActive(token)
                guard link.snapshot.connectionID == connection else { return .unconfirmed }
                try await clock.sleep(until: min(deadline, clock.now + 0.02))
            }
            try checkActive(token)
            level = audio.outputVolume
            guard link.snapshot.connectionID == connection,
                  key == .up ? level > before : level < before else { return .unconfirmed }
            if Self.near(level, target) || (key == .up ? level >= target : level <= target) { return .changed }
            if case .steps = request, index == count { return .changed }

            // The brief non-ready period may be coalesced. Require a new ready after this change.
            let changedAt = clock.now
            while true {
                try checkActive(token)
                let status = link.snapshot
                guard status.connectionID == connection, audio.outputVolume == level,
                      clock.now < deadline else { return .unconfirmed }
                if let received = status.statusReceivedAt, received > changedAt,
                   status.isVolumeReady(at: clock.now) { break }
                try await clock.sleep(until: min(deadline, clock.now + 0.02))
            }
        }
        return .unconfirmed
    }

    private func checkActive(_ token: UUID) throws {
        guard active == token, !Task.isCancelled else { throw CancellationError() }
    }

    private static func near(_ level: Float, _ target: Float) -> Bool {
        target == 0 || target == 1 ? level == target : abs(level - target) <= 0.030_001
    }
}
