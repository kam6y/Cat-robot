import Foundation

/// 1 ターンで早く始めた端末の動作。流れてきた検証済みの指示ごとに、まだ動かしていない部品（look・首・表情）だけを動かす。
/// 首・表情は指示された順に予約する。撮影は同じ指示の予約を終えたら開始し、後続の首・表情は撮影と並行できる。
/// 撮影はターンごとに 1 回。送信済みの写真が不要になった場合は、受付が戻った時点でその run を止める。
final class HermesEarlyDevice: @unchecked Sendable {
    private let lock = NSLock()
    private var closed = false
    /// 動かし始めた部品（部品ごとに、最後に頼んだもの）。
    private var dispatched: HermesDeviceActions?
    /// 首・表情だけの動作（頼んだ順）。
    private var body: [Task<HermesDeviceFeedback, Error>] = []
    private var camera: Task<HermesDeviceFeedback, Error>?
    private var photo: Task<String, Error>?

    func offer(_ actions: HermesDeviceActions,
               device: @escaping @Sendable (HermesDeviceActions) async throws -> HermesDeviceFeedback,
               photo answer: @escaping @Sendable (HermesDeviceFeedback) async throws -> String) {
        lock.withLock {
            let rest = actions.withoutVolume.subtracting(dispatched)
            guard !closed, !rest.isEmpty else { return }
            dispatched = HermesDeviceActions(look: rest.look ?? dispatched?.look, moveHead: rest.moveHead ?? dispatched?.moveHead,
                                             express: rest.express ?? dispatched?.express)
            let motion = HermesDeviceActions(look: nil, moveHead: rest.moveHead, express: rest.express)
            if !motion.isEmpty {
                let previous = body.last
                body.append(Task {
                    _ = await previous?.result
                    return try await device(motion)
                })
            }
            if rest.look == true {
                let sameDirective = motion.isEmpty ? nil : body.last
                let capture = Task {
                    _ = try await sameDirective?.value
                    return try await device(HermesDeviceActions(look: true, moveHead: nil, express: nil))
                }
                camera = capture
                photo = Task { try await answer(try await capture.value) }
            }
        }
    }

    /// もう指示を受けず、動かし始めた部品を返す（無ければ nil）。待つのは首・表情だけ（撮影は photo の返事が待つ）。
    /// 確定した指示が撮影を求めなければ、撮影と続きの run を取り消す。
    func finish(keeping final: HermesDeviceActions) async throws -> HermesDeviceActions? {
        let (done, last, camera, photo) = lock.withLock {
            closed = true
            return (dispatched, body.last, self.camera, self.photo)
        }
        if final.look != true {
            photo?.cancel()
            camera?.cancel()
        }
        _ = try await last?.value
        return done
    }

    /// 早く撮影して送った続きの run の返事（無ければ nil）。
    func answer() async throws -> String? {
        guard let photo = lock.withLock({ self.photo }) else { return nil }
        return try await photo.value
    }

    /// ターンを抜けるとき。動作は取り消して待つ。撮影の続きは取り消すだけ（送信中の POST の受領は捨てない）。
    func cancel() async {
        let (moves, photo) = lock.withLock {
            closed = true
            return (body + (camera.map { [$0] } ?? []), self.photo)
        }
        photo?.cancel()
        for move in moves { move.cancel() }
        for move in moves { _ = await move.result }
    }
}
