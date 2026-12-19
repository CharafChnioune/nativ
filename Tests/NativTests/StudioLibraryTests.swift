import XCTest

final class StudioLibraryTests: XCTestCase {
    private func copies() -> (StudioLibrary, StudioLibrary) {
        let node = StudioNode(kind: .agent, title: "Onderzoek", prompt: "Vergelijk bronnen.", x: 90, y: 80)
        var team = StudioTeam(title: "Rapport", graph: StudioGraph(nodes: [node]))
        team.schedule.enabled = true
        team.policy.team = .deny
        var pro = StudioLibrary(teams: [team])
        var air = StudioLibrary()
        air.receive(pro.publication, host: "Air")
        pro.receive(air.publication, host: "Pro")
        return (pro, air)
    }

    private func exchange(_ pro: inout StudioLibrary, _ air: inout StudioLibrary) {
        let a = pro.publication
        let b = air.publication
        pro.receive(b, host: "Pro")
        air.receive(a, host: "Air")
    }

    func testIndependentRenameAndMoveConvergeWithoutTransferringPermissions() throws {
        var (pro, air) = copies()
        XCTAssertEqual(pro.teams[0].policy.team, .deny)
        XCTAssertEqual(air.teams[0].policy, StudioPolicy())
        pro.teams[0].graph.nodes[0].title = "Broncontrole"
        pro.teams[0].touch()
        air.teams[0].graph.nodes[0].x = 220
        air.teams[0].touch()
        let latest = air.teams[0].schedule.cursor.addingTimeInterval(86400)
        air.teams[0].schedule.cursor = latest
        exchange(&pro, &air)
        exchange(&pro, &air)
        XCTAssertEqual(pro.teams[0].graph, air.teams[0].graph)
        XCTAssertEqual(pro.teams[0].graph.nodes[0].title, "Broncontrole")
        XCTAssertEqual(pro.teams[0].graph.nodes[0].x, 220)
        XCTAssertEqual(pro.teams[0].policy.team, .deny)
        XCTAssertEqual(air.teams[0].policy, StudioPolicy())
        XCTAssertNil(pro.teams[0].conflict)
        XCTAssertNil(air.teams[0].conflict)
        XCTAssertEqual(pro.teams[0].revision, air.teams[0].revision)
        XCTAssertEqual(pro.teams[0].schedule.cursor, latest)
    }

    func testCompetingEditsPersistAcrossRestartRequireExplicitDecisionAndDoNotReopen() throws {
        for preferIncoming in [true, false] {
            var (pro, air) = copies()
            let id = pro.teams[0].id
            pro.teams[0].input = "Aan ontvanger A"
            pro.teams[0].graph.nodes[0].prompt = "Versie A"
            pro.teams[0].touch()
            air.teams[0].input = "Aan ontvanger B"
            air.teams[0].graph.nodes[0].prompt = "Versie B"
            air.teams[0].schedule.enabled = false
            air.teams[0].touch()
            let stale = air.publication
            exchange(&pro, &air)
            XCTAssertNotNil(pro.teams[0].conflict)
            XCTAssertNotNil(air.teams[0].conflict)
            XCTAssertThrowsError(try pro.teams[0].publish("Automatisch"))
            pro = try JSONDecoder().decode(StudioLibrary.self, from: JSONEncoder().encode(pro))
            XCTAssertEqual(pro.incomingTeam(id)?.input, "Aan ontvanger B")
            XCTAssertNil(pro.publication.incomingTeam(id))
            pro.resolveConflict(teamID: id, preferIncoming: preferIncoming)
            pro.receive(stale, host: "Pro")
            exchange(&pro, &air)
            XCTAssertNil(pro.teams[0].conflict)
            XCTAssertNil(air.teams[0].conflict)
            XCTAssertNil(air.incomingTeam(id))
            XCTAssertEqual(pro.teams[0].graph, air.teams[0].graph)
            XCTAssertEqual(air.teams[0].input, preferIncoming ? "Aan ontvanger B" : "Aan ontvanger A")
            XCTAssertEqual(air.teams[0].schedule.enabled, !preferIncoming)
            XCTAssertEqual(pro.teams[0].policy.team, .deny)
        }
    }

