import Foundation

/// Smart Turn 推論 1 回分の入力。`samples` は 16 kHz mono の直近 8 秒（128,000 sample）で、
/// 不足分は先頭をゼロで埋める。休止の revision、要求時刻、初回か再判定かの組で要求を識別する。
struct AudioTurnEndRequest: Equatable, Sendable {
    let revision: UInt64
    let samples: [Float]
    let requestedAt: TimeInterval
    /// 同じ休止の 2 回目（初回が未完だったとき）。同じ timestamp の chunk でも初回と取り違えない。
    var isRecheck = false
}

/// Audio-only endpoint policy at the VAD's 32 ms frame resolution.
/// An incomplete first decision (at pauseFrames) is checked once more when the same pause reaches recheckFrames.
struct AudioTurnEndConfiguration: Equatable, Sendable {
    var completeProbability: Float = 0.5
    var pauseFrames = 7
    var recheckFrames = 19

    func accepts(_ probability: Float) -> Bool {
        validProbabilities(probability) && probability > completeProbability
    }

    fileprivate func isIncomplete(_ probability: Float) -> Bool {
        validProbabilities(probability) && probability <= completeProbability
    }

    private func validProbabilities(_ probability: Float) -> Bool {
        probability.isFinite && (0...1).contains(probability)
            && completeProbability.isFinite && (0...1).contains(completeProbability)
    }
}

/// Pure audio state machine: 16 kHz, 512-sample frames, VAD hysteresis,
/// at most two inferences per pause (a recheck only after an incomplete first decision),
/// and a 300 ms applicability window. Resumed speech and invalid input retire outstanding
/// inference requests and the recheck.
struct AudioTurnEndState: Sendable {
    static let frameLength = 512
    static let windowLength = 128_000
    static let speechOnsetProbability: Float = 0.5
    static let speechOffsetProbability: Float = 0.35
    static let minimumSpeechFrames = 16
    static let decisionWindow: TimeInterval = 0.3

    private struct PendingRequest: Equatable {
        let revision: UInt64
        let requestedAt: TimeInterval
        let isRecheck: Bool

        init(_ request: AudioTurnEndRequest) {
            revision = request.revision
            requestedAt = request.requestedAt
            isRecheck = request.isRecheck
        }
    }

    /// Only an incomplete first result makes the current pause eligible for a recheck.
    private enum PauseCheck { case none, first, firstIncomplete, recheck, closed }

    private var window: [Float] = []
    private var isSpeechActive = false
    private var speechFrames = 0
    private var silenceFrames = 0
    private var revision: UInt64 = 0
    private var pending: PendingRequest?
    private var pauseCheck = PauseCheck.none
    private var lastTimestamp: TimeInterval?

    private let configuration: AudioTurnEndConfiguration

    init(configuration: AudioTurnEndConfiguration = .init()) { self.configuration = configuration }

    mutating func consume(samples: [Float], speechProbability: Float, at timestamp: TimeInterval) -> AudioTurnEndRequest? {
        guard samples.count == Self.frameLength,
              samples.allSatisfy(\.isFinite),
              speechProbability.isFinite,
              timestamp.isFinite,
              timestamp >= (lastTimestamp ?? timestamp) else {
            reset()
            return nil
        }
        lastTimestamp = timestamp

        window.append(contentsOf: samples)
        if window.count > Self.windowLength {
            window.removeFirst(window.count - Self.windowLength)
        }

        if speechProbability >= Self.speechOnsetProbability {
            isSpeechActive = true
        } else if speechProbability < Self.speechOffsetProbability {
            isSpeechActive = false
        }

        if isSpeechActive {
            speechFrames += 1
            silenceFrames = 0
            pauseCheck = .none
            revision &+= 1
            pending = nil
            return nil
        }

        guard speechFrames > 0 else { return nil }
        silenceFrames += 1
        guard speechFrames >= Self.minimumSpeechFrames else { return nil }
        switch pauseCheck {
        case .none where silenceFrames >= configuration.pauseFrames:
            pauseCheck = .first
        case .firstIncomplete where silenceFrames >= configuration.recheckFrames:
            // Fresh audio of the same pause. A late incomplete first result also lands here on the next frame.
            pauseCheck = .recheck
        default:
            return nil
        }
        let padding = [Float](repeating: 0, count: Self.windowLength - window.count)
        let request = AudioTurnEndRequest(revision: revision, samples: padding + window, requestedAt: timestamp,
                                          isRecheck: pauseCheck == .recheck)
        pending = PendingRequest(request)
        return request
    }

    private func matchesPending(_ request: AudioTurnEndRequest, at timestamp: TimeInterval) -> Bool {
        request.revision == revision && pending == PendingRequest(request)
            && timestamp.isFinite && timestamp >= request.requestedAt
    }

    func isPending(_ request: AudioTurnEndRequest, at timestamp: TimeInterval) -> Bool {
        matchesPending(request, at: timestamp) && timestamp <= request.requestedAt + Self.decisionWindow
    }

    mutating func accept(probability: Float, for request: AudioTurnEndRequest, at timestamp: TimeInterval) -> Bool {
        if configuration.accepts(probability), isPending(request, at: timestamp) {
            pending = nil
            pauseCheck = .closed
            return true
        }
        // Even a late incomplete result may schedule a check of fresh audio from the same pause.
        if pauseCheck == .first, configuration.isIncomplete(probability), matchesPending(request, at: timestamp) {
            pauseCheck = .firstIncomplete
        }
        return false
    }

    mutating func reset() {
        window.removeAll(keepingCapacity: true)
        isSpeechActive = false
        speechFrames = 0
        silenceFrames = 0
        pending = nil
        pauseCheck = .none
        lastTimestamp = nil
        revision &+= 1
    }
}
