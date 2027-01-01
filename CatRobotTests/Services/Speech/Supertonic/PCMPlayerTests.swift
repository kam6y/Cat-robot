import AVFAudio
import XCTest
@testable import CatRobot

/// Runs the real engine and player node offline, so no speaker is needed.
/// The played-back callback needs real output hardware, so these tests end playback with `stop()`.
@MainActor
final class PCMPlayerTests: XCTestCase {
    func testReportsStartOnceAudioIsRenderedAndStopsTheEngineWhenCancelled() async throws {
        let engine = try OfflineEngine.make()
        let player = PCMPlayer(engine: engine)

        let received = try await playThenStop(player, on: engine)

        XCTAssertEqual(received, [.started, .cancelled])
        XCTAssertFalse(engine.isRunning)
        let next = try await playThenStop(player, on: engine)
        XCTAssertEqual(next, [.started, .cancelled])
    }

    func testWaitsForTheFirstRenderBeforeAskingForThePlaybackTime() async throws {
        let engine = try OfflineEngine.make()
        let player = PCMPlayer(engine: engine)

        let received = try await playThenStop(player, on: engine, renderDelay: .milliseconds(50))

        XCTAssertEqual(received, [.started, .cancelled])
    }

    func testStoppedEngineFailsPlaybackAndCanPlayTheNextSentence() async throws {
        let engine = try OfflineEngine.make()
        let player = PCMPlayer(engine: engine)
        let events = try player.play(makePCM())
        let deadline = Task {
            try await Task.sleep(for: .seconds(2))
            await player.stop()
        }
        defer { deadline.cancel() }
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
        try engine.render(frames: 4_800)
        var received: [SpeechEvent] = []
        do {
            for try await event in events {
                received.append(event)
                if event == .started {
                    engine.stop()
                    NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
                }
            }
            XCTFail("A stopped engine must not finish the sentence successfully")
        } catch {
            XCTAssertEqual(error as? ConversationServiceError, .speechSynthesisFailed)
        }
        deadline.cancel()
        XCTAssertEqual(received, [.started])
        let next = try await playThenStop(player, on: engine)
        XCTAssertEqual(next, [.started, .cancelled])
    }

    func testCancelledTaskCannotStartPlaybackAndNextSentenceCanPlay() async throws {
        let engine = try OfflineEngine.make()
        let player = PCMPlayer(engine: engine)
        let pcm = makePCM()
        let cancelled = Task { @MainActor in
            try player.play(pcm)
        }
        // This actor cannot run the new task until we suspend.
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            XCTFail("A cancelled request started playback")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertFalse(engine.isRunning)
        if engine.isRunning { await player.stop() }

        let received = try await playThenStop(player, on: engine)
        XCTAssertEqual(received, [.started, .cancelled])
    }

    func testConnectionFailureLeavesThePlayerReadyForTheNextSentence() async throws {
        try await checkRecovery(from: .connect, errorDomain: CocoaError.errorDomain)
    }

    func testEngineStartFailureLeavesThePlayerReadyForTheNextSentence() async throws {
        try await checkRecovery(from: .start, errorDomain: CocoaError.errorDomain)
    }

    func testEngineStoppingBeforePlaybackLeavesThePlayerReadyForTheNextSentence() async throws {
        try await checkRecovery(from: .stopBeforePlay, errorDomain: Self.playerErrorDomain)
    }

    func testDisconnectedOutputStopsTheEngineAndLeavesThePlayerReady() async throws {
        try await checkRecovery(from: .disconnectBeforePlay, errorDomain: Self.playerErrorDomain)
    }

    /// The domain AVFAudio uses when the real player node refuses to start.
    private static let playerErrorDomain = "com.apple.coreaudio.avfaudio"

    private func checkRecovery(
        from step: OfflineEngine.Step,
        errorDomain: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let engine = try OfflineEngine.make()
        let player = PCMPlayer(engine: engine)
        engine.failingStep = step

        do {
            _ = try player.play(makePCM())
            XCTFail("Expected playback to fail", file: file, line: line)
        } catch {
            XCTAssertEqual((error as NSError).domain, errorDomain, file: file, line: line)
        }
        XCTAssertEqual(engine.reachedStep, step, file: file, line: line)
        XCTAssertFalse(engine.isRunning, file: file, line: line)

        engine.failingStep = nil
        let received = try await playThenStop(player, on: engine)
        XCTAssertEqual(received, [.started, .cancelled], file: file, line: line)
    }

    private func playThenStop(
        _ player: PCMPlayer,
        on engine: OfflineEngine,
        renderDelay: Duration = .zero
    ) async throws -> [SpeechEvent] {
        let events = try player.play(makePCM())
        var received: [SpeechEvent] = []
        let reader = Task { @MainActor in
            for try await event in events {
                received.append(event)
                if event == .started { await player.stop() }
            }
        }
        defer { reader.cancel() }
        if renderDelay != .zero {
            try await Task.sleep(for: renderDelay)
            XCTAssertTrue(received.isEmpty, "Playback reported an event before the first render")
        }
        try engine.render(frames: 4_800)
        // Without a start event the stream would never end, so stop it and let the caller's check fail.
        let deadline = Task {
            try await Task.sleep(for: .seconds(5))
            await player.stop()
        }
        defer { deadline.cancel() }
        try await reader.value
        return received
    }

    private func makePCM() -> SpeechPCM {
        SpeechPCM(samples: (0..<9_600).map { sin(Float($0) * 0.1) * 0.5 }, sampleRate: 48_000)
    }
}

private final class OfflineEngine: AVAudioEngine, @unchecked Sendable {
    enum Step { case connect, start, stopBeforePlay, disconnectBeforePlay }

    var failingStep: Step?
    private(set) var reachedStep: Step?

    static func make() throws -> OfflineEngine {
        let engine = OfflineEngine()
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4_800)
        return engine
    }

    override func connectNode(_ node1: AVAudioNode, to node2: AVAudioNode, format: AVAudioFormat?) throws {
        if reach(.connect) { throw CocoaError(.featureUnsupported) }
        try super.connectNode(node1, to: node2, format: format)
    }

    override func start() throws {
        if reach(.start) { throw CocoaError(.featureUnsupported) }
        try super.start()
        // The audio route can disappear between starting the engine and the player node.
        if reach(.stopBeforePlay) { stop() }
        if reach(.disconnectBeforePlay) { disconnectNodeInput(mainMixerNode) }
    }

    private func reach(_ step: Step) -> Bool {
        guard failingStep == step else { return false }
        reachedStep = step
        return true
    }

    func render(frames: AVAudioFrameCount) throws {
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: manualRenderingFormat, frameCapacity: frames))
        let status = try renderOffline(frames, to: buffer)
        XCTAssertEqual(status, .success)
        XCTAssertEqual(buffer.frameLength, frames)
    }
}
