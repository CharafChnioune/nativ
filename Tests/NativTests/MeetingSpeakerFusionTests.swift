import XCTest

@MainActor
final class MeetingSpeakerFusionTests: XCTestCase {
    private typealias Fusion = MeetingSpeakerFusion

    private func fuse(_ diarization: AudioDiarization = MeetingFixtures.threeVoices, evidence: MeetingEvidence? = nil,
                      levels: MeetingTrackLevels? = nil, attendees: [String] = [], ownerName: String? = "Robin Bakker",
                      hints: [MeetingNameHint] = [], dismissed: [Int: Set<String>] = [:]) -> Fusion.Output {
        Fusion.fuse(.init(diarization: diarization, evidence: evidence, levels: levels, attendees: attendees,
                          ownerName: ownerName, hints: hints, dismissed: dismissed))
    }

    private func candidate(_ speaker: Int, in output: Fusion.Output) -> MeetingSpeakerCandidate? {
        output.candidates.first { $0.speakerID == speaker }
    }

    // MARK: Names

    func testNormalizerReducesMeetingLabelsToThePersonsName() throws {
        let normalize = MeetingNameNormalizer.normalize
        XCTAssertEqual(normalize("Jansen, Sarah (External)")?.name, "Sarah Jansen")
        XCTAssertEqual(normalize("Berg, Jan van den")?.name, "Jan van den Berg")
        XCTAssertEqual(normalize("Sarah Jansen | Acme BV")?.name, "Sarah Jansen")
        XCTAssertEqual(normalize("Zoë  Müller-Çelik [Guest]")?.key, "zoe muller celik")
        XCTAssertEqual(normalize("Robin Bakker (jij)")?.isSelf, true)
        XCTAssertEqual(normalize("Robin Bakker (Host, me)")?.isSelf, true)
        XCTAssertEqual(normalize("Robin Bakker (Host)")?.isSelf, false)
        XCTAssertEqual(normalize("Boardroom 3")?.kind, .device)
        XCTAssertEqual(normalize("iPhone van Sarah")?.kind, .device)
        XCTAssertEqual(normalize("Sarah Jansen")?.kind, .person)
        XCTAssertNil(normalize("+31 6 12345678"))
        XCTAssertNil(normalize("sarah@example.com"))
        XCTAssertNil(normalize("Guest"))
        XCTAssertNil(normalize("(unverified)"))
        XCTAssertEqual(try XCTUnwrap(normalize(String(repeating: "A", count: 300))).name.count, MeetingNameNormalizer.maximumLength)
    }

    func testNameMatchingSeparatesExactPartialAndDifferentPeople() {
        let match = MeetingNameNormalizer.match
        XCTAssertEqual(match("Sarah Jansen", "sarah  JANSEN"), .exact)
        XCTAssertEqual(match("Sarah", "Sarah Jansen"), .partial)
        XCTAssertEqual(match("S. Jansen", "Sarah Jansen"), .partial)
        XCTAssertEqual(match("Sarah Jansen", "Sarah de Vries"), .none)
        XCTAssertEqual(match("S", "Sarah Jansen"), .none)
        XCTAssertEqual(MeetingNameNormalizer.resolve("Sarah", among: ["Sarah Jansen", "Tom de Vries"]), "Sarah Jansen")
        XCTAssertNil(MeetingNameNormalizer.resolve("Sarah", among: ["Sarah Jansen", "Sarah de Vries"]))
    }

    // MARK: Speaking marker

    func testDominantMarkerNamesEachVoiceAndEstimatesItsDelay() throws {
        // The marker trails each voice by 1.4 s.
        let evidence = MeetingFixtures.evidence(
            roster: ["Jansen, Sarah (External)", "Tom de Vries", "Mila Koster"],
            speaking: [("Jansen, Sarah (External)", 1.4, 21.4), ("Tom de Vries", 21.4, 41.4), ("Mila Koster", 41.4, 61.4),
                       ("Jansen, Sarah (External)", 61.4, 76.4), ("Tom de Vries", 76.4, 91.4)])
        let output = fuse(evidence: evidence)

        XCTAssertEqual(try XCTUnwrap(output.lag[0]), 1.4, accuracy: 0.11)
        XCTAssertEqual(candidate(0, in: output)?.name, "Sarah Jansen")
        XCTAssertEqual(candidate(0, in: output)?.tier, .auto)
        XCTAssertEqual(candidate(1, in: output)?.name, "Tom de Vries")
        XCTAssertEqual(candidate(1, in: output)?.tier, .auto)
        // One long turn is enough when it lasts.
        XCTAssertEqual(candidate(2, in: output)?.name, "Mila Koster")
        XCTAssertEqual(candidate(2, in: output)?.tier, .auto)
        XCTAssertEqual(candidate(0, in: output)?.sources, [.speaking])
    }

