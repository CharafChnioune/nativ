import AVFoundation
import Foundation

/// One audio graph for the duration of a visible call. Playing the reply through
/// the same voice-processing unit gives the echo canceller its reference signal.
@MainActor
final class LiveConversationAudio {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let owner = AudioSessionOwner(name: String(localized: "Live conversation"))
    private var lease: AudioSessionLease?
    private var bridge: TranslationPCMBridge?
    private var reader: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    private let output = TranslationOutputRouteMonitor()
    private var detector: WebRTCTranslationVoiceActivityDetector?
    private var segment: ComputerSpeechAudio?
    private var clip = Data()
    private var muted = false
    private var rate = 24_000.0
    private var generation = UUID()

    enum Event { case onset, utterance(Data), failure(String) }
    isolated deinit { stop() }

    static var supportsInput: Bool {
        let devices = AudioInputDeviceResolver.availableDevices()
        let selected = AudioInputDevicePreferences.shared.selectedDeviceID
        guard let id = try? AudioInputDeviceResolver.captureDeviceID(preferredID: selected) else { return false }
        return devices.contains { $0.id == id && $0.isSystemDefault && !$0.isVirtual }
    }

    func start(onEvent: @escaping @MainActor (Event) -> Void) async throws {
        let id = generation
        guard await NativSystemPermissionController.requestMicrophone() else {
            throw LiveAudioFailure(String(localized: "Allow microphone access in System Settings."))
        }
        try Task.checkCancellation()
        guard id == generation, Self.supportsInput else { throw VoiceAudioRecorderError.inputDeviceUnavailable }
        let acquired = try await AudioSessionCoordinator.shared.acquire(owner: owner, resources: [.microphone, .playback])
        guard id == generation, !Task.isCancelled else {
            AudioSessionCoordinator.shared.release(acquired)
            throw CancellationError()
        }
        lease = acquired
        do {
            let input = engine.inputNode
            try input.setVoiceProcessingEnabled(true)
            guard input.isVoiceProcessingEnabled, !input.isVoiceProcessingBypassed,
                  input.outputFormat(forBus: 0).sampleRate > 0, input.outputFormat(forBus: 0).channelCount > 0,
                  engine.outputNode.inputFormat(forBus: 0).channelCount > 0 else {
                throw VoiceAudioRecorderError.couldNotStart
            }
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
            detector = try WebRTCTranslationVoiceActivityDetector()
            reset()
            let bridge = try TranslationPCMBridge(format: ComputerSpeechAudio.format, context: .init())
            self.bridge = bridge
            input.installTap(onBus: 0, bufferSize: 1024, format: nil, block: Self.tap(bridge))
            engine.prepare()
            try engine.start()
            try output.start(deviceID: nil) { [weak self] error in
                if self?.generation == id { onEvent(.failure(error.localizedDescription)) }
            }
            for (name, object) in [(Notification.Name.AVAudioEngineConfigurationChange, engine as AnyObject?),
                                   (AudioInputDeviceExclusion.didChange, nil)] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                    Task { @MainActor in
                        guard self?.generation == id else { return }
                        onEvent(.failure(String(localized: "Audio device changed. Start the conversation again.")))
                    }
                })
            }
            reader = Task { [weak self] in
                do {
                    for await _ in bridge.signals {
                        guard let self, self.generation == id else { return }
                        while let frame = try bridge.take() {
                            defer { bridge.didConsume(frame) }
                            guard !self.muted else { continue }
                            guard let data = try self.segment?.append(frame.bytes), !data.isEmpty else { continue }
                            if self.clip.isEmpty { onEvent(.onset) }
                            guard self.generation == id, !self.muted else { continue }
                            self.clip.append(data)
                            if self.segment?.ended == true {
                                let completed = self.clip
                                self.reset()
                                onEvent(.utterance(completed))
                            }
                        }
                    }
                } catch {
                    if self?.generation == id { onEvent(.failure(error.localizedDescription)) }
                }
            }
        } catch {
            stop()
            throw error
        }
    }

    nonisolated private static func tap(_ bridge: TranslationPCMBridge) -> AVAudioNodeTapBlock {
        { buffer, _ in bridge.submit(buffer) }
    }

    private func reset() {
        clip = Data()
        detector?.reset()
        segment = ComputerSpeechAudio(detector: detector, live: true)
    }

    func mute(_ value: Bool) {
        guard value != muted, lease != nil else { return }
        muted = value
        engine.inputNode.isVoiceProcessingInputMuted = value
        reset()
    }

    func stop() {
        generation = UUID()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        output.stop()
        reader?.cancel()
        reader = nil
        if let bridge {
            engine.inputNode.removeTap(onBus: 0)
            bridge.finish()
            self.bridge = nil
        }
        if player.engine != nil { player.stop() }
        engine.stop()
        if let lease { AudioSessionCoordinator.shared.release(lease) }
        lease = nil
        clip = Data()
        segment = nil
        detector = nil
    }

    func playback(for wav: Data) throws -> any ChatSpeechPlayback {
        guard engine.isRunning, lease != nil else { throw VoiceAudioRecorderError.couldNotStart }
        let buffer = try Self.decode(wav)
        if rate != buffer.format.sampleRate {
            player.stop()
            engine.connect(player, to: engine.mainMixerNode, format: buffer.format)
            rate = buffer.format.sampleRate
        }
        return LiveConversationPiece(player: player, buffer: buffer)
    }

    /// The MLX speech endpoint returns mono PCM WAV. Skip optional RIFF chunks without writing speech to disk.
    nonisolated static func decode(_ wav: Data) throws -> AVAudioPCMBuffer {
        let invalid = VoiceAudioRecorderError.couldNotConvert
        guard wav.starts(with: "RIFF".utf8), wav.dropFirst(8).starts(with: "WAVE".utf8) else { throw invalid }
        return try wav.withUnsafeBytes { bytes in
            func u16(_ i: Int) -> UInt16 { UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: i, as: UInt16.self)) }
            func u32(_ i: Int) -> Int { Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: i, as: UInt32.self))) }
            var offset = 12
            var rate: Int?
            while offset + 8 <= bytes.count {
                let size = u32(offset + 4)
                let data = offset + 8
                guard data + size <= bytes.count else { throw invalid }
                if bytes[offset..<offset + 4].elementsEqual("fmt ".utf8) {
                    guard size >= 16, u16(data) == 1, u16(data + 2) == 1, u16(data + 14) == 16 else { throw invalid }
                    rate = u32(data + 4)
                } else if bytes[offset..<offset + 4].elementsEqual("data".utf8) {
                    guard let rate, (8_000...96_000).contains(rate), size > 0, size.isMultiple(of: 2), size <= rate * 240,
                          let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1),
                          let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(size / 2)),
                          let samples = buffer.floatChannelData?[0] else { throw invalid }
                    buffer.frameLength = buffer.frameCapacity
                    for i in 0..<(size / 2) { samples[i] = Float(Int16(bitPattern: u16(data + 2 * i))) / 32768 }
                    return buffer
                }
                offset = data + size + size % 2
            }
            throw invalid
        }
    }
}

private struct LiveAudioFailure: LocalizedError {
    var errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

@MainActor
private final class LiveConversationPiece: ChatSpeechPlayback {
    let player: AVAudioPlayerNode
    let buffer: AVAudioPCMBuffer
    var onFinish: ((String?) -> Void)?
    init(player: AVAudioPlayerNode, buffer: AVAudioPCMBuffer) {
        self.player = player
        self.buffer = buffer
    }
    func play() -> Bool {
        guard player.engine?.isRunning == true else { return false }
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in self?.onFinish?(nil) }
        }
        if !player.isPlaying { player.play() }
        return true
    }
    func stop() { player.stop() }
}
