import Foundation

/// Owned exclusively by the service actor. A restored tip must remain current until the
/// first POST, including while the pre-submission record is being saved.
struct HermesHistoryPreparation {
    var prepared = false
    var hasUnsubmittedHistory = false
    private(set) var needsFreshHistory = false
    private var preparation: UUID?
    var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]

    var isPreparing: Bool { preparation != nil }

    private(set) var isResetting = false

    mutating func begin(resetting: Bool = false) -> UUID {
        isResetting = resetting
        let id = UUID()
        preparation = id
        return id
    }

    mutating func finish(_ id: UUID) {
        guard preparation == id else { return }
        preparation = nil
        isResetting = false
        let pending = waiters.values
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }

    mutating func reset() {
        if let preparation { finish(preparation) }
        self = Self()
    }

    mutating func submitting() {
        hasUnsubmittedHistory = false
        needsFreshHistory = false
    }

    /// Only an already prepared screen needs an immediate state change.
    mutating func invalidateIfNeeded() -> Bool {
        guard isPreparing || hasUnsubmittedHistory || needsFreshHistory else { return false }
        let wasPrepared = prepared
        requireRefresh()
        return wasPrepared
    }

    mutating func requireRefresh() {
        prepared = false
        needsFreshHistory = true
    }
}
