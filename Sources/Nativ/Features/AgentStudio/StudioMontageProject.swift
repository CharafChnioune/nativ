import AVFoundation
import Foundation

/// A non-destructive edit list. The source files always stay in place.
struct StudioMontageClip: Codable, Equatable, Identifiable {
    var id = UUID()
    let file: URL
    let name: String
    let sourceDuration: Double
    var duration: Double
    var sourceJob: String?

    static func asset(_ file: URL) throws -> AVURLAsset {
        guard file.isFileURL, (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        else { throw StudioProblem("Bron ontbreekt. Vervang \(file.lastPathComponent) door een lokaal bestand.") }
        return AVURLAsset(url: file, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue,
            AVURLAssetPreferPreciseDurationAndTimingKey: true
        ])
    }

    static func read(_ file: URL, audio: Bool = false, title: String? = nil, job: String? = nil) async throws -> Self {
        let asset = try asset(file)
        guard let track = try await asset.loadTracks(withMediaType: audio ? .audio : .video).first else {
            throw StudioProblem(audio ? "Kies een bestand met geluid." : "Kies een bestand met een videospoor.")
        }
        let seconds = try await track.load(.timeRange).duration.seconds
        guard seconds.isFinite, seconds >= 0.1 else { throw StudioProblem("De bron is te kort of onleesbaar.") }
        return Self(file: file, name: title ?? file.lastPathComponent, sourceDuration: seconds,
                    duration: seconds, sourceJob: job)
    }
}

struct StudioMontageProject: Codable, Equatable {
    var clips: [StudioMontageClip] = []
    var music: StudioMontageClip?
    var imported: Set<String> = []

    var seconds: Double { clips.reduce(0) { $0 + $1.duration } }

    mutating func replace(_ id: UUID, with clip: StudioMontageClip) {
        guard let i = clips.firstIndex(where: { $0.id == id }) else { return }
        var replacement = clip
        replacement.id = id
        replacement.duration = min(clips[i].duration, replacement.sourceDuration)
        clips[i] = replacement
    }

    private static func editList(_ id: UUID) -> URL {
        NativBuildIdentity.applicationSupportDirectory()
            .appending(path: "Agent Studio/Montages", directoryHint: .isDirectory)
            .appending(path: id.uuidString + ".json")
    }

    static func load(_ id: UUID) throws -> Self {
        let url = editList(id)
        guard FileManager.default.fileExists(atPath: url.path) else { return Self() }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }

    func save(_ id: UUID) throws {
        let url = Self.editList(id)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }

    /// Build a separate instruction per scene to respect rotation and aspect ratio.
    /// A chosen soundtrack replaces clip sound. Short scores repeat to the final frame.
    @MainActor
    func preview() async throws -> AVPlayerItem {
        let composition = AVMutableComposition()
        guard !clips.isEmpty,
              let video = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let audio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw StudioProblem("Voeg eerst een scène toe.") }

