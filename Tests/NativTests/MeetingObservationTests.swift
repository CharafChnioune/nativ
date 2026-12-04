import XCTest

// Small tree-building helpers shared by the tests below.
private func node(_ role: String, label: String? = nil, title: String? = nil, value: String? = nil, id: String? = nil,
                  url: String? = nil, classes: [String]? = [], _ children: [MeetingAXNode] = []) -> MeetingAXNode {
    MeetingAXNode(role: role, title: title, label: label, value: value, id: id, url: url, classes: classes,
                  children: children.isEmpty ? nil : children)
}

private func text(_ value: String) -> MeetingAXNode { node("AXStaticText", value: value) }

private func teamsTile(_ name: String, state: String = "video is on", speaking: Bool = false,
                       role: String = "AXMenuItem") -> MeetingAXNode {
    node(role, label: "\(name), \(state), Context menu is available", [
        text(name),
        node("AXGroup", classes: speaking ? ["ui-box", MeetingParsers.teamsSpeakingClass] : ["ui-box"]),
    ])
}

private func teamsWindow(_ tiles: [MeetingAXNode], extra: [MeetingAXNode] = []) -> MeetingAXNode {
    node("AXWindow", title: "Planning | Microsoft Teams", [
        node("AXToolbar", [node("AXTextField", value: "teams.microsoft.com/v2/")]),
        node("AXWebArea", url: "teams.microsoft.com/v2", [
            node("AXGroup", [node("AXGroup", tiles)] + extra),
            node("AXButton", label: "Leave", id: "hangup-button"),
        ]),
    ])
}

@MainActor
final class MeetingProviderParserTests: XCTestCase {
    // MARK: Microsoft Teams

    func testTeamsTilesGiveTheRosterAndTheSpeakingClassGivesTheSpeaker() {
        let reading = MeetingParsers.teams(teamsWindow([
            teamsTile("Sarah Jansen", speaking: true),
            teamsTile("Jansen, Tom (Extern)", state: "video is off"),
            teamsTile("Mila Koster", role: "AXImage"),
        ]))
        XCTAssertTrue(reading.inMeeting)
        XCTAssertEqual(reading.roster, ["Sarah Jansen", "Jansen, Tom (Extern)", "Mila Koster"])
        XCTAssertEqual(reading.speaking, ["Sarah Jansen"])
        XCTAssertTrue(reading.hasSpeakingMarker)
    }

    func testTeamsParsingDoesNotDependOnTheInterfaceLanguage() {
        let reading = MeetingParsers.teams(teamsWindow([
            teamsTile("Sarah Jansen", state: "video is ingeschakeld", speaking: true),
            teamsTile("Tom de Vries", state: "video is uitgeschakeld"),
        ]))
        XCTAssertEqual(reading.roster, ["Sarah Jansen", "Tom de Vries"])
        XCTAssertEqual(reading.speaking, ["Sarah Jansen"])
    }

    func testTeamsReportsEveryHighlightedTileAndIgnoresTheClassDeeperDown() {
        let nested = node("AXMenuItem", label: "Tom de Vries, video is on", [
            text("Tom de Vries"),
            node("AXGroup", classes: ["ui-box"], [node("AXGroup", classes: [MeetingParsers.teamsSpeakingClass])]),
        ])
        let reading = MeetingParsers.teams(teamsWindow([
            teamsTile("Sarah Jansen", speaking: true), teamsTile("Mila Koster", speaking: true), nested]))
        XCTAssertEqual(reading.speaking, ["Sarah Jansen", "Mila Koster"], "Two at once is for the builder to discard")
    }

