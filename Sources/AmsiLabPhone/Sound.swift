import AVFoundation
import Observation

/// Records what the user says as plain WAV (16 kHz, one channel, 16 bits): the form the Mac's speech model reads.
@MainActor
@Observable
final class Recorder {
    private(set) var recording = false
    @ObservationIgnored private var recorder: AVAudioRecorder?
    @ObservationIgnored private let file = FileManager.default.temporaryDirectory.appendingPathComponent("say.wav")

    /// False when the user has not allowed the microphone or it could not start.
    func start() async -> Bool {
        guard await AVAudioApplication.requestRecordPermission() else { return false }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP])
        try? session.setActive(true)
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
                                       AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
        recorder = try? AVAudioRecorder(url: file, settings: settings)
        // One minute at most, as on the Mac's page for the phone.
        recording = recorder?.record(forDuration: 60) ?? false
        return recording
    }

    /// What was recorded, or nil when there was nothing.
    func stop() -> Data? {
        guard recording else { return nil }
        recorder?.stop()
        recorder = nil
        recording = false
        return try? Data(contentsOf: file)
    }
}

/// Plays the Mac's voice.
@MainActor
@Observable
final class Player: NSObject, AVAudioPlayerDelegate {
    /// What is being read, so a view can show its own stop button.
    private(set) var reading: String?
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var done: CheckedContinuation<Void, Never>?
    @ObservationIgnored private var task: Task<Void, Never>?

    /// Reads `pieces` one after another. Each piece is fetched when its turn comes.
    func read(_ name: String, pieces: @escaping @MainActor (Int) async throws -> Data?) {
        stop()
        reading = name
        task = Task {
            var index = 0
            while !Task.isCancelled, let data = try? await pieces(index) {
                await play(data)
                index += 1
            }
            if reading == name { reading = nil }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        player?.stop()
        player = nil
        reading = nil
        done?.resume()
        done = nil
    }

    private func play(_ data: Data) async {
        guard !Task.isCancelled, let player = try? AVAudioPlayer(data: data) else { return }
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try? AVAudioSession.sharedInstance().setActive(true)
        self.player = player
        player.delegate = self
        await withCheckedContinuation { continuation in
            done = continuation
            if !player.play() { finish() }
        }
    }

    private func finish() {
        done?.resume()
        done = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.finish() }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor in self.finish() }
    }
}
