import XCTest

/// End-to-end naming against the real library and the real (upstream) voice matcher;
/// only the voice model is replaced by fixed vectors.
@MainActor
final class MeetingSpeakerNamingTests: XCTestCase {
    private var harness: MeetingNamingHarness!

    override func setUp() async throws {
        harness = try MeetingNamingHarness()
    }

    override func tearDown() async throws {
        harness.cleanUp()
        harness = nil
    }

    private let distinctVoices = [0: MeetingFixtures.voice(0), 1: MeetingFixtures.voice(1), 2: MeetingFixtures.voice(2)]

    /// The meeting marked Sarah while voice 0 spoke and Tom while voice 1 spoke; voice 2 was never marked.
    private func sarahAndTom(_ first: String = "Sarah Jansen") -> MeetingEvidence {
        MeetingFixtures.evidence(roster: [first, "Tom de Vries"], speaking: [
            (first, 1, 21), ("Tom de Vries", 21, 41), (first, 61, 76), ("Tom de Vries", 76, 91)])
    }

    // MARK: New people

    func testNewVoicesGetTheNameTheMeetingShowedAndOneVoiceSample() async throws {
        try harness.addMeeting("m1", evidence: sarahAndTom(), voices: distinctVoices)
        try await harness.process("m1")

        XCTAssertEqual(harness.name(0, in: "m1"), "Sarah Jansen")
        XCTAssertEqual(harness.name(1, in: "m1"), "Tom de Vries")
        XCTAssertEqual(harness.name(2, in: "m1"), "Unnamed speaker 1")
        let sarah = try XCTUnwrap(harness.profile(0, in: "m1"))
        XCTAssertEqual(sarah.voiceSamples?.count, 1)
        XCTAssertTrue(sarah.voiceMatchingEnabled)
        XCTAssertEqual(harness.store.speakerProfiles.count, 3)
        XCTAssertNil(harness.namer.pending["m1"])
        XCTAssertEqual(harness.namer.applied(for: "m1").map(\.name).sorted(), ["Sarah Jansen", "Tom de Vries"])
        XCTAssertNil(harness.namer.lastError)
    }

    func testTheSamePersonIsRecognisedByVoiceInALaterMeetingWithoutAnyWindow() async throws {
        try harness.addMeeting("m1", evidence: sarahAndTom(), voices: distinctVoices)
        try await harness.process("m1")
        // An in-person recording: no evidence at all, only voices.
        try harness.addMeeting("m2", diarization: MeetingFixtures.twoVoices,
                               voices: [0: MeetingFixtures.voice(1, similarity: 0.92), 1: MeetingFixtures.voice(0, similarity: 0.9)])
        try await harness.process("m2")

        XCTAssertEqual(harness.name(0, in: "m2"), "Tom de Vries")
        XCTAssertEqual(harness.name(1, in: "m2"), "Sarah Jansen")
        XCTAssertEqual(harness.store.speakerProfiles.count, 3)
    }

    // MARK: Before voice matching

    func testPrepareKeepsManualLabelsLinksAndSuggestions() throws {
        try harness.addMeeting("m1", evidence: sarahAndTom(), voices: distinctVoices)
        harness.store.updateSpeakerName("My own label", speakerID: 0, for: "m1")
        let known = try harness.store.createSpeakerProfile(name: "Someone else")
        try harness.store.linkSpeaker(speakerID: 1, recordID: "m1", profileID: known.id)

        harness.namer.prepare(recordID: "m1")
        XCTAssertEqual(harness.name(0, in: "m1"), "My own label")
        XCTAssertEqual(harness.profile(1, in: "m1")?.id, known.id)
    }

    func testPrepareDoesNothingWhenAutomaticNamingIsOff() async throws {
        harness.defaults.set(false, forKey: MeetingNamingPreferences.applyAutomaticallyKey)
        try harness.addMeeting("m1", evidence: sarahAndTom(), voices: distinctVoices)
        try await harness.process("m1")

        XCTAssertEqual(harness.name(0, in: "m1"), "Unnamed speaker 1")
        let pending = try XCTUnwrap(harness.namer.pending["m1"])
        XCTAssertEqual(pending.map(\.candidate.name).sorted(), ["Sarah Jansen", "Tom de Vries"])
        XCTAssertTrue(pending.allSatisfy { $0.reason == .notApplied })

        // One click applies them: the placeholder profile is renamed.
        await harness.namer.confirmAll(recordID: "m1")
        XCTAssertEqual(harness.name(0, in: "m1"), "Sarah Jansen")
        XCTAssertEqual(harness.name(1, in: "m1"), "Tom de Vries")
        XCTAssertNil(harness.namer.pending["m1"])
        XCTAssertEqual(harness.store.speakerProfiles.count, 3)
    }

