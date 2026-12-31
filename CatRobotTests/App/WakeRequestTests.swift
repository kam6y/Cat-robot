import AppIntents
import XCTest
import WidgetKit
@testable import CatRobot

@MainActor
final class WakeRequestTests: XCTestCase {
    private func runControl(_ intent: some OpenIntent) async throws {
        _ = try await intent.perform()
    }

    func testControlOpensConversationInMainAppAndWakesOnce() async throws {
        let intent = OpenCaRotIntent()
        XCTAssertEqual(intent.target, .conversation)
        XCTAssertEqual(OpenCaRotIntent.allowedExecutionTargets, .main)
        XCTAssertEqual(OpenCaRotIntent.authenticationPolicy, .requiresLocalDeviceAuthentication)
        XCTAssertFalse(OpenCaRotIntent.isDiscoverable)
        let request = WakeRequest.shared
        defer { request.cancel() }
        try await runControl(intent)
        XCTAssertEqual(request.take(), .manual)
        XCTAssertEqual(request.take(), .ordinary)
    }

    func testCancelledControlDoesNotWake() async {
        let request = WakeRequest.shared
        defer { request.cancel() }
        let task = Task { @MainActor in try await self.runControl(OpenCaRotIntent()) }
        task.cancel()
        do {
            try await task.value
            XCTFail("Cancelled control should stop before waking")
        } catch is CancellationError {} catch { XCTFail(String(describing: error)) }
        XCTAssertEqual(request.take(), .ordinary)
    }

    func testAutomaticWakeRevalidatesAfterForeground() async {
        for foregroundFirst in [true, false] {
            for stillConnected in [true, false] {
                let wake = WakeRequest()
                let id = UUID()
                var connected = true
                let probe = DockConnection(clock: ManualRobotClock(), target: { id },
                                           read: { .connected(connected ? [id] : []) })
                await wake.dock(probe) {
                    if foregroundFirst { XCTAssertEqual(wake.take(), .wait) }
                    connected = stillConnected
                }
                XCTAssertEqual(wake.take(), stillConnected ? .dock : .sleep)
                XCTAssertEqual(wake.take(), .ordinary)
            }
        }
    }

    func testNoLaunchWithoutMatchOrAfterCancellation() async {
        let wake = WakeRequest()
        let id = UUID()
        let probe = DockConnection(clock: ManualRobotClock(), target: { id }, read: { .unavailable })
        await wake.dock(probe) { XCTFail("No match") }
        let connected = DockConnection(clock: ManualRobotClock(), target: { id }, read: { .connected([id]) })
        await wake.dock(connected) { throw CancellationError() }
        XCTAssertEqual(wake.take(), .ordinary)
        await wake.dock(connected) {
            XCTAssertEqual(wake.take(), .wait)
            throw CancellationError()
        }
        XCTAssertEqual(wake.take(), .sleep)
    }

    func testManualWinsAndInterruptedRequestsDoNotReplay() async {
        let wake = WakeRequest()
        let id = UUID()
        let probe = DockConnection(clock: ManualRobotClock(), target: { id }, read: { .connected([id]) })
        await wake.dock(probe) {
            await wake.dock(probe) { XCTFail("Duplicate foreground request") }
            wake.manual()
        }
        XCTAssertEqual(wake.take(), .manual)
        XCTAssertEqual(wake.take(), .ordinary)
        await wake.dock(probe) { wake.cancel() }
        XCTAssertEqual(wake.take(), .ordinary)
    }

    func testManualWhilePollingDoesNotReopen() async {
        let wake = WakeRequest(), clock = ManualRobotClock()
        let id = UUID()
        let probe = DockConnection(clock: clock, target: { id }, read: {
            clock.now == 0 ? .waiting : .connected([id])
        })
        let task = Task { await wake.dock(probe) { XCTFail("Late automatic launch") } }
        await robotDrain()
        XCTAssertEqual(clock.pendingSleepCount, 1)
        wake.manual()
        await clock.advance(by: 0.25)
        await task.value
        XCTAssertEqual(wake.take(), .manual)
    }

    func testLatePresentationCannotFinishANewerRequestForTheSameRobot() async {
        let wake = WakeRequest(), robot = UUID()
        let dock = DockConnection(clock: ManualRobotClock(), target: { robot }, read: { .connected([robot]) })
        for cancelFirst in [false, true] {
            let first = ConversationTestGate()
            var presenting = false
            let pending = Task { @MainActor in
                await wake.dock(dock) {
                    presenting = true
                    await first.wait()
                    if cancelFirst { throw CancellationError() }
                }
            }
            guard await pollUntil({ presenting }) else {
                pending.cancel()
                await first.open()
                await pending.value
                return XCTFail("First dock request never reached presentation")
            }
            wake.manual()
            XCTAssertEqual(wake.take(), .manual)
            let revision = wake.revision
            var presentedAgain = false
            await wake.dock(dock) {
                presentedAgain = true
                XCTAssertEqual(wake.take(), .wait)
                await first.open()
                await pending.value
                XCTAssertEqual(wake.revision, revision)
                XCTAssertEqual(wake.take(), .wait)
            }
            if !presentedAgain {
                await first.open()
                await pending.value
                return XCTFail("Second dock request never reached presentation")
            }
            XCTAssertEqual(wake.revision, revision + 1)
            XCTAssertEqual(wake.take(), .dock)
            XCTAssertEqual(wake.take(), .ordinary)
        }
    }

    func testOnlyTheSleepingWidgetWakes() {
        let wake = WakeRequest()
        let activity = NSUserActivity(activityType: "widget")
        activity.userInfo = [WidgetCenter.UserInfoKey.kind: "unrelated"]
        wake.widget(activity)
        XCTAssertEqual(wake.take(), .ordinary)
        activity.userInfo = [WidgetCenter.UserInfoKey.kind: "CaRotSleepingWidget"]
        wake.widget(activity)
        XCTAssertEqual(wake.take(), .manual)
    }
}
