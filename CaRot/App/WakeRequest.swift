import Foundation
import Observation
import WidgetKit

/// One iPhone window. App Intents and scene callbacks can arrive in either order.
@MainActor @Observable
final class WakeRequest {
    static let shared = WakeRequest()
    enum Action { case ordinary, wait, manual, dock, sleep }

    /// 結果を持つのは今の要求だけ。手動で起こした後、同じロボットの古い認証が届くこともある。
    private enum State {
        case idle
        case polling(UUID, Task<UUID?, Never>)
        case presenting(UUID, foregroundWaiting: Bool)
        case dock(recheck: () -> Bool)
        case manual
        case sleep
    }

    private(set) var revision = 0
    @ObservationIgnored private var state: State = .idle

    func dock(_ connection: DockConnection, present: () async throws -> Void) async {
        guard case .idle = state else { return }
        let id = UUID()
        let deadline = connection.deadline
        let task = Task { await connection.waitForMatch(until: deadline) }
        state = .polling(id, task)
        let target = await withTaskCancellationHandler {
            await task.value
        } onCancel: { task.cancel() }
        guard case .polling(let current, _) = state, current == id else { return }
        guard let target, connection.isConnected(target), connection.clock.now < deadline,
              !Task.isCancelled else {
            state = .idle
            return
        }

        state = .presenting(id, foregroundWaiting: false)
        do {
            try await present()
            try Task.checkCancellation()
            guard case .presenting(let current, _) = state, current == id else { return }
            state = .dock { connection.isConnected(target) }
            revision &+= 1
        } catch {
            guard case .presenting(let current, let visible) = state, current == id else { return }
            state = visible ? .sleep : .idle
            if visible { revision &+= 1 }
        }
    }

    func cancel() {
        if case .polling(_, let task) = state { task.cancel() }
        state = .idle
    }

    func manual() {
        cancel()
        state = .manual
        revision &+= 1
    }

    func widget(_ activity: NSUserActivity) {
        guard activity.userInfo?[WidgetCenter.UserInfoKey.kind] as? String == SleepingCatFace.widgetKind else { return }
        manual()
    }

    /// Consume only while the scene is active. An ordinary app launch supersedes a pending poll.
    func take() -> Action {
        let action: Action
        switch state {
        case .presenting(let id, _):
            state = .presenting(id, foregroundWaiting: true)
            return .wait
        case .idle, .polling: action = .ordinary
        case .manual: action = .manual
        case .sleep: action = .sleep
        case .dock(let recheck): action = recheck() ? .dock : .sleep
        }
        cancel()
        return action
    }
}