    // MARK: Known voices

    func testAVoiceKnownWithoutANameIsNamedInOlderRecordingsToo() async throws {
        // An earlier meeting without evidence left "Unnamed speaker" profiles behind.
        try harness.addMeeting("old", voices: distinctVoices)
        try await harness.process("old")
        XCTAssertEqual(harness.name(0, in: "old"), "Unnamed speaker 1")

        try harness.addMeeting("m1", evidence: sarahAndTom(),
                               voices: [0: MeetingFixtures.voice(0, similarity: 0.95), 1: MeetingFixtures.voice(1, similarity: 0.95),
                                        2: MeetingFixtures.voice(2, similarity: 0.95)])
        try await harness.process("m1")

        XCTAssertEqual(harness.name(0, in: "m1"), "Sarah Jansen")
        XCTAssertEqual(harness.name(0, in: "old"), "Sarah Jansen")
        XCTAssertEqual(harness.name(1, in: "old"), "Tom de Vries")
        XCTAssertEqual(harness.store.speakerProfiles.count, 3, "The known voices were renamed, not duplicated")
        XCTAssertNil(harness.namer.pending["m1"])
    }

    func testAMissedKnownPersonIsFoldedIntoTheirProfileWithoutChangingItsVoice() async throws {
        try harness.addMeeting("old", evidence: sarahAndTom(), voices: distinctVoices)
        try await harness.process("old")
        let sarah = try XCTUnwrap(harness.profile(0, in: "old"))

        // Another microphone: similar enough to be her, not enough for the voice matcher.
        try harness.addMeeting("m2", evidence: sarahAndTom(),
                               voices: [0: MeetingFixtures.voice(0, similarity: 0.6), 1: MeetingFixtures.voice(1), 2: MeetingFixtures.voice(2)])
        try await harness.process("m2")

        XCTAssertEqual(harness.profile(0, in: "m2")?.id, sarah.id)
        XCTAssertEqual(harness.profiles(named: "Sarah Jansen").count, 1)
        XCTAssertEqual(harness.store.profile(withID: sarah.id)?.voiceSamples, sarah.voiceSamples,
                       "A second sample would lower the averaged score of matches that work today")
        XCTAssertFalse(harness.store.speakerProfiles.contains { MeetingSpeakerNamer.isPlaceholder($0.name) && $0.name != "Unnamed speaker 1" })
        XCTAssertNil(harness.namer.pending["m2"])
    }

    func testANameAloneNeverAttachesADifferentVoiceToAKnownPerson() async throws {
        try harness.addMeeting("old", evidence: sarahAndTom(), voices: distinctVoices)
        try await harness.process("old")
        let sarah = try XCTUnwrap(harness.profile(0, in: "old"))

        // A guest who typed "Sarah Jansen" as display name, with an unrelated voice.
        try harness.addMeeting("m2", evidence: sarahAndTom(),
                               voices: [0: MeetingFixtures.voice(5), 1: MeetingFixtures.voice(1), 2: MeetingFixtures.voice(2)])
        try await harness.process("m2")

        XCTAssertNotEqual(harness.profile(0, in: "m2")?.id, sarah.id)
        XCTAssertEqual(harness.namer.pending["m2"]?.map(\.reason), [.voiceDoesNotMatch(profileName: "Sarah Jansen")])
        XCTAssertEqual(harness.store.profile(withID: sarah.id)?.voiceSamples, sarah.voiceSamples)

        // The user can still decide it is her.
        let item = try XCTUnwrap(harness.namer.pending["m2"]?.first)
        await harness.namer.confirm(item, recordID: "m2")
        XCTAssertEqual(harness.profile(0, in: "m2")?.id, sarah.id)
        XCTAssertNil(harness.namer.pending["m2"])
    }