    func testAStrayReadingNamesNobodyAndAShortOneIsOnlyASuggestion() {
        let stray = fuse(evidence: MeetingFixtures.evidence(speaking: [("Peter de Boer", 5, 6.2)]))
        XCTAssertTrue(stray.candidates.isEmpty)

        let short = fuse(evidence: MeetingFixtures.evidence(speaking: [("Peter de Boer", 5, 9)]))
        XCTAssertEqual(candidate(0, in: short)?.tier, .suggest)
    }

    func testAnEvenlySplitMarkerIsNotAppliedAutomatically() {
        // Two names shared the time voice 0 spoke: 55 % against 45 %.
        let evidence = MeetingFixtures.evidence(speaking: [
            ("Sarah Jansen", 1, 12), ("Tom de Vries", 12, 21), ("Sarah Jansen", 61, 69), ("Tom de Vries", 69, 76)])
        let output = fuse(evidence: evidence)
        XCTAssertNotEqual(candidate(0, in: output)?.tier, .auto)
    }

    func testMomentsWithTwoMarkedNamesAreNoEvidence() {
        // Both tiles were highlighted the whole time voice 0 spoke.
        let evidence = MeetingFixtures.evidence(speaking: [
            ("Sarah Jansen", 1, 21), ("Tom de Vries", 1, 21), ("Tom de Vries", 21, 41), ("Tom de Vries", 76, 91)])
        let output = fuse(evidence: evidence)
        XCTAssertNil(candidate(0, in: output))
        XCTAssertEqual(candidate(1, in: output)?.name, "Tom de Vries")
    }

    func testMarkerSeenOnlyBrieflyOfAVoicesObservedSpeechIsNotAutomatic() {
        // The meeting window was readable throughout, yet the name was marked for 7 of 35 seconds.
        var evidence = MeetingFixtures.evidence(speaking: [("Sarah Jansen", 1, 4.5), ("Sarah Jansen", 61, 64.5)])
        evidence.coverage = [.init(start: 0, end: 90, source: 0)]
        XCTAssertEqual(candidate(0, in: fuse(evidence: evidence))?.tier, .suggest)
    }

    func testOneNameOnTwoVoicesIsSharedNotDuplicatedAndRoomsAreNeverPeople() {
        let evidence = MeetingFixtures.evidence(speaking: [
            ("Sarah Jansen", 1, 21), ("Sarah Jansen", 61, 76), ("Sarah Jansen", 21, 41), ("Sarah Jansen", 76, 91),
            ("Boardroom 3", 41, 61)])
        let output = fuse(evidence: evidence)
        let holders = output.candidates.filter { $0.nameKey == "sarah jansen" }
        XCTAssertEqual(holders.filter { $0.tier == .auto }.count, 1)
        XCTAssertEqual(holders.filter { $0.sharesNameWith != nil }.count, 1)
        XCTAssertEqual(candidate(2, in: output)?.isDevice, true)
        XCTAssertEqual(candidate(2, in: output)?.tier, .suggest)
    }

    func testDismissedNamesAreNotProposedForThatVoiceAgain() {
        let evidence = MeetingFixtures.evidence(speaking: [("Sarah Jansen", 1, 21), ("Sarah Jansen", 61, 76)])
        XCTAssertEqual(candidate(0, in: fuse(evidence: evidence))?.name, "Sarah Jansen")
        XCTAssertNil(candidate(0, in: fuse(evidence: evidence, dismissed: [0: ["sarah jansen"]])))
        XCTAssertNotNil(candidate(0, in: fuse(evidence: evidence, dismissed: [1: ["sarah jansen"]])))
    }

    // MARK: Captions

