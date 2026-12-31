import Foundation

/// 確定前の返事の文字（run の event stream の差分）を、話してよい本文にして出す。制御の行・JSON・その途中は出さない。
/// run（leg）ごと、途中の解説や tool の後ごとに区切りを数え直し、区切りの番号と累積の本文を渡す。
/// 言葉を出すのは一番新しい leg だけ。前の leg（写真の続きと重なった最初の run）は、制御の指示を渡すだけで言葉は出さない。
/// event が欠けた leg と上限を超えた leg は、それ以降の差分を使わない（欠けた後ろを返事の先頭や JSON と取り違えない）。
/// 制御を頼める leg（最初の run）の検証済みの指示は、区切りごとに 1 回 onControl に渡す（同じ部品を二度動かさないのは受け手）。
/// 制御の返事の言葉は、動作のある接続のときだけ出す（look の返事の言葉は出さない）。確定した返事が決まったら close で止める。
final class HermesProvisionalSpeech: @unchecked Sendable {
    /// 確定前の本文の上限。超えた分は出さない（確定した返事は別に 2,000 文字までの最後の文末で切る）。
    private static let limit = 2_000
    private struct Leg {
        let controls: Bool
        var text = ""
        var offered = false
        var lost = false
        var receivedDelta = false
    }
    private let trace = ReplyTraceContext.current
    private let emit: (@Sendable (Int, String) -> Void)?
    private let speaksControl: Bool
    private let lock = NSLock()
    private var control: (@Sendable (HermesDeviceActions) -> Void)?
    private var legs: [Leg] = []
    private var closed = false
    private var segment = 0
    private var emitted: String?
    private var emittedAny = false
    var hasEmitted: Bool { lock.withLock { emittedAny } }

    init(emit: (@Sendable (Int, String) -> Void)?, speaksControl: Bool) {
        self.emit = emit
        self.speaksControl = speaksControl
    }

    func onControl(_ handler: @escaping @Sendable (HermesDeviceActions) -> Void) {
        lock.withLock { control = handler }
    }

    /// 新しい leg の番号（1 から）。これからはこの leg の言葉だけを出す。
    func beginLeg(controls: Bool) -> Int {
        lock.withLock {
            legs.append(Leg(controls: controls))
            startSegment()
            return legs.count
        }
    }

    /// 確定した返事が決まった後の差分は、言葉にも指示にもしない。
    func close() { lock.withLock { closed = true } }

    func receive(_ progress: HermesRunProgress, leg: Int) {
        let (draft, directive): ((Int, String)?, (@Sendable (HermesDeviceActions) -> Void, HermesDeviceActions)?) = lock.withLock {
            let index = leg - 1
            guard !closed, legs.indices.contains(index), !legs[index].lost else { return (nil, nil) }
            let heard = leg == legs.count
            switch progress {
            case .segmentEnded:
                legs[index].text = ""
                legs[index].offered = false
                if heard { startSegment() }
                return (nil, nil)
            case .discontinuous:
                legs[index].lost = true
                return (nil, nil)
            case .text(let delta):
                if !legs[index].receivedDelta, !delta.isEmpty {
                    legs[index].receivedDelta = true
                    trace?.mark(.hermesFirstDelta, tool: legs[index].controls ? nil : .look)
                }
                // Past the limit the text has a hole, so later pieces are never joined across it.
                guard legs[index].text.count + delta.count <= Self.limit else {
                    legs[index].lost = true
                    return (nil, nil)
                }
                legs[index].text += delta
                let controls = legs[index].controls
                var directive: (@Sendable (HermesDeviceActions) -> Void, HermesDeviceActions)?
                let speech: String
                switch HermesDeviceActions.streamed(legs[index].text) {
                case .ordinary(let ordinary):
                    speech = ordinary
                case .control(let actions, let said):
                    if controls, !legs[index].offered, let control {
                        legs[index].offered = true
                        directive = (control, actions)
                    }
                    // A control in a leg that cannot ask for one (the photo answer) is rejected by the final parse too.
                    guard controls, speaksControl, actions.look != true, actions.volume == nil else { return (nil, directive) }
                    speech = said
                case .undecided, .invalid:
                    return (nil, nil)
                }
                guard heard, emit != nil, speech != emitted, speech.contains(where: ReplySentenceBuffer.isContent) else {
                    return (nil, directive)
                }
                emitted = speech
                emittedAny = true
                return ((segment, speech), directive)
            }
        }
        if let directive { directive.0(directive.1) }
        if let draft { emit?(draft.0, draft.1) }
    }

    private func startSegment() {
        segment += 1
        emitted = nil
    }
}