    func testAProfileWithoutAVoiceGetsItsFirstSampleFromTheMeeting() async throws {
        let sarah = try harness.store.createSpeakerProfile(name: "Sarah Jansen")
        try harness.addMeeting("m1", evidence: sarahAndTom(), voices: distinctVoices)
        try await harness.process("m1")

        XCTAssertEqual(harness.profile(0, in: "m1")?.id, sarah.id)
        XCTAssertEqual(harness.store.profile(withID: sarah.id)?.voiceSamples?.count, 1)
        XCTAssertEqual(harness.profiles(named: "Sarah Jansen").count, 1)
    }

    func testVoicesAreNotRememberedWhenThatIsSwitchedOff() async throws {
        harness.defaults.set(false, forKey: MeetingNamingPreferences.rememberVoicesKey)
        let sarah = try harness.store.createSpeakerProfile(name: "Sarah Jansen")
        try harness.addMeeting("m1", evidence: sarahAndTom(), voices: distinctVoices)
        try await harness.process("m1")

        XCTAssertEqual(harness.profile(0, in: "m1")?.id, sarah.id)
        XCTAssertNil(harness.store.profile(withID: sarah.id)?.voiceSamples)
    }

    func testWhenVoiceAndMeetingDisagreeTheVoiceLinkStaysUntilTheUserDecides() async throws {
        try harness.addMeeting("old", evidence: sarahAndTom("Peter Smit"), voices: distinctVoices)
        try await harness.process("old")
        let peter = try XCTUnwrap(harness.profile(0, in: "old"))

        // Same voice, but this meeting showed another name for it.
        try harness.addMeeting("m2", evidence: sarahAndTom(),
                               voices: [0: MeetingFixtures.voice(0, similarity: 0.95), 1: MeetingFixtures.voice(1), 2: MeetingFixtures.voice(2)])
        try await harness.process("m2")

        XCTAssertEqual(harness.profile(0, in: "m2")?.id, peter.id)
        XCTAssertEqual(harness.namer.pending["m2"]?.map(\.reason), [.voiceDisagrees(profileName: "Peter Smit")])
        XCTAssertTrue(harness.profiles(named: "Sarah Jansen").isEmpty)

        let item = try XCTUnwrap(harness.namer.pending["m2"]?.first)
        await harness.namer.confirm(item, recordID: "m2")
        XCTAssertEqual(harness.name(0, in: "m2"), "Sarah Jansen")
        XCTAssertEqual(harness.name(0, in: "old"), "Peter Smit")
        XCTAssertEqual(harness.store.profile(withID: peter.id)?.voiceSamples?.count, 1,
                       "The corrected voice must not keep training Peter's profile")
    }

    // MARK: Suggestions

    func testWeakEvidenceChangesNothingUntilConfirmedAndDismissalSticks() async throws {
        let weak = MeetingFixtures.evidence(speaking: [("Sarah Jansen", 1, 5)])
        try harness.addMeeting("m1", evidence: weak, voices: distinctVoices)
        try await harness.process("m1")

        XCTAssertEqual(harness.name(0, in: "m1"), "Unnamed speaker 1")
        var item = try XCTUnwrap(harness.namer.pending["m1"]?.first)
        XCTAssertEqual(item.reason, .weakEvidence)

        harness.namer.dismiss(item, recordID: "m1")
        XCTAssertNil(harness.namer.pending["m1"])
        await harness.namer.reconcile(recordID: "m1")
        XCTAssertNil(harness.namer.pending["m1"], "A dismissed name is not proposed for that voice again")

        // Another recording, this time confirmed.
        try harness.addMeeting("m2", evidence: weak, voices: [0: MeetingFixtures.voice(7), 1: MeetingFixtures.voice(8), 2: MeetingFixtures.voice(9)])
        try await harness.process("m2")
        item = try XCTUnwrap(harness.namer.pending["m2"]?.first)
        await harness.namer.confirm(item, recordID: "m2")
        XCTAssertEqual(harness.name(0, in: "m2"), "Sarah Jansen")
        XCTAssertEqual(harness.namer.applied(for: "m2").first?.confirmedByUser, true)
    }

    // MARK: Robustness

