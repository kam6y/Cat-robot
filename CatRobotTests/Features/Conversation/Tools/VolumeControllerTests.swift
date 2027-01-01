import XCTest
@testable import CatRobot

@MainActor
final class VolumeControllerTests: XCTestCase {
    private final class Audio: VolumeOutputReading {
        let hub = AudioSessionEventBroadcastHub()
        var events: AsyncStream<AudioSessionEvent> { hub.makeStream() }
        var outputVolume: Float = 0.5
    }

    private let h = RobotLinkHarness()
    private let audio = Audio()
    private let ready = robotStatus(flags: [.link, .volumeReady])
    private lazy var volume = VolumeController(link: h.link, audio: audio, clock: h.clock)
    private var keys: [VolumeKey] {
        h.transport.commands.compactMap { if case let .volume(key) = $0 { key } else { nil } }
    }

    private func begin(_ request: VolumeRequest, from start: Float = 0.5) async -> Task<VolumeResult, Error> {
        audio.outputVolume = start
        let task = Task { try await volume.adjust(request) }
        await h.drain()
        return task
    }

    private func change(_ value: Float) async {
        audio.outputVolume = value
        audio.hub.publish(.outputVolumeChanged)
        await h.clock.advance(by: 0.04)
    }

    private func nextReady() async {
        await h.clock.advance(by: 0.04)
        h.receiveStatus(ready)
        await h.drain()
        await h.clock.advance(by: 0.04)
    }

    private func finish(_ task: Task<VolumeResult, Error>, _ expected: VolumeResult,
                        file: StaticString = #filePath, line: UInt = #line) async throws {
        await h.clock.advance(by: 0.8)
        let result = try await task.value
        XCTAssertEqual(result, expected, file: file, line: line)
    }

    func testStopsOnCrossing() async throws {
        await h.connectReady(status: ready, capabilities: 6)
        let task = await begin(.percent(50), from: 0.38)
        XCTAssertEqual(keys, [.up])
        h.receiveStatus(ready)
        await h.drain()
        await change(0.46)
        XCTAssertEqual(keys, [.up], "Wait for a fresh ready after observing the change")
        await nextReady()
        XCTAssertEqual(keys, [.up, .up])
        await change(0.54)
        try await finish(task, .changed)
        XCTAssertEqual(keys, [.up, .up])
    }

    func testZeroAndBounds() async throws {
        await h.connectReady(status: ready, capabilities: 6)
        for (start, request, end) in [(Float(0), VolumeRequest.steps(1), Float(0.05)),
                                      (0.02, .percent(0), 0), (0.98, .percent(100), 1),
                                      (0.95, .steps(3), 1), (0.5, .points(-1), 0.45)] {
            let task = await begin(request, from: start)
            await change(end)
            try await finish(task, .changed)
            await nextReady()
        }
        for (start, request, expected) in [(Float(1), VolumeRequest.steps(1), VolumeResult.atLimit),
                                           (0, .points(-10), .atLimit), (0.47, .percent(50), .alreadyNear)] {
            audio.outputVolume = start
            let result = try await volume.adjust(request)
            XCTAssertEqual(result, expected)
        }
        XCTAssertEqual(keys, [.up, .down, .up, .up, .down])
    }

    func testUnavailableDoesNotSend() async throws {
        await h.connectReady(status: ready, capabilities: 2)
        let old = try await volume.adjust(.steps(1))
        XCTAssertEqual(old, .unavailable)
        h.transport.emit(.value(attempt: h.attempt, characteristic: .info, data: Data([1,0,4,0,1,6,0,0])))
        h.receiveStatus(robotStatus())
        await h.drain()
        let unready = try await volume.adjust(.steps(1))
        XCTAssertEqual(unready, .unavailable)
        h.receiveStatus(ready)
        await h.drain()
        await h.clock.advance(by: 1)
        let stale = try await volume.adjust(.steps(1))
        XCTAssertEqual(stale, .unavailable)
        XCTAssertTrue(keys.isEmpty)
    }

    func testNoRetryAfterTimeoutOrReverseOrMissingReady() async throws {
        await h.connectReady(status: ready, capabilities: 6)
        for value: Float in [0.5, 0.55, 0.45] {
            let task = await begin(.steps(-2))
            await change(value)
            try await finish(task, .unconfirmed)
            await nextReady()
        }
        XCTAssertEqual(keys, [.down, .down, .down])
    }

