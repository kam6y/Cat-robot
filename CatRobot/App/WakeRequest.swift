import Foundation
import Observation
import WidgetKit

/// One iPhone window. App Intents and scene callbacks can arrive in either order.
@MainActor @Observable
final class WakeRequest {
    static let shared = WakeRequest()
    enum Action { case ordinary, wait, manual, dock, sleep }

    private(set) var revision = 0
    @ObservationIgnored private var polling: Task<UUID?, Never>?
    @ObservationIgnored private var requestID: UUID?
    @ObservationIgnored private var action: Action = .ordinary
    @ObservationIgnored private var recheck: (() -> Bool)?
    @ObservationIgnored private var foregroundWaiting = false

    func dock(_ connection: DockConnection, present: () async throws -> Void) async {
        guard requestID == nil, action == .ordinary else { return }
        let id = UUID()
        requestID = id
        let deadline = connection.deadline
        let task = Task { await connection.waitForMatch(until: deadline) }
        polling = task
        let target = await withTaskCancellationHandler {
            await task.value
        } onCancel: { task.cancel() }
        guard requestID == id else { return }
        polling = nil
        guard let target, connection.isConnected(target), connection.clock.now < deadline,
              !Task.isCancelled else {
            cancel()
            return
        }

        action = .wait
        do {
            try await present()
            try Task.checkCancellation()
            guard requestID == id else { return }
            recheck = { connection.isConnected(target) }
            action = .dock
            revision &+= 1
        } catch {
            guard requestID == id else { return }
            let visible = foregroundWaiting
            cancel()
            if visible {
                action = .sleep
                revision &+= 1
            }
        }
    }

    func cancel() {
        polling?.cancel()
        polling = nil
        requestID = nil
        action = .ordinary
        recheck = nil
        foregroundWaiting = false
    }

    func manual() {
        cancel()
        action = .manual
        revision &+= 1
    }

    func widget(_ activity: NSUserActivity) {
        guard activity.userInfo?[WidgetCenter.UserInfoKey.kind] as? String == SleepingCatFace.widgetKind else { return }
        manual()
    }

    /// Consume only while the scene is active. An ordinary app launch supersedes a pending poll.
    func take() -> Action {
        if action == .wait {
            foregroundWaiting = true
            return .wait
        }
        defer { cancel() }
        if action == .dock, recheck?() != true { return .sleep }
        return action
    }
}
