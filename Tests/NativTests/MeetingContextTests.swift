@preconcurrency import AVFoundation
import ScreenCaptureKit
import XCTest

@MainActor
final class MeetingContextTests: XCTestCase {
    // MARK: Track loudness

    func testMeterBinsEachTrackFromTheFirstBufferEvenAtALargeHostTime() throws {
        let meter = MeetingTrackActivityMeter()
        XCTAssertNil(meter.snapshot())

        // Capture timestamps are host times, far from zero. Stereo system audio arrives as two channel buffers.
        meter.note(try MeetingFixtures.audioBuffer(amplitudes: [0.1, 0.1], seconds: 90_000.0), isSystem: true)
        meter.note(try MeetingFixtures.audioBuffer(amplitudes: [0.05], seconds: 90_000.6), isSystem: false)
        meter.note(try MeetingFixtures.audioBuffer(amplitudes: [0, 0], seconds: 90_001.1), isSystem: true)

        let levels = try XCTUnwrap(meter.snapshot()).levels
        XCTAssertEqual(levels.level(levels.system, bin: 0), -20)
        XCTAssertEqual(levels.level(levels.microphone, bin: 0), MeetingTrackLevels.silence)
        XCTAssertEqual(levels.level(levels.microphone, bin: 2), -26)
        XCTAssertEqual(levels.level(levels.system, bin: 4), MeetingTrackLevels.silence)
        XCTAssertEqual(levels.system.count, 5)
    }

    func testMeterReadsInterleavedIntegerAudioAndIgnoresBuffersBeforeItsOrigin() throws {
        let meter = MeetingTrackActivityMeter()
        meter.note(try MeetingFixtures.audioBuffer(amplitudes: [0.5], seconds: 10, interleavedInt16: true), isSystem: false)
        meter.note(try MeetingFixtures.audioBuffer(amplitudes: [1], seconds: 9), isSystem: false)

        let levels = try XCTUnwrap(meter.snapshot()).levels
        XCTAssertEqual(levels.microphone.count, 1)
        XCTAssertEqual(levels.level(levels.microphone, bin: 0), -6)
    }

    func testMeterKeepsTheLoudestBufferOfABinAndStartsOverAfterReset() throws {
        let meter = MeetingTrackActivityMeter()
        meter.note(try MeetingFixtures.audioBuffer(amplitudes: [0.1], seconds: 5), isSystem: false)
        meter.note(try MeetingFixtures.audioBuffer(amplitudes: [0.01], seconds: 5.1), isSystem: false)
        let first = try XCTUnwrap(meter.snapshot()).levels
        XCTAssertEqual(first.level(first.microphone, bin: 0), -20)

        meter.reset()
        XCTAssertNil(meter.snapshot())
        meter.note(try MeetingFixtures.audioBuffer(amplitudes: [0.01], seconds: 700), isSystem: true)
        let levels = try XCTUnwrap(meter.snapshot()).levels
        XCTAssertEqual(levels.level(levels.system, bin: 0), -40)
        XCTAssertTrue(levels.microphone.isEmpty)
    }

    func testRecorderMetersWhatItRecordsAndClearsItForTheNextRecording() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let recorder = SystemAudioMeetingRecorder(audioSessions: .init())
        recorder.trackActivity.note(try MeetingFixtures.audioBuffer(amplitudes: [0.5], seconds: 1), isSystem: true)

        let stream = MeetingMeterTestStream(filter: SCContentFilter(), configuration: SCStreamConfiguration(), delegate: recorder)
        try await recorder.start(stream: stream, outputURL: directory.appendingPathComponent("recording.wav"))
        XCTAssertNil(recorder.trackActivity.snapshot(), "Levels of an earlier recording must not leak into this one")
        try stream.deliver(try MeetingFixtures.audioBuffer(amplitudes: [0.2], seconds: 50), as: .microphone)
        try stream.deliver(try MeetingFixtures.audioBuffer(amplitudes: [0.1, 0.1], seconds: 50.5), as: .audio)

