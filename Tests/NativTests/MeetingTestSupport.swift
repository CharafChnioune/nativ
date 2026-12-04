@preconcurrency import AVFoundation
import Synchronization
import XCTest

/// Shared fixtures for the fork's meeting-naming tests.
enum MeetingFixtures {
    /// Each tuple is one turn of one voice: (speaker, start, end, text).
    static func diarization(_ turns: [(Int, Double, Double, String)]) -> AudioDiarization {
        AudioDiarization(modelID: "diarization-model", revision: "revision",
            segments: turns.map { .init(start: $0.1, end: $0.2, speaker: $0.0) },
            transcriptSegments: turns.map { .init(start: $0.1, end: $0.2, speakers: [$0.0], text: $0.3) })
    }

    /// Three people taking turns for ninety seconds.
    static var threeVoices: AudioDiarization {
        diarization([
            (0, 0, 20, "Welcome everyone, let us start with the planning for next quarter and the open actions."),
            (1, 20, 40, "Thanks. The budget proposal is ready and I will share it after this call."),
            (2, 40, 60, "From our side the room is fine with that, we only need the final dates."),
            (0, 60, 75, "Good, then we move the review to the first of December."),
            (1, 75, 90, "Agreed, I will send the invitation today."),
        ])
    }

    /// Two people, twenty seconds each, twice.
    static var twoVoices: AudioDiarization {
        diarization([
            (0, 0, 20, "Shall we go through the open points one by one today."),
            (1, 20, 40, "Yes, the first one is the delivery date of the new release."),
            (0, 40, 60, "That one moved to next week because testing took longer."),
            (1, 60, 80, "Fine, then I will inform the customer this afternoon."),
        ])
    }

    static func source(_ app: String = "Microsoft Teams", provider: String = "teams.web",
                       method: MeetingEvidence.Method = .accessibility, lag: Double = 0.8) -> MeetingEvidence.Source {
        .init(appName: app, bundleID: "com.google.Chrome", provider: provider, host: "teams.microsoft.com",
              title: "Planning | Microsoft Teams", method: method, markerLag: lag)
    }

    /// Speaking intervals as (name, start, end), all from the first source.
    static func evidence(roster: [String] = [], speaking: [(String, Double, Double)] = [],
                         captions: [(String, String, Double, Double)] = [], selfName: String? = nil,
                         sources: [MeetingEvidence.Source]? = nil) -> MeetingEvidence {
        MeetingEvidence(sources: sources ?? [source()], roster: roster, selfName: selfName,
            speaking: speaking.map { .init(name: $0.0, start: $0.1, end: $0.2, source: 0) },
            captions: captions.map { .init(name: $0.0, text: $0.1, start: $0.2, end: $0.3, source: 0) })
    }

    /// Loudness with the given stretches active on each track, silent elsewhere.
    static func levels(duration: Double, microphone: [ClosedRange<Double>] = [],
                       system: [ClosedRange<Double>] = []) -> MeetingTrackLevels {
        let bins = Int((duration / MeetingTrackLevels.defaultBinSeconds).rounded(.up))
        func track(_ ranges: [ClosedRange<Double>]) -> Data {
            Data((0..<bins).map { bin -> UInt8 in
                let time = (Double(bin) + 0.5) * MeetingTrackLevels.defaultBinSeconds
                return UInt8(bitPattern: ranges.contains { $0.contains(time) } ? -20 : MeetingTrackLevels.silence)
            })
        }
        return MeetingTrackLevels(microphone: track(microphone), system: track(system))
    }

    /// A unit voice vector. Two voices on different axes are unrelated; `similarity`
    /// is the cosine with the pure voice on the same axis.
    static func voice(_ axis: Int, similarity: Double = 1) -> SpeakerVoiceEmbedding {
        var vector = [Float](repeating: 0, count: SpeakerVoiceEmbeddingExtractor.dimensions)
        vector[axis] = Float(similarity)
        vector[axis + 96] = Float(max(0, 1 - similarity * similarity).squareRoot())
        return SpeakerVoiceEmbedding(modelID: SpeakerVoiceEmbeddingExtractor.modelID, revision: nil,
                                     vector: vector, durationSeconds: 5)
    }

    /// A float capture buffer with one constant amplitude per channel.
    static func audioBuffer(amplitudes: [Float], seconds: Double, frames: AVAudioFrameCount = 4_800,
                            interleavedInt16: Bool = false) throws -> CMSampleBuffer {
        let channels = AVAudioChannelCount(amplitudes.count)
        let format = try XCTUnwrap(interleavedInt16
            ? AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: channels, interleaved: true)
            : AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: channels))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        if interleavedInt16 {
            let samples = try XCTUnwrap(buffer.int16ChannelData?[0])
            for frame in 0..<Int(frames) {
                for channel in amplitudes.indices {
                    samples[frame * amplitudes.count + channel] = Int16(amplitudes[channel] * Float(Int16.max))
                }
            }
        } else {
            for channel in amplitudes.indices {
                let samples = try XCTUnwrap(buffer.floatChannelData?[channel])
                for frame in 0..<Int(frames) { samples[frame] = amplitudes[channel] }
            }
        }
        var description: CMAudioFormatDescription?
        XCTAssertEqual(CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: format.streamDescription, layoutSize: 0, layout: nil,
            magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &description), noErr)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000),
                                        presentationTimeStamp: CMTime(seconds: seconds, preferredTimescale: 48_000),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        XCTAssertEqual(CMSampleBufferCreate(
            allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil,
            formatDescription: description, sampleCount: Int(frames), sampleTimingEntryCount: 1,
            sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample), noErr)
        let sampleBuffer = try XCTUnwrap(sample)
        XCTAssertEqual(CMSampleBufferSetDataBufferFromAudioBufferList(
            sampleBuffer, blockBufferAllocator: kCFAllocatorDefault, blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: 0, bufferList: buffer.audioBufferList), noErr)
        XCTAssertEqual(CMSampleBufferSetDataReady(sampleBuffer), noErr)
        return sampleBuffer
    }
}

