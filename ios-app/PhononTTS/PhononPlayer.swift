import AVFoundation

// Vendored from gradium-ai/xn-ptts v0.10.2 (ios/PhononTTS/Sources/PhononTTS),
// MIT OR Apache-2.0. See THIRD_PARTY_NOTICES.md.
//
// Local changes:
//  1. `@available(iOS 18.0, macOS 15.0, *)` to match iOS 17 deployment target.
//  2. Session setup runs once per utterance (`prepareForPlayback`) rather than
//     per 80 ms chunk, uses `.playback / .default / [.mixWithOthers]` to stay
//     compatible with background keep-alive audio, and rebuilds the engine
//     graph cleanly on `AVAudioEngineConfigurationChange` or route changes.

/// Plays Phonon's audio as it arrives, so sound starts with the first chunk rather than after
/// the last.
@available(iOS 18.0, macOS 15.0, *)
public final class PhononPlayer: @unchecked Sendable {
    private var engine = AVAudioEngine()
    private var node = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: Phonon.sampleRate, channels: 1)!
    private let configureSession: Bool
    private let stateLock = NSLock()
    private var needsGraphRebuild = false
    private var observers: [NSObjectProtocol] = []

    public init(configureSession: Bool = true) throws {
        self.configureSession = configureSession
        try configureAudioSessionIfNeeded()
        attachAndConnectLocked()
        try engine.start()
        node.play()
        installObservers()
    }

    deinit {
        for obs in observers {
            NotificationCenter.default.removeObserver(obs)
        }
        node.stop()
        engine.stop()
    }

    private func installObservers() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.stateLock.lock()
            self.needsGraphRebuild = true
            self.stateLock.unlock()
        })
        #if os(iOS) || os(visionOS)
        observers.append(nc.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.stateLock.lock()
            self.needsGraphRebuild = true
            self.stateLock.unlock()
        })
        #endif
    }

    private func configureAudioSessionIfNeeded() throws {
        #if os(iOS) || os(visionOS)
        if configureSession {
            let session = AVAudioSession.sharedInstance()
            // Match AgentBackgroundCoordinator's category/mode so keep-alive and
            // TTS never fight or force an audio-engine reset.
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
        }
        #endif
    }

    private func attachAndConnectLocked() {
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        node.volume = 1.0
        engine.mainMixerNode.outputVolume = 1.0
        engine.prepare()
    }

    /// Call once before starting a new utterance (NOT per 80 ms chunk).
    /// Re-activates the audio session and rebuilds the engine if iOS tore it down.
    public func prepareForPlayback() throws {
        stateLock.lock()
        defer { stateLock.unlock() }
        try configureAudioSessionIfNeeded()
        if needsGraphRebuild {
            node.stop()
            engine.stop()
            engine = AVAudioEngine()
            node = AVAudioPlayerNode()
            attachAndConnectLocked()
            needsGraphRebuild = false
        }
        if !engine.isRunning {
            engine.prepare()
            try engine.start()
        }
        node.volume = 1.0
        engine.mainMixerNode.outputVolume = 1.0
        if !node.isPlaying {
            node.play()
        }
    }

    /// Backwards-compatible helper that ensures the engine is running without
    /// thrashing `AVAudioSession` on every audio chunk.
    public func ensureRunning() {
        try? prepareForPlayback()
    }

    /// Queue samples to play after whatever is already queued. Safe from any thread.
    public func enqueue(_ samples: [Float]) {
        guard !samples.isEmpty,
              let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))
        else { return }
        buf.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer {
            buf.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count)
        }
        stateLock.lock()
        let activeNode = node
        if !engine.isRunning {
            engine.prepare()
            try? engine.start()
        }
        if !activeNode.isPlaying {
            activeNode.play()
        }
        stateLock.unlock()
        activeNode.scheduleBuffer(buf)
    }

    /// Play a stream as it is generated. Returns when the stream ends; the last chunks may
    /// still be playing. Keep this player alive until playback finishes.
    public func play(_ stream: AsyncThrowingStream<[Float], Error>) async throws {
        try prepareForPlayback()
        for try await chunk in stream {
            enqueue(chunk)
        }
    }

    /// Drop everything queued and go quiet. Also cancel the playback task to stop generation;
    /// otherwise it can enqueue more audio. Playing again after this works as before.
    public func stop() {
        stateLock.lock()
        defer { stateLock.unlock() }
        node.stop()
        if engine.isRunning {
            node.play()
        }
    }
}
