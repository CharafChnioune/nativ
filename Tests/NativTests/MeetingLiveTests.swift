import XCTest
@testable import Nativ

/// What a meeting leaves ready while it runs: the proposals of each round, and the drafts made from them.
/// All text here is made up.
@MainActor
final class MeetingLiveTests: XCTestCase {
    private let transcript = """
        [00:05] Robin Visser: Ik mail Sam morgen de tekening van de gevel.

        [00:12] Others: Dan vraag ik de offerte op bij de aannemer. En Noor mailt de planning naar Kim.

        [00:20] Others: We zien elkaar weer op veertien januari om tien uur.
        """

    private func add(_ text: String, owner: String?, due: String? = nil, quote: String = "een citaat van vier woorden") -> MeetingProposal {
        MeetingProposal(recordID: "r", change: .add(kind: .action, text: text, owner: owner, due: due), quote: quote)
    }

    func testOnlyAMailTheOwnerPromisedBecomesADraft() {
        let raw = """
            {"decisions":[],"actions":[],"updates":[],
             "mails":[{"to":"Sam","subject":"Tekening gevel","body":"Hierbij de tekening van de gevel.","quote":"Ik mail Sam morgen de tekening"},
                      {"to":"Kim","subject":"Planning","body":"De planning.","quote":"Noor mailt de planning naar Kim"},
                      {"to":"Sam","subject":"Verzonnen","body":"Niet gezegd.","quote":"ik stuur Sam ook de begroting"}],
             "next_meetings":[{"date":"2027-01-14","time":"10:00","quote":"weer op veertien januari om tien uur"},
                              {"date":"2027-01-21","time":"25:99","quote":"dit staat nergens in de tekst"}]}
            """
        let found = MeetingActionExtractor.parse(raw, recordID: "r", transcript: transcript, existing: [], owner: "Robin Visser")
        XCTAssertEqual(found.map(\.change), [
            .mail(to: "Sam", subject: "Tekening gevel", body: "Hierbij de tekening van de gevel."),
            .followUp(day: "2027-01-14", time: "10:00"),
        ])
        XCTAssertTrue(found.allSatisfy(\.isDraft))
        // Who the owner is, is not known: no mail at all. The next meeting needs no owner.
        let unnamed = MeetingActionExtractor.parse(raw, recordID: "r", transcript: transcript, existing: [])
        XCTAssertEqual(unnamed.map(\.change), [.followUp(day: "2027-01-14", time: "10:00")])
        // An answer in the form of before the drafts is still read.
        XCTAssertEqual(MeetingActionExtractor.parse(#"{"decisions":[],"actions":[],"updates":[]}"#, recordID: "r", transcript: transcript, existing: []), [])
    }

    func testALaterRoundChangesWhatWasFoundAndAddsNothingTwice() {
        let listed = MeetingItem(id: "L1", kind: .action, text: "Vergunning aanvragen", owner: "Kim")
        let offer = add("Offerte opvragen", owner: "Piet")
        let drawing = add("Tekening nakijken", owner: "Sam")
        var live = [offer, drawing, MeetingProposal(recordID: "r", change: .mail(to: "Sam", subject: "A", body: "eerst"), quote: "q"),
                    MeetingProposal(recordID: "r", change: .followUp(day: "2027-01-07", time: nil), quote: "q")]
        // The model sees what the meeting gave so far as items, by the proposal's id.
        XCTAssertEqual(MeetingConcepts.items(of: live).map(\.id), [offer.id, drawing.id])
        live = MeetingConcepts.merged(live, with: [
            add("offerte opvragen.", owner: "Piet"),
            MeetingProposal(recordID: "r", change: .update(itemID: offer.id, status: nil, owner: "Noor", due: "2027-01-15", remark: nil), quote: "q"),
            MeetingProposal(recordID: "r", change: .update(itemID: drawing.id, status: .dropped, owner: nil, due: nil, remark: nil), quote: "q"),
            MeetingProposal(recordID: "r", change: .update(itemID: "L1", status: .inProgress, owner: nil, due: nil, remark: nil), quote: "q1"),
            MeetingProposal(recordID: "r", change: .update(itemID: "L1", status: nil, owner: nil, due: "2027-02-01", remark: nil), quote: "q2"),
            MeetingProposal(recordID: "r", change: .update(itemID: "nergens", status: .done, owner: nil, due: nil, remark: nil), quote: "q"),
            MeetingProposal(recordID: "r", change: .mail(to: "sam", subject: "B", body: "later"), quote: "q"),
            MeetingProposal(recordID: "r", change: .followUp(day: "2027-01-14", time: "10:00"), quote: "q"),
        ], items: [listed])
        XCTAssertEqual(live.map(\.change), [
            .add(kind: .action, text: "Offerte opvragen", owner: "Noor", due: "2027-01-15"),
            .mail(to: "sam", subject: "B", body: "later"),
            .update(itemID: "L1", status: .inProgress, owner: nil, due: "2027-02-01", remark: nil),
            .followUp(day: "2027-01-14", time: "10:00"),
        ])
        // The changed action is still the same proposal: what the user sees does not jump.
        XCTAssertEqual(live[0].id, offer.id)
    }

    func testTheLastCheckKeepsWhatTheTranscriptStillSays() {
        // As the trial of 2026-12-23 went: the meeting found that Kim takes over, the last check missed it and found
        // Noor's action, which the meeting had missed.
        let listed = MeetingItem(id: "L1", kind: .action, text: "Tekening van de kelder nakijken", owner: "Sam")
        func said(_ change: MeetingProposal.Change, _ quote: String) -> MeetingProposal { MeetingProposal(recordID: "r", change: change, quote: quote) }
        let takeover = said(.update(itemID: "L1", status: nil, owner: "Kim", due: "2027-01-08", remark: nil), "Kim kijkt de tekening van de kelder na, in plaats van Sam.")
        let live = [
            takeover,
            said(.add(kind: .decision, text: "De gevelinhoud wordt uitgevoerd", owner: nil, due: nil), "we hebben besloten dat de gevel inhoud wordt uitgevoerd"),
            said(.add(kind: .action, text: "Steiger bestellen", owner: "Piet", due: nil), "Piet bestelt de stijger voor de gevel"),
            said(.followUp(day: "2027-01-14", time: "10:00"), "we zien elkaar weer op donderdag 14 januari om 10 uur"),
            said(.mail(to: "Noor", subject: "Planning", body: "De planning"), "ik mail Noor morgen de planning"),
        ]
        let checked = [
            said(.add(kind: .decision, text: "De gevel wordt uitgevoerd in hout", owner: nil, due: nil), "En we hebben besloten dat de gevel inhoud wordt uitgevoerd."),
            said(.add(kind: .action, text: "Offerte opvragen", owner: "Noor", due: "2027-01-15"), "Noor vraagt de offerte voor de liftinstallatie op"),
        ]
        let transcript = MeetingActionExtractor.normalized(
            "Noor vraagt de offerte voor de liftinstallatie op. En we hebben besloten dat de gevel inhoud wordt uitgevoerd. Kim kijkt de tekening van de kelder na in plaats van Sam. Goed, we zien elkaar weer op donderdag 14 januari om 10 uur.")
        func settle(_ checked: [MeetingProposal], keepsMail: Bool = true) -> [MeetingProposal.Change] {
            MeetingConcepts.settled(live: live, checked: checked, items: [listed],
                                    stands: { transcript.contains(MeetingActionExtractor.normalized($0)) }, keepsMail: keepsMail).map(\.change)
        }
        // The check's own, then what the meeting gave and the transcript still says. The decision in the same words
        // is the check's; the action the transcript does not hold is gone; the promised mail was heard by the microphone.
        XCTAssertEqual(settle(checked), [
            checked[0].change, checked[1].change, takeover.change, live[3].change, live[4].change,
        ])
        // A transcript that names the user shows a promised mail itself.
        XCTAssertFalse(settle(checked, keepsMail: false).contains(live[4].change))
        // The check wins for the same item and for the next meeting. The decision it says nothing about stays.
        let other = [said(.update(itemID: "L1", status: .done, owner: nil, due: nil, remark: nil), "de tekening is klaar en nagekeken"),
                     said(.followUp(day: "2027-01-21", time: nil), "volgende keer op 21 januari dus")]
        XCTAssertEqual(settle(other, keepsMail: false), [other[0].change, other[1].change, live[1].change])
    }

    func testEachPersonGetsOneMailAndNobodyAGuessedAddress() {
        let listed = MeetingItem(id: "L1", kind: .action, text: "Vergunning aanvragen", owner: "Kim", due: "2027-01-20")
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        var proposals = [
            add("Offerte opvragen", owner: "Piet", due: "2027-01-15", quote: "ik vraag de offerte op"),
            add("Tekening nakijken", owner: "Piet"),
            add("Notulen rondsturen", owner: "Robin"),
            add("Zonder eigenaar", owner: nil),
            MeetingProposal(recordID: "r", change: .add(kind: .decision, text: "We bouwen in hout", owner: nil, due: nil), quote: "q"),
            MeetingProposal(recordID: "r", change: .update(itemID: "L1", status: nil, owner: "Sam", due: nil, remark: nil), quote: "Sam neemt de vergunning over"),
            MeetingProposal(recordID: "r", change: .mail(to: "Sam", subject: "Tekening gevel", body: "Hierbij de tekening."), quote: "q"),
        ]
        let addresses = ["sam de vries": "sam@voorbeeld.example", "piet jansen": "p.jansen@voorbeeld.example", "piet bakker": "p.bakker@voorbeeld.example"]
        var mails = MeetingConcepts.mails(from: proposals, items: [listed], title: "Bouwteam", date: date, owner: "Robin Visser", addresses: addresses)
        XCTAssertEqual(mails.map(\.id), ["to:piet", "to:sam", "promise:sam"])
        // Two people are called Piet: no address. One Sam: his.
        XCTAssertEqual(mails.map(\.address), [nil, "sam@voorbeeld.example", "sam@voorbeeld.example"])
        XCTAssertTrue(mails[0].body.contains("- Offerte opvragen (") && mails[0].body.contains("ik vraag de offerte op") && mails[0].body.contains("- Tekening nakijken\n"))
        XCTAssertTrue(mails[1].body.contains("Vergunning aanvragen") && mails[1].body.contains("Sam neemt de vergunning over"))
        XCTAssertTrue(mails[2].body.contains("Hierbij de tekening.") && mails[2].body.hasSuffix("Robin"))
        XCTAssertEqual(mails[2].subject, "Tekening gevel")
        // A first name counts only when everyone known by it has one address: "Sam" as the invitation's whole name
        // and another Sam beside it is two people.
        XCTAssertEqual(MeetingConcepts.address(of: "Sam", in: ["sam": "a@voorbeeld.example", "sam de vries": "a@voorbeeld.example"]), "a@voorbeeld.example")
        XCTAssertNil(MeetingConcepts.address(of: "Sam", in: ["sam": "a@voorbeeld.example", "sam de vries": "b@voorbeeld.example"]))
        XCTAssertEqual(MeetingConcepts.address(of: "Sam de Vries", in: ["sam": "a@voorbeeld.example", "sam de vries": "b@voorbeeld.example"]), "b@voorbeeld.example")
        XCTAssertNil(MeetingConcepts.address(of: "Sam Jansen", in: ["sam de vries": "b@voorbeeld.example"]))
        // Two invitees with one full name and two addresses, and a third with the same first name: the name is
        // known to be more than one person, so neither it nor its first name gets an address.
        let invited = MeetingCalendar.addresses(from: [
            ("Sam de Vries", "a@voorbeeld.example"), ("Sam de Vries", "b@voorbeeld.example"), ("Sam Jansen", "c@voorbeeld.example"),
            ("Noor", "Noor@Voorbeeld.example"), ("Kim", "kim@voorbeeld.example?cc=x@elders.example"),
        ])
        XCTAssertEqual(invited, ["sam de vries": "", "sam jansen": "c@voorbeeld.example", "noor": "noor@voorbeeld.example", "kim": ""])
        XCTAssertNil(MeetingConcepts.address(of: "Kim", in: invited))
        XCTAssertNil(MeetingConcepts.address(of: "Sam de Vries", in: invited))
        XCTAssertNil(MeetingConcepts.address(of: "Sam", in: invited))
        XCTAssertEqual(MeetingConcepts.address(of: "Sam Jansen", in: invited), "c@voorbeeld.example")
        XCTAssertNil(MeetingConcepts.address(of: "Sam", in: ["sam de vries": ""]))
        // An invitee whose address is no plain address is still a person of that name.
        let odd = MeetingCalendar.addresses(from: [("Kim Bakker", "kim@voorbeeld.example"), ("Kim Smit", "geen adres")])
        XCTAssertEqual(odd, ["kim bakker": "kim@voorbeeld.example", "kim smit": ""])
        XCTAssertNil(MeetingConcepts.address(of: "Kim", in: odd))
        XCTAssertEqual(MeetingConcepts.address(of: "Kim Bakker", in: odd), "kim@voorbeeld.example")
        // What the user filled in on a draft of this meeting wins, for exactly that name.
        XCTAssertEqual(MeetingConcepts.address(of: "Sam", in: invited, chosen: ["sam": "d@voorbeeld.example"]), "d@voorbeeld.example")
        XCTAssertEqual(MeetingConcepts.address(of: "Sam de Vries", in: invited, chosen: ["sam de vries": "a@voorbeeld.example"]), "a@voorbeeld.example")
        XCTAssertNil(MeetingConcepts.address(of: "Sam", in: invited, chosen: ["sam de vries": "a@voorbeeld.example"]))
        // Filled in for another name, it is one more known person of that first name.
        XCTAssertNil(MeetingConcepts.address(of: "Sam", in: ["sam jansen": "c@voorbeeld.example"], chosen: ["sam de vries": "a@voorbeeld.example"]))
        XCTAssertEqual(MeetingConcepts.address(of: "Sam", in: [:], chosen: ["sam de vries": "a@voorbeeld.example"]), "a@voorbeeld.example")
        // What the list knows from an earlier meeting counts only while this meeting's invitation does not say
        // otherwise: "Sam" was one person then, and is another Sam's first name now.
        let known = ["sam": "a@voorbeeld.example", "noor de boer": "n@voorbeeld.example"]
        XCTAssertEqual(MeetingConcepts.address(of: "Sam", in: [:], known: known), "a@voorbeeld.example")
        XCTAssertEqual(MeetingConcepts.address(of: "Sam", in: ["sam de vries": "a@voorbeeld.example"], known: known), "a@voorbeeld.example")
        XCTAssertNil(MeetingConcepts.address(of: "Sam", in: ["sam jansen": "c@voorbeeld.example"], known: known))
        XCTAssertNil(MeetingConcepts.address(of: "Sam", in: ["sam jansen": ""], known: known))
        XCTAssertNil(MeetingConcepts.address(of: "Noor de Boer", in: ["noor de boer": "anders@voorbeeld.example"], known: known))
        XCTAssertEqual(MeetingConcepts.address(of: "Noor", in: [:], known: known), "n@voorbeeld.example")
        // An address that was kept by an older build and is no plain address is not used.
        XCTAssertNil(MeetingConcepts.address(of: "Kim", in: [:], known: ["kim": "kim@voorbeeld.example?cc=x@elders.example"]))
        XCTAssertNil(MeetingConcepts.address(of: "Kim", in: [:], chosen: ["kim": "kim@voorbeeld.example, x@elders.example"]))
        XCTAssertEqual(MeetingConcepts.address(of: "Sam", in: ["sam jansen": "c@voorbeeld.example"], known: known, chosen: ["sam": "a@voorbeeld.example"]), "a@voorbeeld.example")
        // Only one plain address is an address.
        for bad in ["sam", "sam@voorbeeld", "a@b.example, c@d.example", "a@b.example?cc=c@d.example", "a@b.example&body=x", "a b@c.example", "<a@b.example>"] {
            XCTAssertFalse(MeetingConcepts.plausible(bad), bad)
        }
        XCTAssertTrue(MeetingConcepts.plausible("sam.de-vries+werk@voorbeeld.example"))
        // A meeting without a name of its own still gets a subject that reads well.
        let unnamed = MeetingConcepts.mails(from: proposals, items: [listed], title: "", date: date, owner: "Robin Visser")
        XCTAssertFalse(unnamed[0].subject.contains("  ") || unnamed[0].body.contains("“”"))
        XCTAssertNotEqual(unnamed[0].subject, mails[0].subject)

        // Piet's actions go to Noor later in the meeting. His mail stood in Outlook: it says so, and nothing is deleted.
        proposals[0] = add("Offerte opvragen", owner: "Noor")
        proposals[1].decision = .rejected
        mails = MeetingConcepts.mails(from: proposals, items: [listed], title: "Bouwteam", date: date, owner: "Robin Visser",
                                      addresses: addresses, placed: ["to:piet", "to:sam"])
        XCTAssertEqual(mails.map(\.id), ["to:noor", "to:sam", "promise:sam", "to:piet"])
        XCTAssertEqual(mails.map(\.dropped), [false, false, false, true])
        XCTAssertNil(mails[0].address)
    }

    func testTheNextMeetingAndTheAddressesForOutlook() throws {
        let calendar = Calendar.current
        let start = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 22, hour: 10, minute: 2)))
        let named = [MeetingProposal(recordID: "r", change: .followUp(day: "2027-01-07", time: nil), quote: "eerst de zevende"),
                     MeetingProposal(recordID: "r", change: .followUp(day: "2027-01-14", time: "13:30"), quote: "toch de veertiende")]
        var next = try XCTUnwrap(MeetingConcepts.followUp(from: named, start: start, duration: 50 * 60))
        XCTAssertEqual(calendar.dateComponents([.year, .month, .day, .hour, .minute], from: next.start),
                       DateComponents(year: 2027, month: 1, day: 14, hour: 13, minute: 30))
        XCTAssertEqual(next.end.timeIntervalSince(next.start), 45 * 60)
        // No time was named: the time this meeting was planned at.
        next = try XCTUnwrap(MeetingConcepts.followUp(from: [named[0]], start: start, duration: 10))
        XCTAssertEqual(calendar.dateComponents([.hour, .minute], from: next.start), DateComponents(hour: 10, minute: 0))
        XCTAssertEqual(next.end.timeIntervalSince(next.start), 15 * 60)
        XCTAssertNil(MeetingConcepts.followUp(from: [], start: start, duration: 60))

