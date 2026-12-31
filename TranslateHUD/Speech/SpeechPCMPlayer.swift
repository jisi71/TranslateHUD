import AVFoundation

/// One serial producer per utterance. The server returns stereo s16le without a WAV header.
@MainActor
final class SpeechPCMPlayer: SpeechAudioPlaying {
    enum PlaybackError: Error { case invalidAudio, outputUnavailable }

    @MainActor
    protocol Output {
        func schedule(_ audio: AVAudioPCMBuffer, speed: Float, played: AsyncStream<Void>.Continuation) throws
        func stop()
    }

    private static let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
    private static let bytesPerFrame = 4
    private static let blockBytes = 1_920 * bytesPerFrame  // 40 ms
    private let output: Output
    private let played = AsyncStream<Void>.makeStream()
    private var pending = Data()
    private var speed: Float = 1
    private var outstanding = 0
    private var stopped = false

    init(output: Output? = nil) {
        self.output = output ?? EngineOutput()
    }

    func enqueue(_ pcm: Data, rate: Double) async throws {
        try checkActive()
        speed = rate.isFinite ? Float(min(max(rate, 0.35), 0.55) / 0.46) : 1
        var remaining = pcm[...]
        while !remaining.isEmpty {
            let count = min(Self.blockBytes - pending.count, remaining.count)
            pending.append(remaining.prefix(count))
            remaining = remaining.dropFirst(count)
            if pending.count == Self.blockBytes { try await schedulePending() }
        }
    }

    func finish() async throws {
        defer { stop() }
        try checkActive()
        if !pending.isEmpty { try await schedulePending() }
        guard outstanding > 0 else { throw PlaybackError.invalidAudio }
        try await drain(to: 0)
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        pending.removeAll()
        played.continuation.finish()
        output.stop()
    }

    private func checkActive() throws {
        try Task.checkCancellation()
        if stopped { throw CancellationError() }
    }

    private func drain(to limit: Int) async throws {
        var completions = played.stream.makeAsyncIterator()
        while outstanding > limit {
            let completion: Void? = await completions.next()
            try checkActive()
            guard completion != nil else { throw PlaybackError.outputUnavailable }
            outstanding -= 1
        }
    }

    private func schedulePending() async throws {
        // Bound scheduled audio to one second, even if the entire response arrived at once.
        try await drain(to: 24)
        try checkActive()
        let frames = pending.count / Self.bytesPerFrame
        guard pending.count.isMultiple(of: Self.bytesPerFrame),
              let buffer = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: AVAudioFrameCount(frames)),
              let channels = buffer.floatChannelData else { throw PlaybackError.invalidAudio }

        buffer.frameLength = buffer.frameCapacity
        pending.withUnsafeBytes { bytes in
            for frame in 0..<frames {
                for channel in 0..<2 {
                    let offset = frame * Self.bytesPerFrame + channel * 2
                    let value = bytes.loadUnaligned(fromByteOffset: offset, as: Int16.self)
                    channels[channel][frame] = Float(Int16(littleEndian: value)) / 32_768
                }
            }
        }
        pending.removeAll(keepingCapacity: true)
        try output.schedule(buffer, speed: speed, played: played.continuation)
        outstanding += 1
    }

    private final class EngineOutput: Output {
        private let engine = AVAudioEngine()
        private let player = AVAudioPlayerNode()
        private let tempo = AVAudioUnitTimePitch()
        private var configurationChange: NSObjectProtocol?

        func schedule(_ audio: AVAudioPCMBuffer, speed: Float, played: AsyncStream<Void>.Continuation) throws {
            if configurationChange == nil {
                engine.attach(player)
                engine.attach(tempo)
                engine.connect(player, to: tempo, format: audio.format)
                engine.connect(tempo, to: engine.mainMixerNode, format: audio.format)
                tempo.rate = speed
                tempo.bypass = speed == 1
                try engine.start()
                // A device switch can stop rendering without a final playback callback.
                configurationChange = NotificationCenter.default.addObserver(
                    forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
                ) { _ in played.finish() }
            }
            guard engine.isRunning else { throw PlaybackError.outputUnavailable }
            player.scheduleBuffer(audio, completionCallbackType: .dataPlayedBack) { _ in
                played.yield(())
            }
            if !player.isPlaying { player.play() }
        }

        func stop() {
            guard let configurationChange else { return }
            NotificationCenter.default.removeObserver(configurationChange)
            player.stop()
            engine.stop()
        }
    }
}