    func testTeamsSkipsTheUsersOwnTileAndNeedsClassesForAMarker() {
        let own = node("AXMenuItem", label: "Myself video, video is on", [text("Robin Bakker")])
        let withOwn = MeetingParsers.teams(teamsWindow([own, teamsTile("Sarah Jansen")]))
        XCTAssertEqual(withOwn.roster, ["Sarah Jansen"])

        // A browser that exposes no DOM classes: names are readable, the marker is not.
        let bare = node("AXWindow", [node("AXWebArea", classes: nil, [
            node("AXMenuItem", label: "Sarah Jansen, video is on", classes: nil, [node("AXStaticText", value: "Sarah Jansen", classes: nil)]),
        ])])
        let reading = MeetingParsers.teams(bare)
        XCTAssertEqual(reading.roster, ["Sarah Jansen"])
        XCTAssertFalse(reading.hasSpeakingMarker)
        XCTAssertTrue(reading.speaking.isEmpty)
    }

    func testAPageWithoutACallIsNotAMeeting() {
        let chat = node("AXWindow", [node("AXWebArea", [
            node("AXList", label: "Chat", [node("AXGroup", [text("Sarah Jansen"), text("See you at three")])]),
            node("AXMenuItem", label: "Settings"),
        ])])
        let reading = MeetingParsers.teams(chat)
        XCTAssertFalse(reading.inMeeting)
        XCTAssertTrue(reading.roster.isEmpty)
        XCTAssertTrue(reading.captions.isEmpty, "A chat has the shape of captions but its authors are not speakers")
    }

    // MARK: Captions

    func testCaptionsAreReadFromALabelledRegionInEnglishAndDutch() {
        for label in ["Live Captions", "Liveondertiteling", "Ondertiteling"] {
            let region = node("AXGroup", label: label, [node("AXGroup", [
                node("AXGroup", [text("Sarah Jansen"), text("Welcome everyone,"), text("let us start.")]),
                node("AXGroup", [text("Tom de Vries"), text("Thanks.")]),
            ])])
            let reading = MeetingParsers.teams(teamsWindow([teamsTile("Sarah Jansen")], extra: [region]))
            XCTAssertEqual(reading.captions, [
                .init(name: "Sarah Jansen", text: "Welcome everyone, let us start."),
                .init(name: "Tom de Vries", text: "Thanks."),
            ], label)
        }
    }

    func testCaptionShapesWithAvatarsSingleLinesAndColons() {
        let avatars = node("AXGroup", label: "Captions", [
            node("AXGroup", [node("AXImage", label: "Sarah Jansen"), text("Shall we begin?")]),
            node("AXGroup", [node("AXImage", label: "Tom de Vries"), text("Yes.")]),
        ])
        XCTAssertEqual(MeetingCaptionParser.captions(in: avatars), [
            .init(name: "Sarah Jansen", text: "Shall we begin?"), .init(name: "Tom de Vries", text: "Yes."),
        ])

        let single = node("AXGroup", label: "Captions", [node("AXGroup", [text("Sarah Jansen"), text("Only one line so far")])])
        XCTAssertEqual(MeetingCaptionParser.captions(in: single), [.init(name: "Sarah Jansen", text: "Only one line so far")])

        let colon = node("AXGroup", id: "live-captions", [text("Sarah Jansen: we are almost done")])
        XCTAssertEqual(MeetingCaptionParser.captions(in: colon), [.init(name: "Sarah Jansen", text: "we are almost done")])

        // A caption sentence must not be mistaken for a speaker name.
        let sentences = node("AXGroup", label: "Captions", [node("AXGroup", [text("Is everyone here?"), text("I think so.")])])
        XCTAssertTrue(MeetingCaptionParser.captions(in: sentences).isEmpty)
        XCTAssertNil(MeetingCaptionParser.region(in: node("AXGroup", [node("AXButton", label: "Captions", [text("CC")])])))
    }

    // MARK: Google Meet