    func testCaptionsNameVoicesByWhatWasSaidDespiteTimingAndSpellingDifferences() {
        // Captions appear twelve seconds late and spell a date differently.
        let evidence = MeetingFixtures.evidence(roster: ["Sarah Jansen", "Tom de Vries"], captions: [
            ("Sarah", "welcome everyone let us start with the planning for next quarter and the open actions", 12, 30),
            ("Tom de Vries", "Thanks, the budget proposal is ready and I will share it after this call", 32, 50),
            ("Sarah", "good then we move the review to the 1st of December", 72, 85),
            ("Tom de Vries", "agreed I will send the invitation today", 87, 99)])
        let output = fuse(evidence: evidence)
        XCTAssertEqual(candidate(0, in: output)?.name, "Sarah Jansen", "A first name resolves to the one roster name it fits")
        XCTAssertEqual(candidate(0, in: output)?.tier, .auto)
        XCTAssertEqual(candidate(0, in: output)?.sources, [.captions])
        XCTAssertEqual(candidate(1, in: output)?.name, "Tom de Vries")
        XCTAssertNil(candidate(2, in: output))
    }

    func testCaptionsOfCommonWordsMatchNothing() {
        let evidence = MeetingFixtures.evidence(captions: [
            ("Sarah Jansen", "the and we will it is for that", 5, 9), ("Sarah Jansen", "ok yes", 20, 21)])
        XCTAssertTrue(fuse(evidence: evidence).candidates.isEmpty)
        XCTAssertEqual(Fusion.coveredTokens(caption: ["we", "will", "see"], turn: ["we will go"]), 0)
        XCTAssertEqual(Fusion.coveredTokens(caption: ["a", "b", "c", "d"], turn: ["a b c"]), 3)
    }

    func testTwoWeakSourcesThatAgreeBecomeAutomaticAndOnesThatDisagreeDoNot() {
        let caption = ("Tom de Vries", "thanks the budget proposal is ready and I will", 24.0, 30.0)
        let agreeing = MeetingFixtures.evidence(speaking: [("Tom de Vries", 21, 25)], captions: [caption])
        let agreed = candidate(1, in: fuse(evidence: agreeing))
        XCTAssertEqual(agreed?.tier, .auto)
        XCTAssertEqual(Set(agreed?.sources ?? []), [.speaking, .captions])

        let disagreeing = MeetingFixtures.evidence(
            speaking: [("Mila Koster", 21, 41), ("Mila Koster", 76, 91)], captions: [caption])
        XCTAssertEqual(candidate(1, in: fuse(evidence: disagreeing))?.tier, .suggest)
    }

    // MARK: Microphone and one-to-one meetings

    func testTheOneLocalVoiceIsTheOwnerEvenWithLoudspeakerEcho() {
        let levels = MeetingFixtures.levels(duration: 80, microphone: [0...80], system: [20...40, 60...80])
        let output = fuse(MeetingFixtures.twoVoices, levels: levels)
        XCTAssertEqual(output.ownerSpeakerID, 0)
        XCTAssertEqual(candidate(0, in: output)?.name, "Robin Bakker")
        XCTAssertEqual(candidate(0, in: output)?.tier, .auto)
        XCTAssertEqual(candidate(0, in: output)?.isOwner, true)
        XCTAssertNil(candidate(1, in: output))
    }

    func testTwoLocalVoicesOrNoRemoteVoiceMeanNobodyIsTheOwner() {
        // A shared laptop in a room: both voices use the microphone.
        let room = MeetingFixtures.levels(duration: 80, microphone: [0...80])
        XCTAssertNil(fuse(MeetingFixtures.twoVoices, levels: room).ownerSpeakerID)
        XCTAssertTrue(fuse(MeetingFixtures.twoVoices, levels: room).candidates.isEmpty)
    }

    func testTheOwnersNameNeverGoesToAVoiceFromTheCall() {
        let levels = MeetingFixtures.levels(duration: 80, microphone: [0...20, 40...60], system: [20...40, 60...80])
        // The meeting marked the owner's own tile while the remote person spoke.
        let evidence = MeetingFixtures.evidence(roster: ["Robin Bakker (jij)", "Sarah Jansen"], speaking: [
            ("Robin Bakker (jij)", 21, 41), ("Robin Bakker (jij)", 61, 81)], selfName: "Robin Bakker")
        let output = fuse(MeetingFixtures.twoVoices, evidence: evidence, levels: levels)
        XCTAssertEqual(candidate(0, in: output)?.name, "Robin Bakker")
        XCTAssertEqual(candidate(1, in: output)?.name, "Sarah Jansen")
    }