    func testReconcilingAgainWritesNothing() async throws {
        try harness.addMeeting("m1", evidence: sarahAndTom(), voices: distinctVoices)
        try await harness.process("m1")
        let library = try Data(contentsOf: harness.storageURL)
        let context = try Data(contentsOf: try XCTUnwrap(harness.contexts.url(for: "m1")))
        let extractions = harness.voices.extractionCount

        await harness.namer.reconcile(recordID: "m1")
        harness.namer.prepare(recordID: "m1")
        await harness.namer.reconcile(recordID: "m1")

        XCTAssertEqual(try Data(contentsOf: harness.storageURL), library)
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(harness.contexts.url(for: "m1"))), context)
        XCTAssertEqual(harness.voices.extractionCount, extractions)
    }

    func testTranscribingAgainReappliesNamesWithoutDuplicateProfiles() async throws {
        try harness.addMeeting("m1", evidence: sarahAndTom(), voices: distinctVoices)
        try await harness.process("m1")
        let sarah = try XCTUnwrap(harness.profile(0, in: "m1")).id, tom = try XCTUnwrap(harness.profile(1, in: "m1")).id

        // The new run numbers the voices differently; the evidence still points at the same moments.
        let renumbered = MeetingFixtures.diarization([
            (2, 0, 20, "Welcome everyone."), (0, 20, 40, "Thanks."), (1, 40, 60, "Fine."),
            (2, 60, 75, "Good."), (0, 75, 90, "Agreed.")])
        try harness.store.saveTranscription(
            recordingURL: harness.directory.appendingPathComponent("m1.wav"), transcript: "Transcript.",
            durationSeconds: 90, modelID: "speech-model", applicationName: nil, kind: .meeting, diarization: renumbered)
        harness.voices.set("m1", [2: MeetingFixtures.voice(0, similarity: 0.6), 0: MeetingFixtures.voice(1, similarity: 0.6),
                                  1: MeetingFixtures.voice(2)])
        XCTAssertNil(harness.name(2, in: "m1"), "A new segmentation starts without names")
        try await harness.process("m1")

        XCTAssertEqual(harness.name(2, in: "m1"), "Sarah Jansen")
        XCTAssertEqual(harness.name(0, in: "m1"), "Tom de Vries")
        XCTAssertEqual(harness.profiles(named: "Sarah Jansen").count, 1)
        XCTAssertEqual(harness.profiles(named: "Tom de Vries").count, 1)
        XCTAssertEqual(harness.profile(2, in: "m1")?.id, sarah, "The person keeps their profile")
        XCTAssertEqual(harness.profile(0, in: "m1")?.id, tom)
        XCTAssertEqual(harness.store.profile(withID: sarah)?.voiceSamples?.count, 1)
    }

    func testAProfileTheUserUnlinkedFromAVoiceIsNotPutBack() async throws {
        let sarah = try harness.store.createSpeakerProfile(name: "Sarah Jansen")
        try harness.addMeeting("m1", evidence: sarahAndTom(), voices: [1: MeetingFixtures.voice(1)])
        try harness.store.linkSpeaker(speakerID: 0, recordID: "m1", profileID: sarah.id)
        try harness.store.linkSpeaker(speakerID: 0, recordID: "m1", profileID: nil)

        await harness.namer.reconcile(recordID: "m1")
        XCTAssertNil(harness.profile(0, in: "m1"))
    }

    // MARK: Undo

    func testUndoRemovesAnAutomaticNameAndItIsNotProposedAgain() async throws {
        try harness.addMeeting("m1", evidence: sarahAndTom(), voices: distinctVoices)
        try await harness.process("m1")
        let entry = try XCTUnwrap(harness.namer.applied(for: "m1").first { $0.name == "Sarah Jansen" })

        harness.namer.undo(entry, recordID: "m1")
        XCTAssertNil(harness.profile(0, in: "m1"))
        XCTAssertNil(harness.name(0, in: "m1"))
        XCTAssertTrue(harness.profiles(named: "Sarah Jansen").isEmpty)
        XCTAssertEqual(harness.name(1, in: "m1"), "Tom de Vries")
        XCTAssertNil(harness.namer.pending["m1"])
        XCTAssertNil(harness.namer.lastError)

        await harness.namer.reconcile(recordID: "m1")
        XCTAssertNil(harness.name(0, in: "m1"))
    }

    func testUndoOfARenameRestoresThePlaceholderEverywhere() async throws {
        try harness.addMeeting("old", voices: distinctVoices)
        try await harness.process("old")
        try harness.addMeeting("m1", evidence: sarahAndTom(),
                               voices: [0: MeetingFixtures.voice(0, similarity: 0.95), 1: MeetingFixtures.voice(1, similarity: 0.95),
                                        2: MeetingFixtures.voice(2, similarity: 0.95)])
        try await harness.process("m1")
        let entry = try XCTUnwrap(harness.namer.applied(for: "m1").first { $0.name == "Sarah Jansen" })

        harness.namer.undo(entry, recordID: "m1")
        XCTAssertEqual(harness.name(0, in: "m1"), "Unnamed speaker 1")
        XCTAssertEqual(harness.name(0, in: "old"), "Unnamed speaker 1")
    }

    func testUndoIsRefusedAfterTheUserChangedTheSpeaker() async throws {
        try harness.addMeeting("m1", evidence: sarahAndTom(), voices: distinctVoices)
        try await harness.process("m1")
        let entry = try XCTUnwrap(harness.namer.applied(for: "m1").first { $0.name == "Sarah Jansen" })
        try harness.store.renameSpeakerProfile(id: try XCTUnwrap(harness.profile(0, in: "m1")).id, name: "Sara J.")

        harness.namer.undo(entry, recordID: "m1")
        XCTAssertEqual(harness.name(0, in: "m1"), "Sara J.")
        XCTAssertNotNil(harness.namer.lastError)
    }

    // MARK: The owner

    func testTheOwnerIsNamedFromTheMicrophoneAndThenRecognisedByVoice() async throws {
        let levels = MeetingFixtures.levels(duration: 80, microphone: [0...20, 40...60], system: [20...40, 60...80])
        try harness.addMeeting("call", diarization: MeetingFixtures.twoVoices,
                               evidence: MeetingFixtures.evidence(roster: ["Robin Bakker (jij)", "Sarah Jansen"]),
                               levels: levels, voices: [0: MeetingFixtures.voice(0), 1: MeetingFixtures.voice(1)])
        try await harness.process("call")

        XCTAssertEqual(harness.name(0, in: "call"), "Robin Bakker")
        XCTAssertEqual(harness.name(1, in: "call"), "Sarah Jansen")
        let owner = try XCTUnwrap(harness.namer.ownerProfile)
        XCTAssertEqual(owner.id, harness.profile(0, in: "call")?.id)

        // In person: no channels, no window. The voice model alone finds the owner.
        try harness.addMeeting("room", diarization: MeetingFixtures.twoVoices,
                               voices: [0: MeetingFixtures.voice(3), 1: MeetingFixtures.voice(0, similarity: 0.9)])
        try await harness.process("room")
        XCTAssertEqual(harness.profile(1, in: "room")?.id, owner.id)
    }

    func testAnUnfamiliarVoiceOnTheMicrophoneIsAskedAboutNotAssumedToBeTheOwner() async throws {
        let levels = MeetingFixtures.levels(duration: 80, microphone: [0...20, 40...60], system: [20...40, 60...80])
        try harness.addMeeting("call", diarization: MeetingFixtures.twoVoices, levels: levels,
                               voices: [0: MeetingFixtures.voice(0), 1: MeetingFixtures.voice(1)])
        try await harness.process("call")
        let owner = try XCTUnwrap(harness.namer.ownerProfile)

        // Someone else used this Mac's microphone in the next call.
        try harness.addMeeting("guest", diarization: MeetingFixtures.twoVoices, levels: levels,
                               voices: [0: MeetingFixtures.voice(4), 1: MeetingFixtures.voice(1, similarity: 0.95)])
        try await harness.process("guest")

        XCTAssertNotEqual(harness.profile(0, in: "guest")?.id, owner.id)
        XCTAssertEqual(harness.namer.pending["guest"]?.map(\.reason), [.isThisYou])
        XCTAssertEqual(harness.store.profile(withID: owner.id)?.voiceSamples?.count, 1)
    }

    func testForgettingTheContextKeepsAppliedNames() async throws {
        try harness.addMeeting("m1", evidence: sarahAndTom(), voices: distinctVoices)
        try await harness.process("m1")

        harness.namer.forget(recordID: "m1")
        XCTAssertNil(harness.contexts.context(for: "m1"))
        XCTAssertEqual(harness.name(0, in: "m1"), "Sarah Jansen")
        XCTAssertTrue(harness.namer.applied(for: "m1").isEmpty)
    }
}