    func testMeetGivesNamesAndCaptionsButNoSpeakerUntilItsMarkerIsKnown() {
        let page = node("AXWindow", [node("AXWebArea", url: "meet.google.com", [
            node("AXList", label: "Deelnemers", [
                node("AXGroup", label: "Robin Bakker (jij)"), node("AXGroup", label: "Sarah Jansen"),
            ]),
            node("AXGroup", label: "Ondertiteling", [node("AXGroup", [
                node("AXGroup", [text("Sarah Jansen"), text("Goedemorgen allemaal")]),
                node("AXGroup", [text("Robin Bakker"), text("Hallo")]),
            ])]),
            node("AXButton", label: "Oproep verlaten"),
        ])])
        let reading = MeetingParsers.meet(page)
        XCTAssertTrue(reading.inMeeting)
        XCTAssertEqual(reading.roster, ["Robin Bakker (jij)", "Sarah Jansen"])
        XCTAssertEqual(reading.captions.map(\.name), ["Sarah Jansen", "Robin Bakker"])
        XCTAssertTrue(reading.speaking.isEmpty)
        XCTAssertFalse(reading.hasSpeakingMarker)
        XCTAssertFalse(MeetingParsers.meet(node("AXWindow", [node("AXWebArea", [text("Ready to join?")])])).inMeeting)
    }

    // MARK: Trees

