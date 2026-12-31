import AVFAudio
import Foundation
import UIKit
import XCTest
@testable import CatRobot

@MainActor
struct ResponseLatencyDeviceBenchmark {
    struct Change: Sendable { let milliseconds: Int; let text: String }
    struct Fixture: Sendable {
        let id: String
        let changes: [Change]
        let finishMilliseconds: Int
        var final: String { changes.last!.text }
    }
    static let fixtures: [Fixture] = [
        .init(id: "immediate", changes: [.init(milliseconds: 0, text: "こんにちは。")], finishMilliseconds: 0),
        .init(id: "delayed", changes: [.init(milliseconds: 0, text: "こんにちは。")], finishMilliseconds: 700),
        .init(id: "two-sentence", changes: [.init(milliseconds: 0, text: "こんにちは。"), .init(milliseconds: 300, text: "こんにちは。今日も遊ぼうね。")], finishMilliseconds: 700),
        .init(id: "quoted", changes: [.init(milliseconds: 0, text: "「3人で遊ぼうね。」")], finishMilliseconds: 900),
        .init(id: "mixed", changes: [.init(milliseconds: 0, text: "YouTubeで猫を観よう。")], finishMilliseconds: 700),
        .init(id: "long", changes: [.init(milliseconds: 0, text: "今日は窓のそばで日なたぼっこをしながら、ゆっくりお話ししようね。")], finishMilliseconds: 700)
    ]
    static let mode = "streamed"
    static var configuration: [String: Any] {
        ["repetitions": 3, "modes": [mode], "fixtures": fixtures.map { ["id": $0.id] },
         "clock": "monotonic request to PCM playback callback; not acoustic measurement"]
    }