    func testRelativePointsUseOriginalValueAndWaitForReady() async throws {
        await h.connectReady(status: ready, capabilities: 6)
        let task = await begin(.points(-10))
        await change(0.45)
        await nextReady()
        audio.outputVolume = 0.4 // No callback. Read the actual value at the deadline.
        try await finish(task, .changed)
        XCTAssertEqual(keys, [.down, .down])
    }

    func testOutputChangedWhileQueuedDoesNotPress() async throws {
        await h.connectReady(status: ready, capabilities: 6)
        h.transport.canSendWriteWithoutResponse = false
        let task = await begin(.steps(1))
        audio.outputVolume = 0.6
        h.transport.canSendWriteWithoutResponse = true
        h.transport.emit(.readyToWrite(attempt: h.attempt))
        await h.drain()
        try await finish(task, .unconfirmed)
        XCTAssertTrue(keys.isEmpty)
    }

    func testNoRetryAfterRouteChangeOrCancellation() async throws {
        await h.connectReady(status: ready, capabilities: 6)
        for event in [AudioSessionEvent.routeChanged, .interruptionBegan, nil] {
            let task = await begin(.steps(3))
            if let event { audio.hub.publish(event) } else { task.cancel() }
            await h.drain()
            await change(0.55)
            await nextReady()
            await h.clock.advance(by: 0.8)
            do { _ = try await task.value; XCTFail("A cancelled turn must not speak") }
            catch is CancellationError {}
            await nextReady()
        }
        XCTAssertEqual(keys, [.up, .up, .up])
    }

    func testFirstConnectionCanFinishWhileWaitingForHermes() async throws {
        let id = MotionTurnID()
        volume.beginTurn(id)
        await h.connectReady(status: ready, capabilities: 6)
        let task = await MotionTurnContext.$current.withValue(id) { await begin(.steps(1)) }
        await change(0.55)
        try await finish(task, .changed)
        XCTAssertEqual(keys, [.up])
    }

    func testCancelBeforeQueueDrainsDoesNotWriteAnOldKey() async throws {
        await h.connectReady(status: ready, capabilities: 6)
        h.transport.canSendWriteWithoutResponse = false
        let task = await begin(.steps(1))
        XCTAssertTrue(keys.isEmpty)
        h.transport.canSendWriteWithoutResponse = true
        h.transport.emit(.readyToWrite(attempt: h.attempt))
        task.cancel()
        await h.drain()
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch is CancellationError {}
        XCTAssertTrue(keys.isEmpty)
    }

    func testDisconnectDiscardsRemainingSteps() async throws {
        await h.connectReady(status: ready, capabilities: 6)
        let task = await begin(.steps(2))
        await change(0.55)
        h.transport.emit(.disconnected(attempt: h.attempt, reason: .disconnected))
        await h.drain()
        try await finish(task, .unconfirmed)
        await h.clock.advance(by: 2)
        XCTAssertEqual(keys, [.up])
    }

    func testInterruptedAdjustmentCannotClearTheNextTurn() async throws {
        await h.connectReady(status: ready, capabilities: 6)
        let old = await begin(.steps(2))
        audio.hub.publish(.routeChanged)
        await h.drain()
        let next = await begin(.steps(-1))
        await h.clock.advance(by: 0.03)
        do { _ = try await old.value; XCTFail("A route change cancels the old request") }
        catch is CancellationError {}
        await change(0.45)
        try await finish(next, .changed)
        XCTAssertEqual(keys, [.up, .down])
    }

    /// One step takes 0.30–0.45 s on an iPhone, so the whole range needs more than six seconds.
    func testFullRangeFitsAtTheMeasuredPace() async throws {
        await h.connectReady(status: ready, capabilities: 6)
        let task = await begin(.percent(100), from: 0)
        for index in 1...16 {
            await h.clock.advance(by: 0.28)
            await change(Float(index) / 16)
            await nextReady()
        }
        try await finish(task, .changed)
        XCTAssertEqual(keys, Array(repeating: .up, count: 16))
    }

    func testTenSecondLimitStopsWithoutRepeating() async throws {
        await h.connectReady(status: ready, capabilities: 6)
        let task = await begin(.steps(16), from: 0)
        for index in 1...16 {
            await h.clock.advance(by: 0.6)
            await change(Float(index) / 20)
            await nextReady()
        }
        try await finish(task, .unconfirmed)
        XCTAssertEqual(keys, Array(repeating: .up, count: 14))
    }
}
