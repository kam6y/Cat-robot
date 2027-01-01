import AVFAudio
import CoreMedia
import Speech
import XCTest
@testable import CatRobot

final class SpeechAudioConverterTests: XCTestCase {
    func testMatchingFormatProducesAnalyzerInputWithSourceTimestamp() throws {
        let format = makeAnalyzerFormat(sampleRate: 48_000)
        let buffer = makeBuffer(format: format, frameCount: 480)
        let converter = try SpeechAudioConverter(
            sourceFormat: format,
            analyzerFormat: format,
            backendFactory: { _, _ in
                XCTFail("Matching formats must not create a conversion backend")
                return nil
            }
        )

        let output = try converter.convert(
            buffer,
            at: AVAudioTime(sampleTime: 960, atRate: 48_000)
        )

        XCTAssertEqual(output.count, 1)
        let actualBuffer = output[0].buffer
        XCTAssertEqual(actualBuffer.format, buffer.format)
        XCTAssertEqual(actualBuffer.frameLength, buffer.frameLength)
        let actualSamples = try XCTUnwrap(actualBuffer.int16ChannelData?[0])
        let expectedSamples = try XCTUnwrap(buffer.int16ChannelData?[0])
        XCTAssertEqual(
            Array(UnsafeBufferPointer(start: actualSamples, count: Int(actualBuffer.frameLength))),
            Array(UnsafeBufferPointer(start: expectedSamples, count: Int(buffer.frameLength)))
        )
        XCTAssertEqual(
            output[0].startTime,
            CMTime(value: 960, timescale: 48_000)
        )
    }

    func testAnalyzerInputKeepsTheFormatLengthAndStartTime() throws {
        let format = makeAnalyzerFormat(sampleRate: 16_000)
        let startTime = CMTime(value: 320, timescale: 16_000)
        let chunk = SpeechAudioChunk(
            buffer: makeBuffer(format: format, frameCount: 160),
            startTime: startTime
        )

        let input = chunk.analyzerInput

        XCTAssertEqual(input.bufferFormat, format)
        XCTAssertEqual(input.bufferDuration, CMTime(value: 160, timescale: 16_000))
        XCTAssertEqual(input.bufferStartTime, startTime)
    }

    func testMatchingFormatOmitsInvalidSampleTimestamp() throws {
        let format = makeAnalyzerFormat(sampleRate: 48_000)
        let converter = try SpeechAudioConverter(
            sourceFormat: format,
            analyzerFormat: format
        )

        let output = try converter.convert(
            makeBuffer(format: format, frameCount: 480),
            at: AVAudioTime(hostTime: 1)
        )

        XCTAssertNil(output[0].startTime)
    }

    func testTimestampWithSubHalfSampleRateIsOmitted() throws {
        let format = makeAnalyzerFormat(sampleRate: 48_000)
        let converter = try SpeechAudioConverter(
            sourceFormat: format,
            analyzerFormat: format
        )

        let output = try converter.convert(
            makeBuffer(format: format, frameCount: 480),
            at: AVAudioTime(sampleTime: 1, atRate: 0.25)
        )

        XCTAssertNil(output[0].startTime)
    }

    func testResamplesFortyEightKilohertzPCMToSixteenKilohertzPCM() throws {
        let sourceFormat = makeFormat(sampleRate: 48_000)
        let analyzerFormat = makeAnalyzerFormat(sampleRate: 16_000)
        let converter = try SpeechAudioConverter(
            sourceFormat: sourceFormat,
            analyzerFormat: analyzerFormat
        )

        let output = try converter.convert(
            makeBuffer(format: sourceFormat, frameCount: 4_800),
            at: AVAudioTime(sampleTime: 4_800, atRate: 48_000)
        )

        let converted = try XCTUnwrap(output.first)
        let convertedBuffer = converted.buffer
        XCTAssertGreaterThan(convertedBuffer.frameLength, 0)
        XCTAssertEqual(convertedBuffer.format.sampleRate, 16_000)
        XCTAssertEqual(convertedBuffer.format.channelCount, 1)
        XCTAssertEqual(convertedBuffer.format.commonFormat, .pcmFormatInt16)
        let samples = try XCTUnwrap(convertedBuffer.int16ChannelData?[0])
        XCTAssertTrue(UnsafeBufferPointer(start: samples, count: Int(convertedBuffer.frameLength)).contains { $0 != 0 })
        XCTAssertEqual(
            converted.startTime,
            CMTime(value: 4_800, timescale: 48_000)
        )
    }

