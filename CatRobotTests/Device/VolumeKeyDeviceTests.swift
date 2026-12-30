import AVFAudio
import UIKit
import XCTest
@testable import CatRobot

/// Explicit hardware tests only. Ordinary runs do not touch Bluetooth or audio.
@MainActor
final class VolumeKeyDeviceTests: XCTestCase {
    /// Explicitly selected 5E8E only. Exercise the real write queue and read back on the same phone.
    func testPairedVolumeAdjustment() async throws {
#if targetEnvironment(simulator) || !DEBUG
        throw XCTSkip("Requires a paired iPhone")
#else
        let env = ProcessInfo.processInfo.environment
        guard env["CAROT_VOLUME_TEST"] == "CaRot-5E8E" else { throw XCTSkip("Opt in to hardware testing") }
        try await ResponseLatencyDeviceBenchmark.waitForForeground()
        let preferences = RobotPreferences()
        guard preferences.selectedDevice?.name == env["CAROT_VOLUME_TEST"] else { return XCTFail("Wrong robot") }
        let clock = SystemRobotClock()
        let link = RobotLink(transport: CoreBluetoothRobotTransport(), clock: clock, preferences: preferences)
        let audio = AppleAudioSessionController()
        let app = UIApplication.shared
        let idle = app.isIdleTimerDisabled
        app.isIdleTimerDisabled = true
        defer { app.isIdleTimerDisabled = idle; link.suspend() }
        link.resume()
        let deadline = clock.now + 12
        while !link.snapshot.isVolumeReady(at: clock.now) {
            guard clock.now < deadline, app.applicationState == .active else { return XCTFail("Remote not ready") }
            try await Task.sleep(for: .milliseconds(50))
        }
        let connection = link.snapshot.connectionID
        try await audio.activate()
        var initial: Float?
        do {
            try await Task.sleep(for: .seconds(1))
            let session = AVAudioSession.sharedInstance()
            let route = session.currentRoute.outputs.map(\.uid)
            let start = audio.outputVolume
            initial = start
            print("CAROT_LEVEL start=\(start) route=\(session.currentRoute.outputs.map { $0.portType.rawValue })")
            guard !route.isEmpty, (0.2...0.6).contains(start) else { throw RobotLinkFailure.notReady }
            let controller = VolumeController(link: link, audio: audio, clock: clock)
            let events = audio.events
            let observer = Task {
                for await event in events {
                    print("CAROT_EVENT \(clock.now) \(event) \(audio.outputVolume)")
                }
            }
            defer { observer.cancel() }
            let inactive = NotificationCenter.default.addObserver(forName: UIApplication.willResignActiveNotification,
                object: nil, queue: .main) { _ in MainActor.assumeIsolated { link.suspend() } }
            defer { NotificationCenter.default.removeObserver(inactive) }
            let target = Int((start * 100).rounded())
            let requests: [VolumeRequest] = env["CAROT_ZERO"] == "1"
                ? [.percent(0), .steps(1), .percent(target)] : [.steps(-3), .steps(3)]
            for request in requests {
                guard app.applicationState == .active, link.snapshot.connectionID == connection,
                      session.currentRoute.outputs.map(\.uid) == route else { throw RobotLinkFailure.disconnected }
                let before = audio.outputVolume
                let at = clock.now
                print("CAROT_BEGIN \(at) \(request) \(before)")
                let result = try await controller.adjust(request)
                let after = audio.outputVolume
                print("CAROT_END \(clock.now) \(request) \(result) \(after) elapsed=\(clock.now - at)")
                guard result == .changed else { throw RobotLinkFailure.valueMismatch }
                if request == .percent(0) { XCTAssertEqual(after, 0) }
                let down = request == .steps(-3) || request == .percent(0)
                guard down ? after < before : after > before else { throw RobotLinkFailure.valueMismatch }
                try await Task.sleep(for: .milliseconds(500))
                guard audio.outputVolume == after else { throw RobotLinkFailure.valueMismatch }
            }
            XCTAssertEqual(audio.outputVolume, start, accuracy: 0.03)
        } catch {
            if let initial {
                XCTFail("Volume test stopped. Original level \(initial), current \(audio.outputVolume). Restore manually if needed.")
            }
            await audio.deactivate()
            throw error
        }
        await audio.deactivate()
#endif
    }

    /// Readout only. Send one down and one up from the PWM-disabled console during observation.
    func testExternalVolumeKeys() async throws {
#if targetEnvironment(simulator) || !DEBUG
        throw XCTSkip("An iPhone and a paired remote are required")
#else
        guard ProcessInfo.processInfo.environment["CAROT_OBSERVE_VOLUME"] == "1" else {
            throw XCTSkip("Opt in only for an attended volume test")
        }
        try await ResponseLatencyDeviceBenchmark.waitForForeground()
        let app = UIApplication.shared
        let wasDisabled = app.isIdleTimerDisabled
        app.isIdleTimerDisabled = true
        defer { app.isIdleTimerDisabled = wasDisabled }
        let audio = AppleAudioSessionController()
        try await audio.activate()
        do {
            try await observeKeys(audio)
        } catch {
            await audio.deactivate()
            throw error
        }
        await audio.deactivate()
#endif
    }

    private func observeKeys(_ audio: AppleAudioSessionController) async throws {
        try await Task.sleep(for: .seconds(1))
        let session = AVAudioSession.sharedInstance()
        let route = session.currentRoute.outputs.map(\.uid)
        let events = audio.events
        let observer = Task {
            for await event in events {
                print("VOLUME_EVENT \(Date().timeIntervalSince1970) \(event) \(audio.outputVolume)")
            }
        }
        defer { observer.cancel() }
        let start = audio.outputVolume
        guard !route.isEmpty, start > 0, start < 1 else { return XCTFail("Set a low, nonzero volume") }
        print("VOLUME_BASE \(Date().timeIntervalSince1970) \(start) \(session.currentRoute.outputs.map { $0.portType.rawValue })")
        var samples = [start]
        let deadline = ProcessInfo.processInfo.systemUptime + 60
        var end = deadline
        while ProcessInfo.processInfo.systemUptime < end {
            try await Task.sleep(for: .milliseconds(20))
            guard UIApplication.shared.applicationState == .active,
                  session.currentRoute.outputs.map(\.uid) == route else { return XCTFail("Session changed") }
            let value = audio.outputVolume
            guard value != samples.last else { continue }
            print("VOLUME_CHANGE \(Date().timeIntervalSince1970) \(value)")
            samples.append(value)
            if samples.count == 3 { end = ProcessInfo.processInfo.systemUptime + 2 }
        }
        print("VOLUME_SAMPLES \(samples)")
        guard samples.count == 3 else { return XCTFail("Expected exactly one change per key") }
        XCTAssertLessThan(samples[1], start)
        XCTAssertGreaterThan(samples[2], samples[1])
        XCTAssertEqual(samples[2], start, accuracy: 0.001)
    }
}