    static func waitForForeground() async throws {
        let started = ProcessInfo.processInfo.systemUptime
        var announced = false
        while UIApplication.shared.applicationState != .active {
            if !announced { print("LATENCY_WAITING_FOR_FOREGROUND"); announced = true }
            guard ProcessInfo.processInfo.systemUptime - started < 120 else {
                throw XCTSkip("Keep the unlocked iPhone test app in foreground")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private static func activateAudio() async throws {
        try await waitForForeground()
        // Acquire the display assertion while active, rather than only during
        // XCTest's initially-background launch. Renew it before each trial.
        UIApplication.shared.isIdleTimerDisabled = false
        UIApplication.shared.isIdleTimerDisabled = true
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default)
        try session.setActive(true)
    }

    private enum BenchmarkFailure: Error { case trialFailed }

    static func run(engine: SupertonicEngine, runID: String, revision: String,
                    coolDown: @MainActor () async throws -> Double,
                    sample: @escaping @MainActor () -> [String: Any],
                    record: @MainActor ([String: Any]) throws -> Void) async throws {
        let voice = SpeechVoiceSettings().selected
        try await activateAudio()
        let warmup = SupertonicSentenceSpeaker(engine: engine, voice: { voice })
        try await warmup.prepare()
        for try await _ in try await warmup.speak("こんにちは。") {}
        for repetition in 0..<3 {
            for fixture in fixtures {
                let cooldown = try await coolDown()
                let row = try await trial(engine: engine, fixture: fixture, repetition: repetition, voice: voice,
                                          runID: runID, revision: revision, cooldown: cooldown, sample: sample)
                try record(row)
                if row["outcome"] as? String != "success" { throw BenchmarkFailure.trialFailed }
            }
        }
    }

    private static func trial(engine: SupertonicEngine, fixture: Fixture, repetition: Int, voice: SpeechVoicePreset,
                              runID: String, revision: String, cooldown: Double,
                              sample: @escaping @MainActor () -> [String: Any]) async throws -> [String: Any] {
        try await activateAudio()
        let speaker = SupertonicSentenceSpeaker(engine: engine, voice: { voice })
        try await speaker.prepare()
        var inputs: [[String: Any]] = []
        var synthesis: [[String: Any]] = []
        speaker.onInput = { original, spoken in inputs.append(["original": original, "spoken": spoken]) }
        speaker.onSynthesis = { ordinal, point in synthesis.append(["sentenceOrdinal": ordinal, "point": point, "at": ProcessInfo.processInfo.systemUptime]) }
        let sink = RecordingReplyTraceSink()
        let trace = ReplyTrace(sink: sink, now: { ProcessInfo.processInfo.systemUptime })
        let coordinator = ReplyPlaybackCoordinator(reply: Replay(fixture: fixture), speaker: speaker)
        let before = String(describing: ProcessInfo.processInfo.thermalState)
        var samples = [sample()]
        let sampler = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { break }
                samples.append(sample())
            }
        }
        var timedOut = false
        let deadline = Task {
            do { try await Task.sleep(for: .seconds(90)); timedOut = true; await coordinator.cancelAndWait() } catch {}
        }
        var response = "", outcome = "success", failure = ""
        do { response = try await coordinator.run(prompt: "固定の返事の計測", trace: trace, onUpdate: { _ in }) }
        catch {
            outcome = timedOut ? "timeout" : "failed"
            failure = (error as? ConversationServiceError).map { String(describing: $0) } ?? String(describing: type(of: error))
        }
        deadline.cancel(); await deadline.value
        sampler.cancel(); await sampler.value; samples.append(sample())
        await speaker.stop()
        if outcome == "success", response != fixture.final { outcome = "failed"; failure = "responseMismatch" }
        if outcome != "success" { XCTFail("Latency \(fixture.id): \(failure)") }
        let events = try JSONSerialization.jsonObject(with: JSONEncoder().encode(sink.events))
        print("LATENCY_TRIAL \(fixture.id) \(repetition) \(outcome)")
        return ["runID": runID, "sourceRevision": revision, "stage": "latency", "fixture": fixture.id, "repetition": repetition,
                "mode": mode, "voice": voice.rawValue,
                // Declared configuration, checked against the tested production source;
                // these three fields are not runtime engine telemetry.
                "steps": 8, "threads": 2, "speed": 1.05,
                "applicationStateRawValue": UIApplication.shared.applicationState.rawValue,
                "thermalBefore": before, "thermalAfter": String(describing: ProcessInfo.processInfo.thermalState),
                "cooldownSeconds": cooldown, "footprintSamples": samples,
                "events": events, "synthesis": synthesis, "inputs": inputs, "response": response, "outcome": outcome, "error": failure]
    }

    /// Hermes と同じく、途中の本文は確定前として、終わりに全体を確定した本文として届ける。
    private struct Replay: ReplyGenerating {
        let fixture: Fixture
        func reset() async {}
        func streamReply(to utterance: String) async throws -> AsyncThrowingStream<String, Error> {
            AsyncThrowingStream { $0.yield(fixture.final); $0.finish() }
        }
        func streamReplyDrafts(to utterance: String) async throws -> AsyncThrowingStream<ReplyDraft, Error>? {
            let pair = AsyncThrowingStream<ReplyDraft, Error>.makeStream()
            let task = Task {
                let clock = ContinuousClock()
                let start = clock.now
                do {
                    for change in fixture.changes {
                        try await clock.sleep(until: start.advanced(by: .milliseconds(change.milliseconds)))
                        try Task.checkCancellation()
                        pair.continuation.yield(.provisional(segment: 0, text: change.text))
                    }
                    try await clock.sleep(until: start.advanced(by: .milliseconds(fixture.finishMilliseconds)))
                    try Task.checkCancellation()
                    pair.continuation.yield(.confirmed(fixture.final))
                    pair.continuation.finish()
                } catch { pair.continuation.finish(throwing: error) }
            }
            pair.continuation.onTermination = { _ in task.cancel() }
            return pair.stream
        }
    }
}
