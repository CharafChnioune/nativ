import AVFoundation
import Observation
import UIKit

/// Records what the user says as plain WAV (16 kHz, one channel, 16 bits): the form the Mac's speech model reads.
@MainActor
@Observable
final class Recorder {
    private(set) var recording = false
    @ObservationIgnored private var recorder: AVAudioRecorder?
    @ObservationIgnored private let file = FileManager.default.temporaryDirectory.appendingPathComponent("say-\(UUID().uuidString).wav")
    @ObservationIgnored private var monitor: Task<Void, Never>?
    private(set) static weak var current: Recorder?

    /// False when the user has not allowed the microphone or it could not start.
    func start(onEnd: (@MainActor () async -> Void)? = nil) async -> Bool {
        guard await AVAudioApplication.requestRecordPermission(), !Task.isCancelled,
              !Tape.shared.recording, Self.current == nil else { return false }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP])
        try? session.setActive(true)
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
                                       AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
        recorder = try? AVAudioRecorder(url: file, settings: settings)
        // One minute at most, as on the Mac's page for the phone.
        recording = recorder?.record(forDuration: 60) ?? false
        guard recording else { return false }
        Self.current = self
        // Only dictation stops on silence. A spoken computer task always requires an explicit tap.
        if let onEnd {
            let folder = Bundle.main.url(forResource: "nativ_speech_vad", withExtension: nil)
            let detector = Local.possible ? folder.map { DictationEnd(file: file, folder: $0) } : nil
            monitor = Task { [weak self] in
                while !Task.isCancelled, self?.recording == true {
                    do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                    guard UIApplication.shared.applicationState == .active else { continue }
                    let ended = (try? await detector?.finished()) == true
                    guard !Task.isCancelled, self?.recording == true else { return }
                    if ended || self?.recorder?.isRecording == false {
                        self?.monitor = nil
                        await onEnd()
                        return
                    }
                }
            }
        }
        return true
    }

    /// What was recorded, or nil when there was nothing.
    func stop() -> Data? {
        guard recording else { return nil }
        monitor?.cancel()
        monitor = nil
        recorder?.stop()
        recorder = nil
        recording = false
        Self.current = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        defer { try? FileManager.default.removeItem(at: file) }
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
        guard !Tape.shared.recording, Recorder.current == nil else { return }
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
        guard !Task.isCancelled, !Tape.shared.recording, Recorder.current == nil, let player = try? AVAudioPlayer(data: data) else { return }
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

/// Records a meeting or a note as AAC (.m4a), for as long as it takes and with the screen off. The file stays on the
/// phone, in a folder named after its kind, until the Mac has it.
@MainActor
@Observable
final class Tape {
    static let shared = Tape()
    private(set) var recording = false
    @ObservationIgnored private var recorder: AVAudioRecorder?
    @ObservationIgnored private var watcher: NSObjectProtocol?

    /// How long the recording is by now.
    var seconds: TimeInterval { recorder?.currentTime ?? 0 }

    /// Where recordings wait for the Mac: not in the backup, they can be large.
    private static func folder(_ kind: String) -> URL {
        var folder = URL.applicationSupportDirectory.appendingPathComponent("Recordings/\(kind)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
        return folder
    }

    /// The recordings the Mac does not have yet, oldest first.
    static func waiting() -> [URL] {
        ["meeting", "voiceNote"].flatMap { (try? FileManager.default.contentsOfDirectory(at: folder($0), includingPropertiesForKeys: nil)) ?? [] }
            .filter { $0.pathExtension == "m4a" && $0 != shared.recorder?.url }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// False when the user has not allowed the microphone or it could not start.
    func start(meeting: Bool) async -> Bool {
        guard await AVAudioApplication.requestRecordPermission(), !recording, Recorder.current == nil else { return false }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP])
        try? session.setActive(true)
        // The name is the title on the Mac: the kind and the moment, without the signs a file name cannot hold.
        let name = (meeting ? String(localized: "Meeting") : String(localized: "Note")) + " " + Date().formatted(.dateTime.year().month().day().hour().minute().second())
        let folder = Self.folder(meeting ? "meeting" : "voiceNote")
        let title = name.replacing("/", with: "-").replacing(":", with: ".")
        var file = folder.appendingPathComponent(title + ".m4a")
        if FileManager.default.fileExists(atPath: file.path) {
            file = folder.appendingPathComponent("\(title) \(UUID().uuidString).m4a")
        }
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64_000]
        recorder = try? AVAudioRecorder(url: file, settings: settings)
        recording = recorder?.record() ?? false
        guard recording else {
            recorder = nil
            try? FileManager.default.removeItem(at: file)
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            return false
        }
        // A phone call takes the microphone. The recording goes on when the call is over.
        watcher = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            guard note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.ended.rawValue else { return }
            Task { @MainActor in
                try? AVAudioSession.sharedInstance().setActive(true)
                self?.recorder?.record()
            }
        }
        return recording
    }

    /// The file that was recorded, or nil when there was nothing.
    func stop() -> URL? {
        guard recording, let recorder else { return nil }
        recorder.stop()
        watcher.map(NotificationCenter.default.removeObserver)
        (self.recorder, watcher, recording) = (nil, nil, false)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        return recorder.url
    }
}