    func testOneToOneMeetingsNameTheOtherPersonFromTheRosterOrTheCalendar() {
        let levels = MeetingFixtures.levels(duration: 80, microphone: [0...20, 40...60], system: [20...40, 60...80])
        let shown = fuse(MeetingFixtures.twoVoices,
                         evidence: MeetingFixtures.evidence(roster: ["Robin Bakker (jij)", "Jansen, Sarah"]), levels: levels)
        XCTAssertEqual(candidate(1, in: shown)?.name, "Sarah Jansen")
        XCTAssertEqual(candidate(1, in: shown)?.tier, .auto)
        XCTAssertEqual(candidate(1, in: shown)?.sources, [.roster])

        let invited = fuse(MeetingFixtures.twoVoices, levels: levels, attendees: ["Robin Bakker", "Sarah Jansen"])
        XCTAssertEqual(candidate(1, in: invited)?.name, "Sarah Jansen")
        XCTAssertEqual(candidate(1, in: invited)?.sources, [.calendar])

        // Three people were invited: the second voice could be either of the others.
        let larger = fuse(MeetingFixtures.twoVoices, levels: levels,
                          attendees: ["Robin Bakker", "Sarah Jansen", "Tom de Vries"])
        XCTAssertNil(candidate(1, in: larger))
    }

    func testSomeoneElsesNameOnTheOnlyLocalVoiceNeedsReview() {
        let levels = MeetingFixtures.levels(duration: 80, microphone: [0...20, 40...60], system: [20...40, 60...80])
        // A colleague spoke from the owner's desk under their own tile... or the marker was wrong.
        let evidence = MeetingFixtures.evidence(speaking: [("Tom de Vries", 1, 21), ("Tom de Vries", 41, 61)])
        let output = fuse(MeetingFixtures.twoVoices, evidence: evidence, levels: levels, ownerName: nil)
        XCTAssertEqual(candidate(0, in: output)?.name, "Tom de Vries")
        XCTAssertEqual(candidate(0, in: output)?.tier, .auto, "Without a known owner name there is nothing to contradict")

        let named = fuse(MeetingFixtures.twoVoices, evidence: evidence, levels: levels)
        XCTAssertEqual(candidate(0, in: named)?.name, "Robin Bakker", "The microphone outranks the marker")
    }

    // MARK: Conversation hints and talk time

    func testConversationHintsAreOnlyEverSuggestions() {
        let hint = MeetingNameHint(name: "Mila", quote: "Hi, I am Mila", time: 45)
        let output = fuse(evidence: MeetingFixtures.evidence(roster: ["Mila Koster"]), hints: [hint])
        XCTAssertEqual(candidate(2, in: output)?.name, "Mila Koster")
        XCTAssertEqual(candidate(2, in: output)?.tier, .suggest)
        XCTAssertEqual(candidate(2, in: output)?.sources, [.conversation])

        // A hint does not confirm a weak marker: hearsay is not an independent source.
        let weak = MeetingFixtures.evidence(roster: ["Mila Koster"], speaking: [("Mila Koster", 41, 45)])
        XCTAssertEqual(candidate(2, in: fuse(evidence: weak, hints: [hint]))?.tier, .suggest)
    }

    func testNamesFollowVoicesAcrossANewSegmentation() {
        let evidence = MeetingFixtures.evidence(speaking: [("Sarah Jansen", 1, 21), ("Sarah Jansen", 61, 76)])
        XCTAssertEqual(candidate(0, in: fuse(evidence: evidence))?.name, "Sarah Jansen")
        // Transcribed again: the same person is now voice 1.
        let renumbered = MeetingFixtures.diarization([
            (1, 0, 20, "Welcome everyone."), (0, 20, 40, "Thanks."), (2, 40, 60, "Fine."),
            (1, 60, 75, "Good."), (0, 75, 90, "Agreed.")])
        let output = fuse(renumbered, evidence: evidence)
        XCTAssertEqual(candidate(1, in: output)?.name, "Sarah Jansen")
        XCTAssertNil(candidate(0, in: output))
    }

    func testTalkTimeSharesAddUpAndFollowNames() throws {
        var diarization = MeetingFixtures.threeVoices
        diarization.speakerNames = ["0": "Sarah Jansen"]
        let entries = MeetingTalkTime.compute(diarization)
        XCTAssertEqual(entries.map(\.speakerID), [0, 1, 2])
        XCTAssertEqual(entries[0].name, "Sarah Jansen")
        XCTAssertEqual(entries[0].seconds, 35, accuracy: 0.001)
        XCTAssertEqual(entries.reduce(0) { $0 + $1.share }, 1, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(entries.last).name, "Speaker 3")
    }
}