    func testResampledOutputTimestampsRemainContinuousAcrossInputBuffers() throws {
        let sourceFormat = makeFormat(sampleRate: 48_000)
        let analyzerFormat = makeAnalyzerFormat(sampleRate: 16_000)
        let converter = try SpeechAudioConverter(
            sourceFormat: sourceFormat,
            analyzerFormat: analyzerFormat
        )

        let firstOutput = try converter.convert(
            makeBuffer(format: sourceFormat, frameCount: 4_800),
            at: AVAudioTime(sampleTime: 9_600, atRate: 48_000)
        )
        let secondOutput = try converter.convert(
            makeBuffer(format: sourceFormat, frameCount: 4_800),
            at: AVAudioTime(sampleTime: 1_000_000, atRate: 48_000)
        )

        let first = try XCTUnwrap(firstOutput.first)
        let second = try XCTUnwrap(secondOutput.first)
        let firstStart = try XCTUnwrap(first.startTime)
        let expectedSecondStart = CMTimeAdd(
            firstStart,
            CMTime(
                value: CMTimeValue(first.buffer.frameLength),
                timescale: 16_000
            )
        )
        XCTAssertEqual(second.startTime, expectedSecondStart)
    }

    func testOnlyFirstResampledBufferInitializesTimelineUntilFlushResetsIt() throws {
        let backend = FakeSpeechAudioConverterBackend(
            responses: [
                .init(
                    outcome: .init(status: .inputRanDry, error: nil),
                    frameLength: 100
                ),
                .init(
                    outcome: .init(status: .inputRanDry, error: nil),
                    frameLength: 100
                ),
                .init(
                    outcome: .init(status: .endOfStream, error: nil),
                    frameLength: 0
                ),
                .init(
                    outcome: .init(status: .inputRanDry, error: nil),
                    frameLength: 100
                ),
            ]
        )
        let converter = try makeConverter(backend: backend)

        let first = try converter.convert(
            makeBuffer(format: makeFormat(sampleRate: 48_000), frameCount: 480),
            at: AVAudioTime(hostTime: 1)
        )
        let second = try converter.convert(
            makeBuffer(format: makeFormat(sampleRate: 48_000), frameCount: 480),
            at: AVAudioTime(sampleTime: 48_000, atRate: 48_000)
        )

        XCTAssertNil(first[0].startTime)
        XCTAssertNil(second[0].startTime)

        _ = try converter.flush()
        let afterReset = try converter.convert(
            makeBuffer(format: makeFormat(sampleRate: 48_000), frameCount: 480),
            at: AVAudioTime(sampleTime: 96_000, atRate: 48_000)
        )
        XCTAssertEqual(
            afterReset[0].startTime,
            CMTime(value: 96_000, timescale: 48_000)
        )
    }

    func testConvertDrainsEveryHaveDataBufferWithoutResupplyingInput() throws {
        let backend = FakeSpeechAudioConverterBackend(
            responses: [
                .init(
                    outcome: .init(status: .haveData, error: nil),
                    frameLength: 100
                ),
                .init(
                    outcome: .init(status: .inputRanDry, error: nil),
                    frameLength: 40
                ),
            ]
        )
        let converter = try makeConverter(backend: backend)

        let outputs = try converter.convert(
            makeBuffer(format: makeFormat(sampleRate: 48_000), frameCount: 480),
            at: nil
        )

        XCTAssertEqual(outputs.map(\.buffer.frameLength), [100, 40])
        XCTAssertEqual(backend.receivedInputPresence, [true, false])
    }

    func testFlushReturnsRealPrimedFramesOnlyOnce() throws {
        let sourceFormat = makeFormat(sampleRate: 48_000)
        let analyzerFormat = makeAnalyzerFormat(sampleRate: 16_000)
        let converter = try SpeechAudioConverter(
            sourceFormat: sourceFormat,
            analyzerFormat: analyzerFormat
        )
        _ = try converter.convert(
            makeBuffer(format: sourceFormat, frameCount: 4_800),
            at: nil
        )

        let first = try converter.flush()
        let second = try converter.flush()

        let firstFrameCount = first.reduce(0) {
            $0 + Int($1.buffer.frameLength)
        }
        XCTAssertGreaterThan(firstFrameCount, 0)
        XCTAssertTrue(second.isEmpty)
    }

    func testEmptyResamplingBufferDoesNotDiscardPendingFlushTail() throws {
        let backend = FakeSpeechAudioConverterBackend(
            responses: [
                .init(
                    outcome: .init(status: .inputRanDry, error: nil),
                    frameLength: 100
                ),
                .init(
                    outcome: .init(status: .haveData, error: nil),
                    frameLength: 20
                ),
                .init(
                    outcome: .init(status: .endOfStream, error: nil),
                    frameLength: 0
                ),
            ]
        )
        let converter = try makeConverter(backend: backend)

        _ = try converter.convert(
            makeBuffer(format: makeFormat(sampleRate: 48_000), frameCount: 480),
            at: nil
        )
        let emptyOutput = try converter.convert(
            makeBuffer(format: makeFormat(sampleRate: 48_000), frameCount: 0),
            at: nil
        )
        let firstFlush = try converter.flush()
        let secondFlush = try converter.flush()

        XCTAssertTrue(emptyOutput.isEmpty)
        XCTAssertEqual(firstFlush.map(\.buffer.frameLength), [20])
        XCTAssertEqual(backend.resetCount, 1)
        XCTAssertTrue(secondFlush.isEmpty)
    }

