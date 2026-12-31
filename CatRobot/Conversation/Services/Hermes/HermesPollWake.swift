import Foundation

/// poll の待ちを、run の終わりの知らせで一度だけ早める。知らせが待ちより先（照会の途中）に来ても、次の待ちですぐ返る。
/// 待ちは時計の sleep と知らせの早い方。取消は sleep に伝え、その結果に従う（時計の取消の扱いは今までと同じ）。
final class HermesPollWake: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = false
    private var progress = false
    private var current: HermesFirstResult?

    // Text can still be arriving over SSE while repeated status reads fail.
    func recordProgress() { lock.withLock { progress = true } }

    func takeProgress() -> Bool {
        lock.withLock {
            defer { progress = false }
            return progress
        }
    }

    func fire() {
        let waiting = lock.withLock { () -> HermesFirstResult? in
            defer { current = nil }
            if current == nil { pending = true }
            return current
        }
        if let waiting, !waiting.finish(.success(())) { lock.withLock { pending = true } }
    }

    func pause(for duration: Duration, clock: any HermesClock) async throws {
        let first = HermesFirstResult()
        let woken = lock.withLock { () -> Bool in
            if pending {
                pending = false
                return true
            }
            current = first
            return false
        }
        if woken { return }
        let sleeper = Task {
            do {
                try await clock.sleep(for: duration)
                first.finish(.success(()))
            } catch {
                first.finish(.failure(error))
            }
        }
        defer {
            sleeper.cancel()
            lock.withLock { if current === first { current = nil } }
        }
        try await withTaskCancellationHandler {
            try await first.value()
        } onCancel: {
            sleeper.cancel()
        }
    }
}

/// 最初に届いた結果だけを渡す。待つ側より先に届いた結果も取っておく。
private final class HermesFirstResult: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Void, Error>?
    private var waiter: CheckedContinuation<Void, Error>?

    /// 最初の結果なら true。
    @discardableResult
    func finish(_ outcome: Result<Void, Error>) -> Bool {
        let (accepted, waiting) = lock.withLock { () -> (Bool, CheckedContinuation<Void, Error>?) in
            guard result == nil else { return (false, nil) }
            result = outcome
            defer { waiter = nil }
            return (true, waiter)
        }
        waiting?.resume(with: outcome)
        return accepted
    }

    func value() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let ready = lock.withLock { () -> Result<Void, Error>? in
                if result == nil { waiter = continuation }
                return result
            }
            if let ready { continuation.resume(with: ready) }
        }
    }
}