    func testIndependentMemoryCorrectionsAreHiddenUntilDecisionAndDeletionWins() throws {
        let team = StudioTeam(title: "Onderzoek")
        let record = StudioMemory(team: team.id, project: "", scope: .team, text: "bron", source: "Rapport")
        var pro = StudioLibrary(memory: [record])
        var air = pro
        pro.memory[0].text = "bron A"
        pro.memory[0].previous = record.updated
        pro.memory[0].updated = record.updated.addingTimeInterval(1)
        air.memory[0].text = "bron B"
        air.memory[0].previous = record.updated
        air.memory[0].updated = record.updated.addingTimeInterval(2)
        let stale = air.publication
        exchange(&pro, &air)
        let reader = StudioNode(kind: .task, title: "Vergelijk", x: 0, y: 0)
        XCTAssertFalse(pro.memory[0].visible(to: reader, in: team, runID: UUID()))
        XCTAssertEqual(pro.incomingMemory(record.id)?.text, "bron B")
        pro = try JSONDecoder().decode(StudioLibrary.self, from: JSONEncoder().encode(pro))
        pro.resolveMemory(id: record.id, preferIncoming: false)
        exchange(&pro, &air)
        XCTAssertEqual(pro.memory[0], air.memory[0])
        XCTAssertNil(air.memory[0].alternative)
        XCTAssertEqual(air.memory[0].text, "bron A")
        air.memory[0].removed = true
        exchange(&pro, &air)
        pro.receive(stale, host: "Pro")
        XCTAssertTrue(pro.memory[0].removed)
        XCTAssertEqual(pro.publication.memory[0].text, "")
        XCTAssertFalse(pro.memory[0].visible(to: reader, in: team, runID: UUID()))
    }

    func testConcurrentScopeChangesNeverSilentlyMakePrivateKnowledgePublic() {
        let item = StudioMemory(team: UUID(), project: "Nieuws", scope: .team, text: "privé", source: "ik")
        var pro = StudioLibrary(memory: [item])
        var air = pro
        pro.memory[0].scope = .agent
        pro.memory[0].agent = UUID()
        pro.memory[0].previous = item.updated
        pro.memory[0].updated = item.updated.addingTimeInterval(1)
        air.memory[0].scope = .personal
        air.memory[0].previous = item.updated
        air.memory[0].updated = item.updated.addingTimeInterval(2)
        exchange(&pro, &air)
        XCTAssertEqual(pro.memory[0].scope, .agent)
        XCTAssertEqual(pro.incomingMemory(item.id)?.scope, .personal)
        XCTAssertNotNil(pro.memory[0].alternative)
        XCTAssertNotNil(air.memory[0].alternative)
    }

    func testSlotDeduplicationAcrossRebootAndBothHosts() throws {
        let team = UUID()
        let stamp = Date(timeIntervalSince1970: 1_798_765_400)
        let version = StudioVersion(graph: StudioGraph(), reason: "Test")
        var a = StudioRun(team: team, version: version, input: "", host: "Pro", simulated: false, slot: stamp)
        var b = StudioRun(team: team, version: version, input: "", host: "Air", simulated: false, slot: stamp)
        XCTAssertNotEqual(a.id, b.id)
        XCTAssertEqual(a.key, b.key)
        a.phase = .done
        b.phase = .done
        var pro = StudioLibrary(runs: [a])
        var air = StudioLibrary(runs: [b])
        exchange(&pro, &air)
        XCTAssertEqual(pro.runs, air.runs)
        pro = try JSONDecoder().decode(StudioLibrary.self, from: JSONEncoder().encode(pro))
        exchange(&pro, &air)
        XCTAssertEqual(pro.runs.count, 1)
        XCTAssertEqual(air.runs.count, 1)
        XCTAssertEqual(pro.runs[0].phase, .done)
    }

