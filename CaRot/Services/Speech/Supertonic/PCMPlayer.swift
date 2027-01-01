import AVFAudio
import Foundation

@MainActor
protocol PCMPlaying: Sendable {
    func play(_ pcm: SpeechPCM) async throws -> AsyncThrowingStream<SpeechEvent, Error>
    func stop() async
}

@MainActor
final class PCMPlayer: PCMPlaying {
    private let engine: AVAudioEngine
    private let node = AVAudioPlayerNode()
    private var active: (id: UUID, continuation: AsyncThrowingStream<SpeechEvent, Error>.Continuation)?
    private var startMonitor: Task<Void, Never>?
    private var engineObserver: AudioEngineConfigurationObserver?
    init(engine: AVAudioEngine = AVAudioEngine()) {
        self.engine = engine
        engine.attach(node)
    }

    /// Synchronous, so the played-back callback cannot run before `active` is set.
    func play(_ pcm: SpeechPCM) throws -> AsyncThrowingStream<SpeechEvent, Error> {
        try Task.checkCancellation()
        guard active == nil else { throw ConversationServiceError.speechSynthesisFailed }
        try pcm.validate()
        guard let format = AVAudioFormat(standardFormatWithSampleRate: pcm.sampleRate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(pcm.samples.count)),
              let channel = buffer.floatChannelData?[0] else { throw SupertonicError.invalidPCM }
        buffer.frameLength = buffer.frameCapacity
        pcm.samples.withUnsafeBufferPointer { source in channel.update(from: source.baseAddress!, count: source.count) }
        let id = UUID()
        engineObserver = AudioEngineConfigurationObserver(engine: engine) { [weak self] in
            Task { @MainActor in
                guard let self, self.active?.id == id, !self.engine.isRunning else { return }
                self.finish(id: id, event: .finished)
            }
        }
        do {
            try engine.connectNode(node, to: engine.mainMixerNode, format: format)
            engine.prepare()
            try engine.start()
            node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                Task { @MainActor in self?.finish(id: id, event: .finished) }
            }
            try node.playAudio()
        } catch {
            engineObserver = nil
            node.stop(); engine.stop()
            throw error
        }
        let pair = AsyncThrowingStream<SpeechEvent, Error>.makeStream()
        active = (id, pair.continuation)
        pair.continuation.onTermination = { [weak self] _ in
            Task { @MainActor in self?.finish(id: id, event: .cancelled) }
        }
        startMonitor = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.active?.id == id else { return }
                // Before the first render neither time may be valid, and playerTime then raises an exception.
                if let render = self.node.lastRenderTime, render.isSampleTimeValid || render.isHostTimeValid,
                   let time = self.node.playerTime(forNodeTime: render), time.sampleTime > 0 {
                    self.active?.continuation.yield(.started)
                    return
                }
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        return pair.stream
    }
    func stop() async {
        if let id = active?.id { finish(id: id, event: .cancelled) }
    }
    private func finish(id: UUID, event: SpeechEvent) {
        guard let run = active, run.id == id else { return }
        // A stopped engine can also trigger the playback completion callback.
        let stoppedEarly = event == .finished && !engine.isRunning
        active = nil
        engineObserver = nil
        startMonitor?.cancel(); startMonitor = nil
        node.stop(); engine.stop()
        if stoppedEarly {
            run.continuation.finish(throwing: ConversationServiceError.speechSynthesisFailed)
            return
        }
        run.continuation.yield(event); run.continuation.finish()
    }
}