        var cursor = CMTime.zero
        var instructions: [AVVideoCompositionInstruction] = []
        var frame = CGSize.zero
        var hasAudio = false
        for clip in clips {
            try Task.checkCancellation()
            let asset = try StudioMontageClip.asset(clip.file)
            guard let track = try await asset.loadTracks(withMediaType: .video).first else {
                throw StudioProblem("Videospoor ontbreekt bij \(clip.name).")
            }
            let (time, size, rotation) = try await track.load(.timeRange, .naturalSize, .preferredTransform)
            guard clip.duration.isFinite, clip.duration >= 0.1, clip.duration <= time.duration.seconds + 0.001 else {
                throw StudioProblem("Controleer de lengte van \(clip.name).")
            }
            let length = min(time.duration, CMTime(seconds: clip.duration, preferredTimescale: 60_000))
            let section = CMTimeRange(start: time.start, duration: length)
            try video.insertTimeRange(section, of: track, at: cursor)
            if music == nil, let sound = try await asset.loadTracks(withMediaType: .audio).first {
                let overlap = try await sound.load(.timeRange).intersection(section)
                if overlap.duration > .zero {
                    try audio.insertTimeRange(overlap, of: sound, at: cursor + (overlap.start - time.start))
                    hasAudio = true
                }
            }

            let bounds = CGRect(origin: .zero, size: size).applying(rotation).standardized
            guard bounds.width >= 2, bounds.height >= 2 else { throw StudioProblem("Ongeldig beeldformaat.") }
            if frame == .zero {
                let scale = min(1, 3840 / max(bounds.width, bounds.height))
                frame = CGSize(width: floor(bounds.width * scale / 2) * 2,
                               height: floor(bounds.height * scale / 2) * 2)
            }
            let fit = min(frame.width / bounds.width, frame.height / bounds.height)
            let transform = rotation
                .concatenating(CGAffineTransform(translationX: -bounds.midX, y: -bounds.midY))
                .concatenating(CGAffineTransform(scaleX: fit, y: fit))
                .concatenating(CGAffineTransform(translationX: frame.width / 2, y: frame.height / 2))
            var layer = AVVideoCompositionLayerInstruction.Configuration(assetTrack: video)
            layer.setTransform(transform, at: cursor)
            let instruction = AVVideoCompositionInstruction(configuration: .init(
                layerInstructions: [AVVideoCompositionLayerInstruction(configuration: layer)],
                timeRange: CMTimeRange(start: cursor, duration: length)))
            instructions.append(instruction)
            cursor = cursor + length
        }

        if let music {
            let score = try StudioMontageClip.asset(music.file)
            guard let sound = try await score.loadTracks(withMediaType: .audio).first else {
                throw StudioProblem("Het muziekbestand heeft geen geluidsspoor.")
            }
            let range = try await sound.load(.timeRange)
            guard range.duration.seconds.isFinite, range.duration.seconds >= 0.1,
                  cursor.seconds / range.duration.seconds < 4096
            else { throw StudioProblem("Kies een langer muziekbestand.") }
            var start = CMTime.zero
            while start < cursor {
                try Task.checkCancellation()
                let length = min(range.duration, cursor - start)
                try audio.insertTimeRange(.init(start: range.start, duration: length), of: sound, at: start)
                start = start + length
            }
            hasAudio = true
        }
        if !hasAudio { composition.removeTrack(audio) }
        let item = AVPlayerItem(asset: composition)
        item.videoComposition = AVVideoComposition(configuration: .init(
            frameDuration: CMTime(value: 1, timescale: 30), instructions: instructions, renderSize: frame))
        return item
    }

    @MainActor
    func export(to destination: URL) async throws {
        let sources = clips + [music].compactMap { $0 }
        let target = destination.resolvingSymlinksInPath().standardizedFileURL
        guard destination.isFileURL, !sources.contains(where: {
            $0.file.resolvingSymlinksInPath().standardizedFileURL == target
        }) else { throw StudioProblem("Kies een andere naam om de bronbestanden te behouden.") }
        let item = try await preview()
        let hasAudio = try await !item.asset.loadTracks(withMediaType: .audio).isEmpty
        let cursor = try await item.asset.load(.duration)
        guard let exporter = AVAssetExportSession(asset: item.asset, presetName: AVAssetExportPresetHighestQuality)
        else { throw StudioProblem("Kan de film niet voorbereiden voor export.") }
        exporter.videoComposition = item.videoComposition
        let temporary = destination.deletingLastPathComponent().appending(path: ".\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try await exporter.export(to: temporary, as: .mp4)
        let result = try StudioMontageClip.asset(temporary)
        let (playable, length) = try await result.load(.isPlayable, .duration)
        guard playable, abs(length.seconds - cursor.seconds) <= 1.0 / 30 + 0.001,
              try await !result.loadTracks(withMediaType: .video).isEmpty
        else { throw StudioProblem("De film is onvolledig of niet afspeelbaar.") }
        if hasAudio, try await result.loadTracks(withMediaType: .audio).isEmpty {
            throw StudioProblem("De geëxporteerde film mist geluid.")
        }
        try Task.checkCancellation()
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: destination)
        }
    }
}