        let invitation = MeetingConcepts.calendarAddress(subject: "Bouwteam & co", next, body: "").absoluteString
        XCTAssertTrue(invitation.hasPrefix("https://outlook.office.com/calendar/0/action/compose?"))
        XCTAssertTrue(invitation.contains("subject=Bouwteam%20%26%20co") && invitation.contains("startdt=2027-01-07T10%3A00%3A00"))
        let mail = MeetingMail(id: "to:sam", to: "Sam", address: "sam@voorbeeld.example", subject: "Acties 1+1", body: "Hoi Sam,\nregel twee")
        let compose = MeetingConcepts.composeAddress(mail).absoluteString
        XCTAssertEqual(compose, "https://outlook.office.com/mail/deeplink/compose?to=sam%40voorbeeld.example&subject=Acties%201%2B1&body=Hoi%20Sam%2C%0Aregel%20twee")
        // Without an address the field stays empty: the user picks the person in Outlook.
        XCTAssertTrue(MeetingConcepts.composeAddress(MeetingMail(id: "x", to: "Piet", subject: "s", body: "b")).absoluteString.contains("to=&subject=s"))
    }

    func testTheKeysForAMailNeverSendIt() {
        let body = "Hoi Sam,\n\n- Offerte opvragen\tvoor vrijdag\r\n  Gezegd: “ik vraag de offerte op”\u{2028}Groet,\nRobin"
        let strokes = MeetingConcepts.strokes(replacingWith: body)
        // Text and plain Returns, and no key with Command or Control: in Outlook, Return with one of them sends.
        XCTAssertTrue(strokes.allSatisfy { $0 == .key("return") || { if case .text(let text) = $0 { return !text.contains { $0.isNewline || $0 == "\t" } }; return false }($0) })
        XCTAssertEqual(strokes.filter { $0 == .key("return") }.count, 5)
        // A subject and an address are one line: no Return at all.
        XCTAssertEqual(MeetingConcepts.strokes(replacingWith: "Acties\nuit overleg", lines: false), [.text("Acties uit overleg")])
        // A rewrite counts when the old text is gone: in the trial the new line stood in front of the old mail.
        XCTAssertTrue(MeetingConcepts.replaced("Vervallen, niet versturen.", old: "Hoi Sam,\n- Tekening", by: "Vervallen, niet versturen."))
        XCTAssertFalse(MeetingConcepts.replaced("Vervallen, niet versturen.Hoi Sam, - Tekening", old: "Hoi Sam,\n- Tekening", by: "Vervallen, niet versturen."))
        XCTAssertTrue(MeetingConcepts.replaced("Hoi Sam, - Tekening - Offerte", old: "Hoi Sam,\n- Tekening", by: "Hoi Sam,\n- Tekening\n- Offerte"))

        // Read back from the page, the text counts as placed whatever the page did to its blank space.
        XCTAssertTrue(MeetingConcepts.holds("Hoi Sam,\u{a0}\n- Offerte opvragen   voor vrijdag Groet, Robin -- handtekening", "Hoi Sam,\n\n- Offerte opvragen voor vrijdag\nGroet,\nRobin"))
        XCTAssertFalse(MeetingConcepts.holds("Hoi Sam, - Offerte", "Hoi Sam,\n- Offerte opvragen"))
        XCTAssertFalse(MeetingConcepts.holds("iets", " \n"))
        // Another form address, as a trial on a stand-in page uses. One that is no address falls back to Outlook's.
        let mail = MeetingMail(id: "x", to: "Sam", subject: "s", body: "b")
        XCTAssertEqual(MeetingConcepts.composeAddress(mail, at: "http://127.0.0.1:8765/compose").absoluteString, "http://127.0.0.1:8765/compose?to=&subject=s&body=b")
        XCTAssertEqual(MeetingConcepts.composeAddress(mail, at: "geen adres").host, "outlook.office.com")
    }

    func testACutAnswerIsAnErrorAndNotAnEmptyMeeting() async throws {
        func read(_ answer: String, _ finish: String) async throws -> [MeetingProposal] {
            try await MeetingActionExtractor.extract(
                transcript: transcript, date: Date(), recordID: "r", openItems: [], owner: "Robin Visser", maxTokens: 4_096,
                contextSize: nil, languageInstruction: "Dutch", complete: { _ in (answer, finish) }, modelID: "model")
        }
        let nothing = #"{"decisions":[],"actions":[],"updates":[],"mails":[],"next_meetings":[]}"#
        // What the meeting gave while it ran must not make way for an answer that broke off.
        for (answer, finish) in [(#"{"decisions":[{"text":"De gevel"#, "length"), ("Dat weet ik niet.", "stop"), (nothing, "length")] {
            do {
                _ = try await read(answer, finish)
                XCTFail("an answer that was cut or is no JSON must be an error")
            } catch {}
        }
        let found = try await read(nothing, "stop")
        XCTAssertEqual(found, [])

        // Who is the user in a transcript: a name in front of a line, not a name that is spoken.
        XCTAssertTrue(MeetingActionExtractor.names("Robin Visser", in: transcript))
        XCTAssertTrue(MeetingActionExtractor.names("Robin", in: "[00:01] Sam + Robin Visser: goed"))
        XCTAssertFalse(MeetingActionExtractor.names("Kim", in: transcript))
        XCTAssertFalse(MeetingActionExtractor.names("Robin Visser", in: "[00:01] Speaker 1: dat doet Robin Visser: morgen"))
    }

    func testOnlyOutlooksOwnHostGetsKeys() throws {
        let outlook = try XCTUnwrap(URL(string: MeetingConcepts.outlook))
        XCTAssertTrue(MeetingConcepts.shows("outlook.office.com/mail/deeplink/compose?to=&subject=s", hostOf: outlook))
        XCTAssertTrue(MeetingConcepts.shows("https://Outlook.Office.com/mail/0/", hostOf: outlook))
        // A sign-in page names Outlook further on in its address.
        XCTAssertFalse(MeetingConcepts.shows("login.microsoftonline.com/common/oauth2/authorize?redirect_uri=https%3A%2F%2Foutlook.office.com%2F", hostOf: outlook))
        XCTAssertFalse(MeetingConcepts.shows("outlook.office.com.voorbeeld.example/mail", hostOf: outlook))
        XCTAssertFalse(MeetingConcepts.shows("", hostOf: outlook))
        let trial = try XCTUnwrap(URL(string: "http://127.0.0.1:8765/compose"))
        XCTAssertTrue(MeetingConcepts.shows("127.0.0.1:8765/leeg/compose", hostOf: trial))
        XCTAssertFalse(MeetingConcepts.shows("localhost:8765/signin", hostOf: trial))
    }

    func testDraftsWaitOutsideTheListAndGoWithTheirRecording() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-live-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        var store = MeetingActionStore(storageURL: file)
        let mail = MeetingProposal(recordID: "r", change: .mail(to: "Sam", subject: "s", body: "b"), quote: "q")
        // A meeting in no list makes its own list of what was found. The mail is no item of it and keeps waiting.
        store.receive([add("Offerte opvragen", owner: "Piet"), mail], for: "r", recordTitle: "Bouwteam")
        XCTAssertEqual(store.series.first?.items.map(\.text), ["Offerte opvragen"])
        XCTAssertEqual(store.proposals(for: "r").filter { $0.decision == .pending }.map(\.id), [mail.id])
        store.accept(mail.id, recordTitle: nil)
        XCTAssertEqual(store.proposals(for: "r").first { $0.id == mail.id }?.decision, .pending)

        // An address the user fills in stays with the list. What stands in Outlook stays with the recording.
        store.setAddress(" Sam@voorbeeld.example ", for: "Sam", recordID: "r")
        // More than one plain address is not kept: it would add a receiver or a field to the message.
        store.setAddress("kim@voorbeeld.example?cc=x@elders.example", for: "Kim", recordID: "r")
        store.updateDrafts(of: "r") { $0.placed["to:sam"] = "tekst" }
        store = MeetingActionStore(storageURL: file)
        XCTAssertEqual(store.drafts["r"]?.chosen, ["sam": "sam@voorbeeld.example"])
        XCTAssertEqual(store.seriesContaining(recordID: "r")?.addresses, ["sam": "sam@voorbeeld.example"])
        // Taking it away takes it from the meeting and from the list.
        store.setAddress("", for: "Sam", recordID: "r")
        XCTAssertEqual(store.drafts["r"]?.chosen, [:])
        XCTAssertEqual(store.seriesContaining(recordID: "r")?.addresses, [:])
        store.setAddress("sam@voorbeeld.example", for: "Sam", recordID: "r")
        XCTAssertEqual(store.drafts["r"]?.placed, ["to:sam": "tekst"])

        // A draft the user removed does not come back when the meeting is checked again. Another day does.
        let next = MeetingProposal(recordID: "r", change: .followUp(day: "2027-01-14", time: "10:00"), quote: "q")
        store.receive([next, mail], for: "r", recordTitle: "Bouwteam")
        store.proposals(for: "r").filter(\.isDraft).forEach { store.reject($0.id) }
        store.receive([MeetingProposal(recordID: "r", change: .mail(to: "sam", subject: "s2", body: "b2"), quote: "q"),
                       MeetingProposal(recordID: "r", change: .followUp(day: "2027-01-14", time: nil), quote: "q"),
                       MeetingProposal(recordID: "r", change: .followUp(day: "2027-01-21", time: nil), quote: "q")], for: "r", recordTitle: "Bouwteam")
        XCTAssertEqual(store.proposals(for: "r").filter { $0.decision == .pending }.map(\.change), [.followUp(day: "2027-01-21", time: nil)])

        store.removeRecord("r")
        XCTAssertTrue(store.proposals(for: "r").isEmpty)
        XCTAssertNil(store.drafts["r"])
        XCTAssertEqual(store.series.first?.recordIDs, [])
        // The list keeps what the user accepted, and the address.
        XCTAssertEqual(store.series.first?.items.count, 1)
        XCTAssertEqual(store.series.first?.addresses, ["sam": "sam@voorbeeld.example"])
    }
}