    func testAmbiguousDispatchCannotBeReplacedByAnotherRunOrReopenedByStaleReplica() {
        let team = UUID()
        let step = UUID()
        let version = StudioVersion(graph: StudioGraph(), reason: "Test")
        var run = StudioRun(team: team, version: version, input: "", host: "Pro", simulated: false, slot: .now)
        run.phase = .running
        run.steps[step] = StudioStep(phase: .running, arguments: "ontvanger A", dispatched: true)
        var pro = StudioLibrary()
        pro.receive(StudioLibrary(runs: [run]), host: "Pro")
        XCTAssertEqual(pro.runs[0].phase, .uncertain)
        XCTAssertEqual(pro.runs[0].steps[step]?.phase, .uncertain)
        var duplicate = run
        duplicate.id = UUID()
        duplicate.host = "Air"
        duplicate.phase = .done
        duplicate.steps = [:]
        pro.receive(StudioLibrary(runs: [duplicate]), host: "Pro")
        XCTAssertEqual(pro.runs.count, 1)
        XCTAssertEqual(pro.runs[0].phase, .uncertain)
        var air = pro
        var stale = run
        stale.updated = run.updated.addingTimeInterval(20)
        air.receive(StudioLibrary(runs: [stale]), host: "Air")
        XCTAssertEqual(air.runs[0].phase, .uncertain)
        stale.steps = [:]
        air.receive(StudioLibrary(runs: [stale]), host: "Air")
        XCTAssertEqual(air.runs[0].phase, .uncertain)
        var confirmed = run
        confirmed.updated = run.updated.addingTimeInterval(25)
        confirmed.phase = .done
        confirmed.steps[step]?.phase = .done
        air.receive(StudioLibrary(runs: [confirmed]), host: "Air")
        XCTAssertEqual(air.runs[0].phase, .done)
        XCTAssertEqual(air.runs[0].steps[step]?.phase, .done)
    }
}

extension StudioLibraryTests {
    private func waitingRun() -> (library: StudioLibrary, saved: UUID, air: UUID, final: UUID) {
        let saved = StudioNode(kind: .tool, title: "Bewaar", prompt: "Bewaar het rapport", x: 0, y: 0,
                               tool: "write_file", target: "Pro")
        let air = StudioNode(kind: .tool, title: "Bekijk", prompt: "Lees het rapport", x: 10, y: 0,
                             tool: "read_file", target: "Air")
        let final = StudioNode(kind: .tool, title: "Rond af", prompt: "Bewaar bijlage", x: 20, y: 0,
                               tool: "write_file", target: "Pro")
        let graph = StudioGraph(nodes: [saved, air, final], edges: [
            StudioEdge(from: saved.id, to: air.id), StudioEdge(from: air.id, to: final.id)
        ])
        let team = StudioTeam(title: "Redactie", graph: graph)
        var run = StudioRun(team: team.id, version: StudioVersion(graph: graph, reason: "Test"),
                            input: "Dagrapport", host: "Pro", chat: UUID(), simulated: false)
        run.phase = .waiting
        run.steps[saved.id] = StudioStep(phase: .done, output: "Bewijs", arguments: "rapport.txt", dispatched: true)
        run.steps[air.id] = StudioStep(phase: .waiting, arguments: "Eerder voorstel")
        return (StudioLibrary(teams: [team], runs: [run]), saved.id, air.id, final.id)
    }

    func testUserHandoffPausesOnTargetPreservesReceiptsAndCanReturnDespiteClockSkew() throws {
        let fixture = waitingRun()
        var pro = fixture.library
        let original = pro.runs[0]
        var air = pro
        air.teams[0].policy.team = .deny
        air.runs[0].updated = Date.distantFuture
        // A draft change must not redirect an already running version.
        pro.teams[0].graph.nodes[1].target = "Other Mac"
        try pro.handoff(runID: original.id, nodeID: fixture.air, from: "Pro")
        var offered = try JSONDecoder().decode(StudioLibrary.self, from: JSONEncoder().encode(pro.publication))
        air.receive(offered, host: "Air")
        let moved = air.runs[0]
        XCTAssertEqual(moved.id, original.id)
        XCTAssertEqual(moved.version, original.version)
        XCTAssertEqual(moved.host, "Air")
        XCTAssertEqual(moved.phase, .paused)
        XCTAssertEqual(moved.steps[fixture.saved], original.steps[fixture.saved]?.sharedReceipt)
        XCTAssertNotNil(moved.steps[fixture.saved]?.executedArgumentsDigest)
        XCTAssertNil(moved.steps[fixture.saved]?.arguments)
        XCTAssertNil(moved.steps[fixture.air]?.arguments)
        XCTAssertNil(moved.chat)
        XCTAssertEqual(air.teams[0].policy.team, .deny)
        XCTAssertThrowsError(try pro.handoff(runID: original.id, nodeID: fixture.air, from: "Pro"))

        air.runs[0].steps[fixture.air] = StudioStep(phase: .done, output: "Gelezen", arguments: "A", dispatched: true)
        air.runs[0].steps[fixture.final] = StudioStep(phase: .waiting)
        air.runs[0].phase = .waiting
        air.runs[0].updated = Date.distantPast
        pro.receive(air.publication, host: "Pro")
        XCTAssertEqual(pro.runs[0].steps[fixture.air]?.phase, .done)
        try air.handoff(runID: original.id, nodeID: fixture.final, from: "Air")
        pro.receive(air.publication, host: "Pro")
        XCTAssertEqual(pro.runs[0].host, "Pro")
        XCTAssertEqual(pro.runs[0].handoffs?.count, 2)
        XCTAssertEqual(pro.runs[0].phase, .paused)
        offered.runs[0].updated = .distantFuture
        pro.receive(offered, host: "Pro")
        air.receive(offered, host: "Air")
        XCTAssertEqual(pro.publication.runs, air.publication.runs)
        XCTAssertEqual(pro.runs.first?.steps[fixture.air]?.executedArgumentsDigest,
                       air.runs.first?.steps[fixture.air]?.sharedReceipt.executedArgumentsDigest)
        XCTAssertEqual(air.runs[0].host, "Pro")
    }