    func testUnsupportedConversionThrowsCaptureFailure() {
        let invalid = AVAudioFormat(
            commonFormat: .otherFormat,
            sampleRate: 0,
            channels: 0,
            interleaved: false
        )!

        XCTAssertThrowsError(
            try SpeechAudioConverter(
                sourceFormat: invalid,
                analyzerFormat: makeAnalyzerFormat(sampleRate: 16_000)
            )
        ) { error in
            XCTAssertEqual(error as? ConversationServiceError, .speechCaptureFailed)
        }
    }

    func testConverterErrorStatusMapsToCaptureFailure() throws {
        let backend = FakeSpeechAudioConverterBackend(
            outcome: .init(status: .error, error: nil)
        )
        let converter = try makeConverter(backend: backend)

        XCTAssertThrowsError(
            try converter.convert(
                makeBuffer(format: makeFormat(sampleRate: 48_000), frameCount: 480),
                at: nil
            )
        ) { error in
            XCTAssertEqual(error as? ConversationServiceError, .speechCaptureFailed)
        }
    }

    func testConverterNSErrorMapsToCaptureFailure() throws {
        let backend = FakeSpeechAudioConverterBackend(
            outcome: .init(
                status: .inputRanDry,
                error: NSError(domain: "SpeechAudioConverterTests", code: 1)
            )
        )
        let converter = try makeConverter(backend: backend)

        XCTAssertThrowsError(
            try converter.convert(
                makeBuffer(format: makeFormat(sampleRate: 48_000), frameCount: 480),
                at: nil
            )
        ) { error in
            XCTAssertEqual(error as? ConversationServiceError, .speechCaptureFailed)
        }
    }
}

// Real microphone input remains Float32. AnalyzerInput on current iOS requires
// signed 16-bit PCM; the live driver obtains this via bestAvailableAudioFormat.
private func makeAnalyzerFormat(sampleRate: Double) -> AVAudioFormat {
    makeFormat(sampleRate: sampleRate, commonFormat: .pcmFormatInt16)
}

private func makeFormat(
    sampleRate: Double,
    commonFormat: AVAudioCommonFormat = .pcmFormatFloat32
) -> AVAudioFormat {
    AVAudioFormat(
        commonFormat: commonFormat,
        sampleRate: sampleRate,
        channels: 1,
        interleaved: false
    )!
}

private func makeBuffer(
    format: AVAudioFormat,
    frameCount: AVAudioFrameCount
) -> AVAudioPCMBuffer {
    let buffer = AVAudioPCMBuffer(
        pcmFormat: format,
        frameCapacity: frameCount
    )!
    buffer.frameLength = frameCount

    if let samples = buffer.floatChannelData?[0] {
        for index in 0..<Int(frameCount) {
            samples[index] = sin(Float(index) * 0.1)
        }
    } else if let samples = buffer.int16ChannelData?[0] {
        for index in 0..<Int(frameCount) {
            samples[index] = Int16(sin(Float(index) * 0.1) * 16_384)
        }
    }
    return buffer
}

private func makeConverter(
    backend: any SpeechAudioConverterBackend
) throws -> SpeechAudioConverter {
    try SpeechAudioConverter(
        sourceFormat: makeFormat(sampleRate: 48_000),
        analyzerFormat: makeAnalyzerFormat(sampleRate: 16_000),
        backendFactory: { _, _ in backend }
    )
}

private final class FakeSpeechAudioConverterBackend: SpeechAudioConverterBackend {
    struct Response {
        let outcome: SpeechAudioConversionOutcome
        let frameLength: AVAudioFrameCount
    }

    private var responses: [Response]
    private(set) var receivedInputPresence: [Bool] = []
    private(set) var resetCount = 0

    init(outcome: SpeechAudioConversionOutcome) {
        responses = [.init(outcome: outcome, frameLength: 0)]
    }

    init(responses: [Response]) {
        self.responses = responses
    }

    func convert(
        into outputBuffer: AVAudioPCMBuffer,
        inputBuffer: AVAudioPCMBuffer?,
        exhaustedStatus: AVAudioConverterInputStatus
    ) -> SpeechAudioConversionOutcome {
        receivedInputPresence.append(inputBuffer != nil)
        let response = responses.removeFirst()
        outputBuffer.frameLength = response.frameLength
        return response.outcome
    }

    func reset() {
        resetCount += 1
    }
}
