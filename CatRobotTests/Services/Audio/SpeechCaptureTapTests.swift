import AVFAudio
import XCTest
@testable import CatRobot

/// Taps a player node in an offline engine, so no microphone is needed.
@MainActor
final class SpeechCaptureTapTests: XCTestCase {
    func testReadOnlyTapDeliversSamplesAndTimesInOrder() async throws {
        let source = try OfflineSource()
        let recorded = TapRecorder()
        try source.node.installCaptureTap(format: source.format) { buffer, time in
            recorded.append(buffer, at: time)
        }

        try source.play()

        let isComplete = await pollUntil { recorded.samples.count >= source.samples.count }
        XCTAssertTrue(isComplete)
        XCTAssertEqual(Array(recorded.samples.prefix(source.samples.count)), source.samples)
        let times = recorded.sampleTimes
        XCTAssertGreaterThan(times.count, 1)
        XCTAssertTrue(zip(times, times.dropFirst()).allSatisfy(<), "\(times)")
    }

    func testOccupiedBusIsACaptureFailureAndTheBusCanBeUsedAgain() async throws {
        let source = try OfflineSource()
        try source.node.installCaptureTap(format: source.format) { _, _ in }

        XCTAssertThrowsError(try source.node.installCaptureTap(format: source.format) { _, _ in }) { error in
            XCTAssertEqual(error as? ConversationServiceError, .speechCaptureFailed)
        }

        source.node.removeTap(onBus: 0)
        let recorded = TapRecorder()
        try source.node.installCaptureTap(format: source.format) { buffer, time in
            recorded.append(buffer, at: time)
        }
        try source.play()
        let isReceiving = await pollUntil { !recorded.samples.isEmpty }
        XCTAssertTrue(isReceiving)
    }
}

private final class OfflineSource {
    let node = AVAudioPlayerNode()
    let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    let samples = (0..<19_200).map { sin(Float($0) * 0.1) * 0.5 }
    private let engine = AVAudioEngine()

    init() throws {
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4_800)
        engine.attach(node)
        try engine.connectNode(node, to: engine.mainMixerNode, format: format)
    }

    func play() throws {
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)))
        buffer.frameLength = buffer.frameCapacity
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: $0.count) }
        try engine.start()
        node.scheduleBuffer(buffer, completionHandler: nil)
        try node.playAudio()
        let output = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800))
        for _ in 0..<8 { _ = try engine.renderOffline(4_800, to: output) }
    }
}

/// Takes a private copy during the callback, as the speech conversion path does.
private final class TapRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [(buffer: AVAudioPCMBuffer, sampleTime: AVAudioFramePosition)] = []

    func append(_ buffer: AVReadOnlyAudioPCMBuffer, at time: AVAudioTime) {
        let copy = AVAudioPCMBuffer(copying: buffer)
        lock.withLock { chunks.append((copy, time.sampleTime)) }
    }

    var samples: [Float] {
        lock.withLock {
            chunks.flatMap { chunk in
                Array(UnsafeBufferPointer(start: chunk.buffer.floatChannelData![0], count: Int(chunk.buffer.frameLength)))
            }
        }
    }

    var sampleTimes: [AVAudioFramePosition] {
        lock.withLock { chunks.map(\.sampleTime) }
    }
}