    func testTransferRejectsWrongOwnerUncertainDispatchAndMissingTarget() {
        let fixture = waitingRun()
        let id = fixture.library.runs[0].id
        let changes: [(inout StudioRun) -> Void] = [
            { $0.host = "Other" }, { $0.phase = .running }, { $0.phase = .uncertain },
            { $0.phase = .done }, { $0.simulated = true }, { $0.localTakeover = true },
            { $0.version.graph.nodes[1].target = "" }, { $0.version.graph.nodes[1].target = "Pro" },
            { $0.steps[fixture.air]?.dispatched = true }, { $0.steps[fixture.saved]?.phase = .uncertain },
            { $0.steps[fixture.saved]?.phase = .running }, { $0.steps[fixture.saved] = nil }
        ]
        for change in changes {
            var pro = fixture.library
            change(&pro.runs[0])
            let before = pro
            XCTAssertThrowsError(try pro.handoff(runID: id, nodeID: fixture.air, from: "Pro"))
            XCTAssertEqual(pro, before)
        }
    }

    func testInvalidTransferCannotEraseDispatchOrChangeVersionOrBypassLocalOwnership() throws {
        let fixture = waitingRun()
        var pro = fixture.library
        let original = pro
        try pro.handoff(runID: pro.runs[0].id, nodeID: fixture.air, from: "Pro")
        var currentOwner = original
        currentOwner.receive(pro.publication, host: "Pro")
        XCTAssertEqual(currentOwner.runs, original.runs)
        let changes: [(inout StudioRun) -> Void] = [
            { $0.version.graph.nodes[0].title = "Andere taak" },
            { $0.handoffs = nil; $0.handoffRevision = nil },
            { $0.host = "Other" }, { $0.steps[fixture.saved] = nil },
            { $0.steps[fixture.saved]?.dispatched = false },
            { $0.steps[fixture.saved]?.arguments = "Andere ontvanger" }
        ]
        for change in changes {
            var copy = pro.publication
            change(&copy.runs[0])
            var air = original
            air.receive(copy, host: "Air")
            XCTAssertEqual(air.runs, original.runs)
        }
    }

    func testLegacyRecordDefaultsToNoTakeoverAndEnabledFlagSurvivesPersistence() throws {
        var run = waitingRun().library.runs[0]
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let legacy = try decoder.decode(StudioRun.self, from: encoder.encode(run))
        XCTAssertFalse(legacy.localTakeover)
        XCTAssertTrue(legacy.validHandoffs)
        run.localTakeover = true
        XCTAssertTrue(try decoder.decode(StudioRun.self, from: encoder.encode(run)).localTakeover)
    }

    func testInterruptedActionOnReceivingMacStaysUncertainOnBothMacs() throws {
        let fixture = waitingRun()
        var pro = fixture.library
        let id = pro.runs[0].id
        try pro.handoff(runID: id, nodeID: fixture.air, from: "Pro")
        var air = pro.publication
        air.runs[0].phase = .running
        air.runs[0].steps[fixture.air] = StudioStep(phase: .running, arguments: "afspraak", dispatched: true)
        air.runs[0].updated = .distantFuture
        pro.receive(air.publication, host: "Pro")
        XCTAssertEqual(pro.runs[0].phase, .running)
        air.runs[0].interrupted()
        pro.receive(air.publication, host: "Pro")
        XCTAssertEqual(pro.runs[0].phase, .uncertain)
        XCTAssertEqual(pro.runs[0].steps[fixture.air]?.phase, .uncertain)
        XCTAssertThrowsError(try air.handoff(runID: id, nodeID: fixture.final, from: "Air"))
    }
}
