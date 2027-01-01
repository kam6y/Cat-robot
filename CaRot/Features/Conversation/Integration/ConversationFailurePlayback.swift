import Foundation
import os

/// Owns failure audio until teardown. Only the view model may publish the final state.
@MainActor
final class ConversationFailurePlayback {
    /// 失敗の起点が資源をどこまで進めていたか（所有者の種類は ConversationTurnOwner が持つ）。
    /// turn: audio session は有効。preflight: 開始前で、有効化と認識の準備をどこまで試みたか。
    enum Origin {
        case turn(stopRecognizer: Bool)
        case preflight(audioActivationAttempted: Bool, recognizerAttempted: Bool)
    }

    /// 失敗の終わりに反映する結果。
    enum Outcome {
        case publish(ConversationServiceError, includesTypedFallback: Bool = false)
        case memoryPaused(ConversationMemoryState)

        var spokenGuidance: String? {
            switch self {
            case .publish(let error, _): error.spokenGuidance
            case .memoryPaused(.interrupted): ConversationFailureGuidance.interrupted
            case .memoryPaused(.refreshFailed): ConversationFailureGuidance.refreshFailed
            case .memoryPaused: ConversationFailureGuidance.memory
            }
        }

        /// ログ用の種類名（case 名だけ）。判定には使わない。
        var logKind: String {
            switch self {
            case .publish(let error, _):
                String(String(describing: error).prefix { $0 != "(" })
            case .memoryPaused:
                "memory"
            }
        }
    }

    private static let guidanceLogger = Logger(subsystem: "com.kamby.CatRobot", category: "ConversationFailureGuidance")

    private var speechTask: Task<Void, Never>?

    func cancelSpeech() {
        speechTask?.cancel()
    }

    func run(_ outcome: Outcome, origin: Origin, dependencies: ConversationDependencies,
             owned: @escaping @MainActor () -> Bool, begin: (String) -> Void,
             mouth: @escaping @MainActor (MouthPose) -> Void, end: () -> Void) async {
        var audioActivationAttempted: Bool
        let stopsRecognizer: Bool
        switch origin {
        case .turn(let stopRecognizer):
            audioActivationAttempted = true
            stopsRecognizer = stopRecognizer
        case .preflight(let activationAttempted, let recognizerAttempted):
            audioActivationAttempted = activationAttempted
            stopsRecognizer = recognizerAttempted
        }

        if stopsRecognizer {
            await dependencies.recognizer.stop()
        }

        let guidance = outcome.spokenGuidance
        var speaksGuidance = guidance != nil && owned()
        if speaksGuidance, !audioActivationAttempted {
            do {
                try await dependencies.speaker.prepare()
                guard owned() else { throw CancellationError() }
                audioActivationAttempted = true
                try await dependencies.audioSession.activate()
                guard owned() else { throw CancellationError() }
            } catch {
                // A failed or superseded announcement must not replace the original failure.
                speaksGuidance = false
            }
        }

        if let guidance, speaksGuidance, owned() {
            Self.guidanceLogger.info("event=failureGuidance kind=\(outcome.logKind, privacy: .public)")
            begin(guidance)
            // Stop speech independently. The parent must always finish audio cleanup.
            let speech = Task { @MainActor in
                await Self.speak(guidance, speaker: dependencies.speaker, owned: owned, mouth: mouth)
            }
            speechTask = speech
            await speech.value
            if speechTask == speech { speechTask = nil }
            end()
        }

        await dependencies.speaker.stop()
        if audioActivationAttempted {
            await dependencies.audioSession.deactivate()
        }
    }

    private static func speak(_ guidance: String, speaker: any SpeechSpeaking,
                              owned: () -> Bool, mouth: (MouthPose) -> Void) async {
        guard !Task.isCancelled, owned() else { return }
        var mouthSequence = SpeechMouthPoseSequence()
        do {
            let stream = try await speaker.speak(guidance)
            for try await event in stream {
                guard !Task.isCancelled, owned() else { break }
                switch event {
                case .started:
                    mouth(.small)
                case .willSpeak:
                    mouth(mouthSequence.nextWordPose())
                case .finished, .cancelled:
                    mouth(.closed)
                }
            }
        } catch {}
    }
}
