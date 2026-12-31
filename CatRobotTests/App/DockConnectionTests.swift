import XCTest
@testable import CatRobot

@MainActor
final class DockConnectionTests: XCTestCase {
    private final class Clock: RobotClock {
        var now: TimeInterval = 0
        func sleep(until deadline: TimeInterval) async throws { now = deadline }
    }

    func testForegroundRequestHasOneDeadlineIncludingTheFinalRead() async {
        for finalRead in [4.99, 5.0, 5.01] {
            let clock = Clock(), selected = UUID(), wake = WakeRequest()
            var matches = 0
            var presentations = 0
            let probe = DockConnection(clock: clock, target: { selected }, read: {
                guard clock.now >= 4.75 else { return .waiting }
                matches += 1
                if matches == 2 { clock.now = finalRead }
                return .connected([selected])
            })
            await wake.dock(probe) {
                presentations += 1
                clock.now += 20 // A successful Face ID check can finish later.
            }
            XCTAssertEqual(presentations, finalRead < 5 ? 1 : 0)
            XCTAssertEqual(wake.take(), finalRead < 5 ? .dock : .ordinary)
        }
    }

    func testPreparationUsesShortWaitAndConnectedListUsesNormalCadence() async {
        let clock = Clock(), selected = UUID()
        var samples: [TimeInterval] = []
        let probe = DockConnection(clock: clock, target: { selected }, read: {
            samples.append(clock.now)
            if samples.count == 1 { return .waiting }
            return .connected(samples.count == 2 ? [] : [selected])
        })
        let result = await probe.waitForMatch(until: probe.deadline)
        XCTAssertEqual(result, selected)
        XCTAssertEqual(samples, [0, 0.05, 0.30])
    }

    func testWaitForSelectedOnly() async {
        let selected = UUID(), other = UUID()
        for arrival in [0.0, 4.75, 5.0] {
            let clock = Clock()
            let probe = DockConnection(clock: clock, target: { selected }, read: {
                .connected(clock.now < arrival ? [other] : [other, selected])
            })
            let matched = await probe.waitForMatch(until: probe.deadline)
            XCTAssertEqual(matched, arrival < 5 ? selected : nil)
            XCTAssertEqual(clock.now, arrival)
        }
    }

    func testRefusesMissingTargetPowerOffAndChangedSelection() async {
        let clock = Clock(), selected = UUID(), other = UUID()
        let missing = DockConnection(clock: clock, target: { nil }, read: {
            XCTFail("A blocked request must not touch Bluetooth")
            return .unavailable
        })
        let absent = await missing.waitForMatch(until: missing.deadline)
        XCTAssertNil(absent)
        let off = DockConnection(clock: clock, target: { selected }, read: { .unavailable })
        let unavailable = await off.waitForMatch(until: off.deadline)
        XCTAssertNil(unavailable)
        XCTAssertEqual(clock.now, 0)
        let changed = DockConnection(clock: clock, target: { clock.now == 0 ? selected : other },
                                     read: { clock.now == 0 ? .waiting : .connected([selected, other]) })
        let changedMatch = await changed.waitForMatch(until: changed.deadline)
        XCTAssertNil(changedMatch)
        XCTAssertEqual(clock.now, 0.05)
    }

    func testCancellationAndRecheckNeverAcceptStaleSelection() async {
        let clock = Clock(), selected = UUID()
        let probe = DockConnection(clock: clock, target: { selected }, read: { .connected([selected]) })
        let task = Task { @MainActor in await probe.waitForMatch(until: probe.deadline) }
        task.cancel()
        let result = await task.value
        XCTAssertNil(result)
        XCTAssertTrue(probe.isConnected(selected))
        XCTAssertFalse(probe.isConnected(UUID()))
    }
}