    func testFocusPathLeadsBackToTheParticipantsAndSurvivesARoundTrip() throws {
        let window = teamsWindow([teamsTile("Sarah Jansen"), teamsTile("Tom de Vries", speaking: true)])
        let path = try XCTUnwrap(window.pathToCommonAncestor(of: MeetingProvider.teamsWeb.isFocus))
        let focused = try XCTUnwrap(window.node(at: path))
        XCTAssertEqual(MeetingParsers.teams(focused).roster, ["Sarah Jansen", "Tom de Vries"])
        XCTAssertEqual(MeetingParsers.teams(focused).speaking, ["Tom de Vries"])
        XCTAssertLessThan(focused.count, window.count)
        XCTAssertNil(window.node(at: path + [99]))
        XCTAssertNil(window.pathToCommonAncestor(of: { $0.role == "AXSlider" }))

        // One participant: the parent is read, so someone who joins later is seen.
        let alone = teamsWindow([teamsTile("Sarah Jansen")])
        let parent = try XCTUnwrap(alone.node(at: try XCTUnwrap(alone.pathToCommonAncestor(of: MeetingProvider.teamsWeb.isFocus))))
        XCTAssertEqual(parent.children?.count, 1)
        XCTAssertNotNil(MeetingParsers.teamsTileName(try XCTUnwrap(parent.children?.first)))

        let snapshot = MeetingUISnapshot(bundleID: "com.google.Chrome", host: "teams.microsoft.com", tree: window)
        let decoded = try JSONDecoder().decode(MeetingUISnapshot.self, from: JSONEncoder().encode(snapshot))
        XCTAssertEqual(decoded, snapshot)
        XCTAssertEqual(try JSONDecoder().decode(MeetingUISnapshot.self, from: Data(#"{"tree":{"role":"AXWindow"}}"#.utf8)).tree.role, "AXWindow")
    }

    func testMaskingHidesNamesButKeepsWhatParsersNeed() throws {
        let masked = teamsWindow([teamsTile("Sarah Jansen", speaking: true)]).maskingText()
        let reading = MeetingParsers.teams(masked)
        XCTAssertEqual(reading.roster, ["Xxxxx Xxxxxx"])
        XCTAssertEqual(reading.speaking, ["Xxxxx Xxxxxx"])
        XCTAssertNotNil(masked.first { $0.id == "hangup-button" })
        XCTAssertNil(masked.first { ($0.label ?? $0.value ?? "").contains("Sarah") })
    }
}

@MainActor
final class MeetingEvidenceBuilderTests: XCTestCase {
    private let teams = MeetingFixtures.source()

    private func reading(speaking: [String] = [], roster: [String] = ["Sarah Jansen", "Tom de Vries"],
                         captions: [(String, String)] = [], inMeeting: Bool = true) -> MeetingReading {
        MeetingReading(inMeeting: inMeeting, roster: roster, speaking: speaking,
                       captions: captions.map { .init(name: $0.0, text: $0.1) })
    }

    func testSamplesOfOneSpeakerBecomeOneIntervalOnTheAudioTimeline() {
        var builder = MeetingEvidenceBuilder()
        let source = builder.source(teams)
        // Looks every half second, starting 100 s into the sample clock; the audio began at 90 s.
        for step in 0...10 { builder.add(reading(speaking: ["Sarah Jansen (Guest)"]), source: source, at: 100 + Double(step) * 0.5, period: 0.5) }
        for step in 11...14 { builder.add(reading(speaking: ["Tom de Vries"]), source: source, at: 100 + Double(step) * 0.5, period: 0.5) }
        let evidence = builder.finished(origin: 90, duration: 60)

        XCTAssertEqual(evidence.speaking, [
            .init(name: "Sarah Jansen", start: 10, end: 15.5, source: 0),
            .init(name: "Tom de Vries", start: 15.5, end: 17.5, source: 0),
        ])
        XCTAssertEqual(evidence.coverage, [.init(start: 10, end: 17.5, source: 0)])
        XCTAssertEqual(evidence.roster, ["Sarah Jansen", "Tom de Vries"])
        XCTAssertEqual(evidence.sources, [teams])
        XCTAssertEqual(builder.source(teams), 0, "The same source is not registered twice")
    }

    func testSilenceAmbiguityAndGapsNeverStretchAnInterval() {
        var builder = MeetingEvidenceBuilder()
        let source = builder.source(teams)
        builder.add(reading(speaking: ["Sarah Jansen"]), source: source, at: 0, period: 0.5)
        builder.add(reading(speaking: ["Sarah Jansen"]), source: source, at: 0.5, period: 0.5)
        // Two tiles lit up: says nothing, and does not end what was going on.
        builder.add(reading(speaking: ["Sarah Jansen", "Tom de Vries"]), source: source, at: 1, period: 0.5)
        builder.add(reading(speaking: ["Sarah Jansen"]), source: source, at: 1.5, period: 0.5)
        // Nobody marked: the interval ends.
        builder.add(reading(), source: source, at: 2, period: 0.5)
        builder.add(reading(speaking: ["Sarah Jansen"]), source: source, at: 2.5, period: 0.5)
        // The window could not be read for a while.
        builder.gap(source: source)
        builder.add(reading(speaking: ["Sarah Jansen"]), source: source, at: 20, period: 0.5)
        builder.add(reading(inMeeting: false), source: source, at: 20.5, period: 0.5)
        let evidence = builder.finished(origin: 0, duration: nil)

        XCTAssertEqual(evidence.speaking.map { [$0.start, $0.end] }, [[0, 2], [2.5, 3], [20, 20.5]])
        XCTAssertEqual(evidence.coverage.map { [$0.start, $0.end] }, [[0, 3], [20, 20.5]])
    }

    func testTheUsersOwnNameComesFromItsMarker() {
        var builder = MeetingEvidenceBuilder()
        let source = builder.source(teams)
        builder.add(reading(roster: ["Robin Bakker (jij)", "Sarah Jansen", "+31 6 12345678"]), source: source, at: 1, period: 1)
        let evidence = builder.finished(origin: 0, duration: nil)
        XCTAssertEqual(evidence.selfName, "Robin Bakker")
        XCTAssertEqual(evidence.roster, ["Robin Bakker", "Sarah Jansen"])
    }

    func testGrowingCaptionsAreKeptWithTheirFinalTextAndStaticListsAreNot() {
        var builder = MeetingEvidenceBuilder()
        let source = builder.source(teams)
        let frames: [[(String, String)]] = [
            [("Sarah Jansen", "Welcome")],
            [("Sarah Jansen", "Welcome everyone")],
            [("Sarah Jansen", "Welcome everyone, let us start"), ("Tom de Vries", "Thanks")],
            [("Tom de Vries", "Thanks for having me")],
            [],
        ]
        for (step, captions) in frames.enumerated() {
            builder.add(reading(captions: captions), source: source, at: 10 + Double(step), period: 1)
        }
        let evidence = builder.finished(origin: 0, duration: nil)
        XCTAssertEqual(evidence.captions, [
            .init(name: "Sarah Jansen", text: "Welcome everyone, let us start", start: 10, end: 13, source: 0),
            .init(name: "Tom de Vries", text: "Thanks for having me", start: 12, end: 14, source: 0),
        ])
        XCTAssertEqual(evidence.strippingCaptionText().captions.map(\.text), ["", ""])
        XCTAssertEqual(evidence.strippingCaptionText().captions.map(\.name), ["Sarah Jansen", "Tom de Vries"])

        // A chat panel: the same lines, never changing, then scrolled away.
        var chat = MeetingEvidenceBuilder()
        let chatSource = chat.source(teams)
        for step in 0..<4 {
            chat.add(reading(captions: [("Sarah Jansen", "See you at three"), ("Tom de Vries", "OK")]), source: chatSource, at: Double(step), period: 1)
        }
        chat.add(reading(), source: chatSource, at: 4, period: 1)
        XCTAssertTrue(chat.finished(origin: 0, duration: nil).captions.isEmpty)
    }

    func testEvidenceIsClampedToTheRecordingAndBoundedInSize() {
        var builder = MeetingEvidenceBuilder(limits: .init(intervals: 2))
        let source = builder.source(teams)
        for (index, name) in ["Sarah Jansen", "Tom de Vries", "Sarah Jansen", "Tom de Vries", "Sarah Jansen"].enumerated() {
            builder.add(reading(speaking: [name]), source: source, at: Double(index) * 4, period: 1)
            builder.add(reading(), source: source, at: Double(index) * 4 + 1, period: 1)
        }
        let limited = builder.finished(origin: 0, duration: nil)
        XCTAssertEqual(limited.speaking.count, 2)
        XCTAssertTrue(limited.truncated)

        var early = MeetingEvidenceBuilder()
        let earlySource = early.source(teams)
        // Seen before the audio began and after it ended.
        for time in [5.0, 6, 7, 30, 31, 32, 33] { early.add(reading(speaking: ["Sarah Jansen"]), source: earlySource, at: time, period: 1) }
        early.add(reading(speaking: ["Sarah Jansen"]), source: earlySource, at: .nan, period: 1)
        let clamped = early.finished(origin: 6.5, duration: 25)
        XCTAssertEqual(clamped.speaking.map { [$0.start, $0.end] }, [[0, 1.5], [23.5, 25]])
        XCTAssertFalse(clamped.truncated)
    }
}

@MainActor
final class MeetingLocatorTests: XCTestCase {
    private func candidate(_ bundleID: String, title: String? = nil, address: String? = nil, microphone: Bool = false,
                           frontmost: Bool = false, minimized: Bool = false, processID: Int32 = 1) -> MeetingWindowCandidate {
        MeetingWindowCandidate(processID: processID, bundleID: bundleID, title: title, address: address,
                               usesMicrophone: microphone, isFrontmost: frontmost, isMinimized: minimized)
    }

    func testOnlyBrowsersThatLookLikeAMeetingAreExamined() {
        let idle = candidate("com.google.Chrome", title: "News - Google Chrome")
        let talking = candidate("com.google.Chrome.canary", title: "Untitled", microphone: true)
        let titled = candidate("com.apple.Safari", title: "Planning | Microsoft Teams")
        let teams = candidate("com.microsoft.teams2")
        let other = candidate("com.apple.TextEdit", title: "Zoom notes", microphone: true)
        XCTAssertEqual(MeetingLocator.shortlist([idle, talking, titled, teams, other]), [talking, titled, teams])
    }

    func testWebAddressesMapToProvidersAndLookalikesDoNot() {
        XCTAssertEqual(MeetingHost.site(address: "teams.microsoft.com/v2")?.provider, "teams.web")
        XCTAssertEqual(MeetingHost.site(address: "teams.live.com")?.provider, "teams.web")
        XCTAssertEqual(MeetingHost.site(address: "teams.cloud.microsoft")?.provider, "teams.web")
        XCTAssertEqual(MeetingHost.site(address: "meet.google.com")?.provider, "meet.web")
        XCTAssertEqual(MeetingHost.site(address: "app.zoom.us/wc")?.name, "Zoom")
        XCTAssertNil(MeetingHost.site(address: "zoom.us/pricing"))
        XCTAssertNil(MeetingHost.site(address: "teams.microsoft.com.evil.example"))
        XCTAssertNil(MeetingHost.site(address: "notmeet.google.com"))
        XCTAssertNil(MeetingHost.site(address: "example.com"))
    }

    func testStoredAddressesNeverContainJoinCodesOrQueries() throws {
        let address = { (text: String) in MeetingHost.address(of: try XCTUnwrap(URL(string: text))) }
        XCTAssertEqual(try address("https://meet.google.com/abc-defg-hij?authuser=0"), "meet.google.com")
        XCTAssertEqual(try address("https://app.zoom.us/wc/81234567890/join?pwd=secret"), "app.zoom.us/wc")
        XCTAssertEqual(try address("https://teams.microsoft.com/v2/?meetingjoin=true#/l/meetup-join/19:x"), "teams.microsoft.com")
        XCTAssertEqual(try address("http://localhost:8765/index.html?ui=teams"), "localhost:8765")
        XCTAssertNil(try address("file:///Users/someone/meeting.html"))
    }

    func testTheCallInUseWinsOverAppsThatAreMerelyOpen() {
        let meet = candidate("com.google.Chrome", title: "Meet – Planning - Google Chrome", address: "meet.google.com",
                             microphone: true, processID: 10)
        let teams = candidate("com.microsoft.teams2", frontmost: true, processID: 20)
        XCTAssertEqual(MeetingLocator.choose([teams, meet])?.provider, "meet.web")
        XCTAssertEqual(MeetingLocator.choose([teams, meet])?.appName, "Google Meet")
        XCTAssertEqual(MeetingLocator.choose([teams, meet])?.host, "meet.google.com")
        XCTAssertEqual(MeetingLocator.choose([teams])?.provider, "teams.web")
        XCTAssertEqual(MeetingLocator.choose([teams])?.engine, .electron)
        XCTAssertNil(MeetingLocator.choose([candidate("com.google.Chrome", title: "News", address: "example.com", microphone: true)]))
    }

    func testAnUnreadableBrowserPageFallsBackToItsTitle() {
        let unread = candidate("com.apple.Safari", title: "Weekly sync | Microsoft Teams", microphone: true)
        let target = MeetingLocator.choose([unread])
        XCTAssertEqual(target?.appName, "Microsoft Teams")
        XCTAssertEqual(target?.provider, "generic")
        XCTAssertNil(MeetingLocator.choose([candidate("com.apple.Safari", title: "Weekly sync | Microsoft Teams")]),
                     "Without the microphone a title alone is not a call")
    }

    func testADevelopmentOverrideMapsASimulatedPageToAProvider() {
        let simulator = candidate("com.google.Chrome", title: "Simulator | Microsoft Teams", address: "localhost:8765")
        XCTAssertNil(MeetingLocator.choose([simulator]))
        let target = MeetingLocator.choose([simulator], overrides: "host:localhost:8765=teams.web, host:other=unknown.provider")
        XCTAssertEqual(target?.provider, "teams.web")
        XCTAssertNil(MeetingLocator.choose([simulator], overrides: "host:localhost:9999=teams.web"))
    }

    func testTitlesAreRecognisedAcrossProducts() {
        XCTAssertTrue(MeetingHost.titleSuggestsMeeting("Meet – abc-defg-hij - Google Chrome"))
        XCTAssertTrue(MeetingHost.titleSuggestsMeeting("Zoom Meeting"))
        XCTAssertTrue(MeetingHost.titleSuggestsMeeting("Planning | Microsoft Teams"))
        XCTAssertFalse(MeetingHost.titleSuggestsMeeting("Meetings of the board - Notes"))
        XCTAssertEqual(MeetingHost.app(bundleID: "com.google.Chrome.canary")?.engine, .chromium)
        XCTAssertNil(MeetingHost.app(bundleID: "com.apple.TextEdit"))
    }
}
