import AVFAudio
import XCTest
@testable import CatRobot

/// Only a deliberately selected iPhone run may open the microphone or play sound.
@MainActor
final class AudioSessionDeviceTests: XCTestCase {
    func testCaptureRestartsAfterDeactivationAndPlayback() async throws {
#if targetEnvironment(simulator) || !DEBUG
        throw XCTSkip("Requires a physical iPhone and a Debug test host")
#else
        let env = ProcessInfo.processInfo.environment
        // The dedicated host keeps the live conversation, Hermes and robot offline.
        guard env["SUPER_INTEGRATION_TESTS"] == "1", env["CAROT_AUDIO_TEST"] == "1" else {
            throw XCTSkip("Opt in to microphone and speaker testing")
        }
        try await ResponseLatencyDeviceBenchmark.waitForForeground()
        guard await MicrophonePermissionService().requestAccess() else {
            return XCTFail("Microphone access required")
        }
        let audio = AppleAudioSessionController()
        let frames = MicrophoneFrames()
        let service = SmartTurnService(makeScorer: { EndpointPreparationScorer() }, makeVAD: { frames })
        let recognizer = AppleSpeechRecognizer(audioTurnService: service)
        let root = try XCTUnwrap(Bundle.main.resourceURL)
        let engine = SupertonicEngine(root: root.appendingPathComponent("Supertonic"),
                                     manifest: root.appendingPathComponent("supertonic-manifest.json"))
        let speaker = SupertonicSentenceSpeaker(engine: engine, voice: { .f1 })
        addTeardownBlock {
            await speaker.stop()
            await recognizer.shutdown()
            await audio.deactivate()
        }

        try await speaker.prepare()
        let startedOnBluetooth = hasBluetoothOutput
        print("Audio session test started on Bluetooth:", startedOnBluetooth)
        let sessionEvents = audio.events
        let monitor = Task {
            for await event in sessionEvents {
                XCTAssertNotEqual(event, .routeChanged, "Conversation would pause without switching devices")
            }
        }
        defer { monitor.cancel() }

        try await audio.activate()
        try await checkInput(recognizer, frames: frames)
        if startedOnBluetooth { XCTAssertTrue(hasBluetoothOutput) }
        await checkAppDeactivation(audio)
        try await audio.activate()
        let playback = try await speaker.speak("きこえるかな？")
        let timeout = Task {
            try await Task.sleep(for: .seconds(15))
            await speaker.stop()
        }
        defer { timeout.cancel() }
        var events: [SpeechEvent] = []
        for try await event in playback {
            if startedOnBluetooth { XCTAssertTrue(hasBluetoothOutput) }
            events.append(event)
        }
        XCTAssertEqual(events, [.started, .finished])
        try await checkInput(recognizer, frames: frames)
        if startedOnBluetooth { XCTAssertTrue(hasBluetoothOutput) }
#endif
    }

    private var hasBluetoothOutput: Bool {
        AVAudioSession.sharedInstance().currentRoute.outputs.contains {
            $0.portType == .bluetoothA2DP || $0.portType == .bluetoothHFP
        }
    }

    private func checkAppDeactivation(_ audio: AppleAudioSessionController) async {
        let inactive = XCTestExpectation(description: "System delivers the app deactivation context")
        let token = NotificationCenter.default.addObserver(
            forName: AVAudioSession.didBecomeInactiveNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { notification in
            let context = notification.userInfo?[AVAudioSession.deactivationContextKey] as? any AudioDeactivationContext
            XCTAssertEqual(context?.source, .app)
            inactive.fulfill()
        }
        defer { NotificationCenter.default.removeObserver(token) }
        await audio.deactivate()
        let result = await XCTWaiter.fulfillment(of: [inactive], timeout: 3)
        XCTAssertEqual(result, .completed)
    }

    private func checkInput(_ recognizer: AppleSpeechRecognizer, frames: MicrophoneFrames) async throws {
        try await recognizer.prepare()
        let before = frames.count
        let stream = try await recognizer.start()
        let received = await pollUntil(timeout: .seconds(5)) { frames.count >= before + 5 }
        await recognizer.stop()
        for try await _ in stream {} // Propagate analyzer errors without logging any speech.
        XCTAssertTrue(received, "No new microphone frames reached the capture pipeline")
    }
}

/// Count full VAD frames without requiring speech, storing samples or triggering a reply.
private final class MicrophoneFrames: VoiceActivityScoring, @unchecked Sendable {
    private let lock = NSLock()
    private var total = 0
    var count: Int { lock.withLock { total } }

    func speechProbability(samples: [Float]) throws -> Float {
        lock.withLock { total += 1 }
        return 0
    }

    func speechProbabilityOfTail(samples: [Float]) throws -> Float { 0 }
}