/// The voice model stand-in: which embedding each voice of each recording yields.
final class MeetingVoiceBox: Sendable {
    private let voices = Mutex<[String: [Int: SpeakerVoiceEmbedding]]>([:])
    private let calls = Mutex(0)

    func set(_ recordID: String, _ values: [Int: SpeakerVoiceEmbedding]) {
        voices.withLock { $0[recordID] = values }
    }

    var extractionCount: Int { calls.withLock { $0 } }

    func extract(_ url: URL, _ speakerID: Int) throws -> SpeakerVoiceEmbedding {
        calls.withLock { $0 += 1 }
        let recordID = url.deletingPathExtension().lastPathComponent
        guard let voice = voices.withLock({ $0[recordID]?[speakerID] }) else {
            throw SpeakerVoiceEmbeddingError.insufficientSpeech
        }
        return voice
    }
}

/// A real library, context store, voice matcher and namer in a temporary directory.
@MainActor
final class MeetingNamingHarness {
    let directory: URL
    let storageURL: URL
    let store: AudioAnalyticsStore
    let contexts: MeetingContextStore
    let defaults: UserDefaults
    let voices = MeetingVoiceBox()
    let recognition: AudioSpeakerRecognition
    let namer: MeetingSpeakerNamer
    private let suiteName = "meeting-naming-tests-\(UUID().uuidString)"

    init(ownerName: String = "Robin Bakker") throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-naming-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        storageURL = directory.appendingPathComponent("records.json")
        store = AudioAnalyticsStore(storageURL: storageURL)
        contexts = MeetingContextStore(directory: directory)
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.set(ownerName, forKey: MeetingNamingPreferences.ownerNameKey)
        let directory = directory, voices = voices
        let audioURL: (AudioTranscriptionRecord) -> URL? = { directory.appendingPathComponent("\($0.id).wav") }
        recognition = AudioSpeakerRecognition(store: store, audioURL: audioURL,
                                              extract: { url, _, speakerID in try voices.extract(url, speakerID) })
        namer = MeetingSpeakerNamer(store: store, contexts: contexts, audioURL: audioURL,
                                    extract: { url, _, speakerID in try voices.extract(url, speakerID) },
                                    preferences: defaults)
    }

    func cleanUp() {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: directory)
    }

    /// Adds a transcribed meeting. `voices` maps each voice to what the voice model would return for it.
    func addMeeting(_ id: String, diarization: AudioDiarization = MeetingFixtures.threeVoices,
                    evidence: MeetingEvidence? = nil, levels: MeetingTrackLevels? = nil,
                    attendees: [String] = [], voices: [Int: SpeakerVoiceEmbedding],
                    recordedAt: Date = Date(timeIntervalSince1970: 1_700_000_000)) throws {
        store.upsertTranscription(recordingURL: directory.appendingPathComponent("\(id).wav"),
            transcript: "Transcript.", durationSeconds: 90, modelID: "speech-model", applicationName: nil,
            kind: .meeting, title: "Meeting", persistAudioReference: true, diarization: diarization,
            recordedAt: recordedAt)
        self.voices.set(id, voices)
        if evidence != nil || levels != nil || !attendees.isEmpty {
            var context = MeetingContext(recordID: id)
            context.evidence = evidence
            context.levels = levels
            if !attendees.isEmpty {
                context.calendar = .init(title: "Planning", start: recordedAt, end: recordedAt.addingTimeInterval(3600),
                                         attendees: attendees)
            }
            try contexts.save(context)
        }
    }

    /// The same order as a real recording: names from the meeting, then voices, then reconciliation.
    func process(_ id: String) async throws {
        namer.prepare(recordID: id)
        try await recognition.updateMeeting(recordID: id)
        await namer.reconcile(recordID: id)
    }

    func name(_ speakerID: Int, in recordID: String) -> String? {
        store.record(withID: recordID)?.diarization?.speakerNames?[String(speakerID)]
    }

    func profile(_ speakerID: Int, in recordID: String) -> AudioSpeakerProfile? {
        store.record(withID: recordID)?.diarization?.speakerProfileIDs?[String(speakerID)].flatMap(store.profile(withID:))
    }

    func profiles(named name: String) -> [AudioSpeakerProfile] {
        store.speakerProfiles.filter { $0.name == name }
    }
}