        let levels = try XCTUnwrap(recorder.trackActivity.snapshot()).levels
        XCTAssertEqual(levels.level(levels.microphone, bin: 0), -14)
        XCTAssertEqual(levels.level(levels.system, bin: 2), -20)
        await recorder.cancel()
    }

    func testLocalityFollowsTheSystemTrackSoLoudspeakerEchoDoesNotMakeAVoiceLocal() {
        let diarization = MeetingFixtures.twoVoices
        // Voice 0 speaks into the microphone. Voice 1 comes over the call and its
        // sound also reaches the microphone through the loudspeakers.
        let levels = MeetingFixtures.levels(duration: 80, microphone: [0...80], system: [20...40, 60...80])
        XCTAssertEqual(levels.locality(of: diarization), [0: .local, 1: .remote])

        let muted = MeetingFixtures.levels(duration: 80, microphone: [], system: [20...40, 60...80])
        XCTAssertEqual(muted.locality(of: diarization), [0: .unknown, 1: .remote])
    }

    func testVoicesWithTooLittleSoloSpeechHaveNoLocality() {
        let diarization = MeetingFixtures.diarization([(0, 0, 2, "Hi."), (1, 2, 30, "A long answer follows here.")])
        let levels = MeetingFixtures.levels(duration: 30, microphone: [0...2], system: [2...30])
        XCTAssertEqual(levels.locality(of: diarization), [0: .unknown, 1: .remote])
    }

    // MARK: Stored context

    func testContextRoundTripsAndIsDeletedWithoutTouchingOtherFiles() throws {
        try withDirectory { directory in
            let store = MeetingContextStore(directory: directory)
            let audio = directory.appendingPathComponent("Recording A.wav")
            try Data("audio".utf8).write(to: audio)
            var context = MeetingContext(recordID: "Recording A")
            context.appName = "Microsoft Teams"
            context.windowTitle = "Weekly sync | Microsoft Teams"
            context.evidence = MeetingFixtures.evidence(roster: ["Sarah Jansen"], speaking: [("Sarah Jansen", 1, 9)])
            context.levels = MeetingFixtures.levels(duration: 10, microphone: [0...4])
            try store.save(context)

            let reloaded = MeetingContextStore(directory: directory)
            XCTAssertEqual(reloaded.context(for: "Recording A"), context)
            XCTAssertEqual(reloaded.context(for: "Recording A")?.suggestedTitle, "Weekly sync")
            XCTAssertNil(reloaded.context(for: "Other"))

            reloaded.remove(recordID: "Recording A")
            XCTAssertNil(reloaded.context(for: "Recording A"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(store.url(for: "Recording A")).path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path))
        }
    }

    func testContextFromANewerBuildIsNeitherUsedNorOverwritten() throws {
        try withDirectory { directory in
            let store = MeetingContextStore(directory: directory)
            let url = try XCTUnwrap(store.url(for: "future"))
            let newer = Data(#"{"version":99,"recordID":"future","createdAt":786535200}"#.utf8)
            try newer.write(to: url)

            XCTAssertNil(store.context(for: "future"))
            XCTAssertThrowsError(try store.save(MeetingContext(recordID: "future")))
            XCTAssertThrowsError(try store.updateOrCreate("future") { $0.appName = "Zoom" })
            XCTAssertEqual(try Data(contentsOf: url), newer)
        }
    }

    func testUpdateWithoutAChangeDoesNotRewriteTheFile() throws {
        try withDirectory { directory in
            let store = MeetingContextStore(directory: directory)
            var context = MeetingContext(recordID: "meeting")
            context.appName = "Zoom"
            try store.save(context)
            let url = try XCTUnwrap(store.url(for: "meeting"))
            let before = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
            let revision = store.revision

            try store.update("meeting") { $0.appName = "Zoom" }
            XCTAssertEqual(store.revision, revision)
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date, before)
            XCTAssertNil(try store.update("missing") { $0.appName = "Zoom" })
            XCTAssertNil(store.url(for: "../escape"))
        }
    }

    func testMeetingTitleDropsProductNamesAndJoinCodes() {
        let title = MeetingContext.meetingTitle(fromWindowTitle:)
        XCTAssertEqual(title("Weekly sync | Microsoft Teams"), "Weekly sync")
        XCTAssertEqual(title("Meet – Kwartaalplanning - Google Chrome"), "Kwartaalplanning")
        XCTAssertNil(title("Meet – abc-defg-hij"))
        XCTAssertNil(title("Zoom Meeting"))
        XCTAssertNil(title("Microsoft Teams"))
        XCTAssertNil(title(nil))
    }

    // MARK: Calendar

    func testTheRunningEventIsPickedAndOnlyPeopleAreKept() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func event(_ title: String, from: Double, to: Double, attendees: [String] = [], allDay: Bool = false,
                   cancelled: Bool = false) -> MeetingCalendar.Candidate {
            .init(title: title, start: now.addingTimeInterval(from * 60), end: now.addingTimeInterval(to * 60),
                  isAllDay: allDay, isCancelled: cancelled, attendees: attendees)
        }
        let picked = try XCTUnwrap(MeetingCalendar.pick([
            event("Holiday", from: -600, to: 600, allDay: true),
            event("Cancelled sync", from: -5, to: 25, cancelled: true),
            event("Next call", from: 5, to: 35),
            event("Planning", from: -10, to: 20, attendees: ["Jansen, Sarah", "sarah jansen", "Robin Bakker", "Boardroom 3", "tom@example.com"]),
            event("Focus block", from: -120, to: 60),
        ], now: now))
        XCTAssertEqual(picked.title, "Planning", "Of two running events the one that began last")
        XCTAssertEqual(picked.attendees, ["Sarah Jansen", "Robin Bakker"])

        XCTAssertEqual(MeetingCalendar.pick([event("Next call", from: 5, to: 35), event("Later", from: 9, to: 40)], now: now)?.title, "Next call")
        XCTAssertNil(MeetingCalendar.pick([event("A", from: -10, to: 20), event("B", from: -10, to: 20)], now: now),
                     "Two equally likely events: do not guess")
        XCTAssertNil(MeetingCalendar.pick([event("Tomorrow", from: 600, to: 660), event("Earlier", from: -120, to: -30)], now: now))
        XCTAssertNil(MeetingCalendar.pick([event("  ", from: -10, to: 20)], now: now))
    }

    // MARK: End of a meeting

    func testAMeetingEndsWhenTheAppReleasedTheMicrophoneAndNothingPlays() {
        var detector = MeetingEndDetector()
        var now = 0.0
        func step(_ seconds: Double, microphone: Bool, silent: Double) -> Bool {
            var fired = false
            for _ in 0..<Int(seconds / 5) {
                now += 5
                if detector.update(now: now, meetingAppUsesMicrophone: microphone, systemSilentSeconds: silent) { fired = true }
            }
            return fired
        }
        XCTAssertFalse(step(120, microphone: false, silent: 120), "No meeting app ever used the microphone")
        XCTAssertFalse(step(60, microphone: true, silent: 0))
        // Muted for a moment while others keep talking: the app released the microphone, the call goes on.
        XCTAssertFalse(step(90, microphone: false, silent: 0))
        XCTAssertFalse(step(30, microphone: true, silent: 0))
        XCTAssertFalse(step(55, microphone: false, silent: 55))
        XCTAssertTrue(step(10, microphone: false, silent: 65))
        XCTAssertFalse(step(120, microphone: false, silent: 300), "Fires once")
    }

    func testAShortMicrophoneUseIsNotAMeeting() {
        var detector = MeetingEndDetector()
        for time in stride(from: 5.0, through: 20, by: 5) {
            XCTAssertFalse(detector.update(now: time, meetingAppUsesMicrophone: true, systemSilentSeconds: 0))
        }
        for time in stride(from: 25.0, through: 300, by: 5) {
            XCTAssertFalse(detector.update(now: time, meetingAppUsesMicrophone: false, systemSilentSeconds: time))
        }
    }

    func testTrailingSystemSilenceIsMeasuredFromTheEnd() throws {
        let meter = MeetingTrackActivityMeter()
        XCTAssertEqual(meter.systemSilentSeconds(), 0)
        meter.note(try MeetingFixtures.audioBuffer(amplitudes: [0.1, 0.1], seconds: 100), isSystem: true)
        XCTAssertEqual(meter.systemSilentSeconds(), 0)
        meter.note(try MeetingFixtures.audioBuffer(amplitudes: [0, 0], seconds: 102), isSystem: true)
        XCTAssertEqual(meter.systemSilentSeconds(), 2, accuracy: 0.26)
        meter.note(try MeetingFixtures.audioBuffer(amplitudes: [0.1, 0.1], seconds: 103), isSystem: true)
        XCTAssertEqual(meter.systemSilentSeconds(), 0)
    }

    private func withDirectory(_ body: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-context-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(directory)
    }
}

/// Delivers buffers to the recorder the way ScreenCaptureKit would, without opening a display or microphone.
private final class MeetingMeterTestStream: SCStream, @unchecked Sendable {
    private var output: (any SCStreamOutput)?
    private var queue: DispatchQueue?

    override func addStreamOutput(_ output: any SCStreamOutput, type: SCStreamOutputType,
                                  sampleHandlerQueue: DispatchQueue?) throws {
        self.output = output
        queue = sampleHandlerQueue
    }

    override func removeStreamOutput(_ output: any SCStreamOutput, type: SCStreamOutputType) throws {}

    override func startCapture(completionHandler: (@Sendable ((any Error)?) -> Void)? = nil) {
        completionHandler?(nil)
    }

    override func stopCapture(completionHandler: (@Sendable ((any Error)?) -> Void)? = nil) {
        completionHandler?(nil)
    }

    func deliver(_ sampleBuffer: CMSampleBuffer, as type: SCStreamOutputType) throws {
        try XCTUnwrap(queue).sync {
            output?.stream?(self, didOutputSampleBuffer: sampleBuffer, of: type)
        }
    }
}
