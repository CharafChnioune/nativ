import XCTest

@MainActor
final class MeetingNameInferenceTests: XCTestCase {
    /// Mark introduces himself, then asks Sarah, who answers.
    private let meeting = MeetingFixtures.diarization([
        (0, 0, 10, "Good morning everyone, I am Mark from the sales team."),
        (1, 10, 20, "Thanks Mark. Sarah, what do you think about the proposal?"),
        (2, 20, 30, "I think it looks good, let us go ahead."),
        (1, 30, 40, "Great, thank you all. Peter could not join today."),
    ])

    private func entry(_ speaker: Int, _ name: String, _ quote: String, kind: String = "self") -> String {
        #"{"speaker":"Speaker \#(speaker)","name":"\#(name)","kind":"\#(kind)","quote":"\#(quote)"}"#
    }

    private func parse(_ entries: [String], unnamed: Set<Int> = [0, 1, 2]) -> [MeetingNameHint] {
        MeetingNameInference.parse(#"Here you go: {"speakers":[\#(entries.joined(separator: ","))]}"#,
                                   diarization: meeting, unnamed: unnamed)
    }

    func testIntroductionsAndDirectAddressesBecomeHintsAtTheRightVoice() {
        let hints = parse([entry(1, "Mark", "I am Mark from the sales team"),
                           entry(3, "Sarah", "Sarah, what do you think", kind: "addressed")])
        XCTAssertEqual(hints.map(\.name), ["Mark", "Sarah"])
        XCTAssertEqual(hints.map(\.time), [5, 25], "Each hint points into a turn of the person it names")
        XCTAssertEqual(MeetingSpeakerFusion.soloSpeaker(at: hints[1].time, in: meeting), 2)
    }

    func testOnlyGroundedHintsSurvive() {
        // A phrase that was never said.
        XCTAssertTrue(parse([entry(1, "Mark", "my name is Mark Jones")]).isEmpty)
        // A phrase that was said but does not contain the name.
        XCTAssertTrue(parse([entry(3, "Sarah", "I think it looks good")]).isEmpty)
        // Speaker 2 mentions Mark; that does not make speaker 2 Mark.
        XCTAssertTrue(parse([entry(2, "Mark", "Thanks Mark. Sarah, what")]).isEmpty)
        // Peter is talked about but never speaks next to that sentence as an unnamed third person.
        XCTAssertTrue(parse([entry(1, "Peter", "Peter could not join today", kind: "addressed")]).isEmpty)
        // Voices that already have a name are left alone.
        XCTAssertTrue(parse([entry(1, "Mark", "I am Mark from the sales team")], unnamed: [1, 2]).isEmpty)
        // Not names.
        XCTAssertTrue(parse([entry(1, "Guest", "I am Mark from the sales team")]).isEmpty)
        XCTAssertTrue(parse([entry(9, "Mark", "I am Mark from the sales team")]).isEmpty)
        XCTAssertTrue(MeetingNameInference.parse("no json here", diarization: meeting, unnamed: [0]).isEmpty)
        XCTAssertTrue(MeetingNameInference.parse(#"{"speakers":"all of them"}"#, diarization: meeting, unnamed: [0]).isEmpty)
    }

    func testOneNameForTwoVoicesIsDropped() {
        let hints = parse([entry(1, "Mark", "I am Mark from the sales team"),
                           entry(3, "Mark", "Thanks Mark. Sarah, what", kind: "addressed")])
        XCTAssertTrue(hints.isEmpty)
    }

    func testIntroductionCuesInEnglishAndDutch() {
        XCTAssertTrue(MeetingNameInference.isIntroduction(["i", "am", "mark"], name: "mark"))
        XCTAssertTrue(MeetingNameInference.isIntroduction(["hallo", "ik", "ben", "mark"], name: "mark"))
        XCTAssertTrue(MeetingNameInference.isIntroduction(["met", "mark"], name: "mark"))
        XCTAssertTrue(MeetingNameInference.isIntroduction(["mark", "here"], name: "mark"))
        XCTAssertFalse(MeetingNameInference.isIntroduction(["thanks", "mark"], name: "mark"))
        XCTAssertFalse(MeetingNameInference.isIntroduction(["i", "am", "tired"], name: "mark"))
    }

    func testThePromptNeverContainsNamesNativAlreadyBelieves() {
        var named = meeting
        named.speakerNames = ["0": "Mark Visser", "1": "Tom de Vries"]
        let transcript = MeetingNameInference.transcript(named)
        XCTAssertTrue(transcript.hasPrefix("Speaker 1: Good morning everyone"))
        XCTAssertFalse(transcript.contains("Visser"))
        XCTAssertFalse(transcript.contains("Tom de Vries"))
        XCTAssertEqual(transcript.components(separatedBy: "\n").count, 4)
    }
}
