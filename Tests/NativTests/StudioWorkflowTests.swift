import XCTest

final class StudioWorkflowTests: XCTestCase {
    let host = "pro"

    func testCountsInEvidenceAreNotSubstringsOfOtherNumbers() {
        let test = StudioTest(input: "Bronnen?", expected: "1", forbidden: "2")
        XCTAssertTrue(test.passes("1 bron."))
        for invalid in ["10", "11", "21", "1.5", "0,1", "1 of 2"] {
            XCTAssertFalse(test.passes(invalid))
        }
    }

    func testOnlyExplicitShortSimulationsLimitModelResponses() throws {
        let team = StudioTemplate.summary.make(host: host)
        var run = StudioRun(team: team.id, version: .init(graph: team.graph, reason: "Test"),
                            input: "Proef", host: host, simulated: true)
        XCTAssertFalse(run.quick)
        run.shortSimulation = true
        XCTAssertTrue(try JSONDecoder().decode(StudioRun.self, from: JSONEncoder().encode(run)).quick)
        run.simulated = false
        XCTAssertFalse(run.quick)
    }

    @MainActor
    func testOnlyLatestCanPassFailedReadOnlySlot() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = StudioStore(url: dir.appendingPathComponent("studio.json"))
        var team = StudioTemplate.summary.make(host: host)
        try team.publish("Team")
        store.library.teams = [team]
        let previous = StudioRun(team: team.id, version: try XCTUnwrap(team.active), input: "Proef",
                                 host: host, simulated: false, slot: .now, phase: .failed)
        let next = StudioRun(team: team.id, version: previous.version, input: "Proef", host: host,
                             simulated: false, slot: Date().addingTimeInterval(86400))
        store.library.runs = [previous, next]
        XCTAssertTrue(store.canStartSlot(next.id))
        store.library.teams[0].schedule.catchUp = .all
        XCTAssertFalse(store.canStartSlot(next.id))
        store.library.teams[0].schedule.catchUp = .latest
        store.library.runs[0].phase = .waiting
        XCTAssertFalse(store.canStartSlot(next.id))
        store.library.runs[0].phase = .failed
        store.library.runs[0].steps[UUID()] = StudioStep(phase: .uncertain)
        XCTAssertFalse(store.canStartSlot(next.id))
    }

    func testEveryTemplateIsAnEditableAcyclicWorkflow() throws {
        for template in StudioTemplate.allCases where template != .empty {
            let team = template.make(host: host)
            let steps = try team.graph.ordered()
            XCTAssertFalse(steps.isEmpty)
            XCTAssertTrue(steps.filter { $0.kind == .tool }.allSatisfy { !$0.fixture.isEmpty && $0.target == host })
            var imported = try StudioTeam.importing(team.archive)
            XCTAssertNotEqual(team.id, imported.id)
            XCTAssertEqual(team.graph, imported.graph)
            XCTAssertEqual(team.tests, imported.tests)
            try imported.publish("Versie 1")
            imported.graph.nodes[0].title = "Gewijzigd"
            XCTAssertNotEqual(imported.graph, imported.active?.graph)
        }
    }

    func testExportNeverGrantsAccessOrRunsAutomatically() throws {
        var team = StudioTemplate.software.make(host: host)
        team.policy.tools["terminal"] = StudioRule(access: .automatic, folder: "/private/test")
        team.schedule.enabled = true
        let json = try JSONEncoder().encode(team.archive)
        XCTAssertFalse(String(decoding: json, as: UTF8.self).contains("private"))
        let copy = try StudioTeam.importing(JSONDecoder().decode(StudioTeam.Archive.self, from: json))
        XCTAssertEqual(copy.policy.team, .ask)
        XCTAssertFalse(copy.schedule.enabled)
        XCTAssertNil(copy.active)
    }

    func testUnreachableNodesAndCyclesRejected() throws {
        var graph = StudioTemplate.learning.make(host: host).graph
        let next = StudioNode(kind: .task, title: "Test", prompt: "Test", x: 10, y: 0)
        graph.nodes.append(next)
        XCTAssertThrowsError(try graph.ordered())
        let source = graph.nodes[0].id
        graph.edges = [StudioEdge(from: source, to: next.id), StudioEdge(from: next.id, to: source)]
        XCTAssertThrowsError(try graph.ordered())
        graph.edges.removeLast()
        XCTAssertEqual(try graph.ordered().last?.id, next.id)
    }

    func testBranchJoinSkipsInactivePredecessor() {
        var graph = StudioTemplate.research.make(host: host).graph
        graph.nodes[1].kind = .condition
        let ids = graph.nodes.map(\.id)
        graph.edges = [.init(from: ids[0], to: ids[1]), .init(from: ids[1], to: ids[2], branch: true),
                       .init(from: ids[1], to: ids[3], branch: false), .init(from: ids[2], to: ids[4]),
                       .init(from: ids[3], to: ids[4]), .init(from: ids[4], to: ids[5])]
        XCTAssertNoThrow(try graph.ordered())
        var run = StudioRun(team: UUID(), version: .init(graph: graph, reason: ""), input: "Proef",
                            host: host, simulated: true)
        run.steps[ids[1]] = StudioStep(phase: .done, branch: true)
        XCTAssertEqual(run.ready(graph.nodes[3]), .skipped)
        XCTAssertEqual(run.ready(graph.nodes[4]), .waiting)
        run.steps[ids[2]] = StudioStep(phase: .done)
        run.steps[ids[3]] = StudioStep(phase: .skipped)
        XCTAssertEqual(run.ready(graph.nodes[4]), .queued)
    }

    func testProposalKeepsManualMovementAndCannotGrantToolAccess() throws {
        let graph = StudioTemplate.summary.make(host: host).graph
        var moved = graph
        moved.nodes[0].x += 200
        let json = #"{"steps":[{"existing":0,"title":"Redactie","prompt":"Controleer","tool":"terminal","after":[]},{"title":"Toets","prompt":"Beoordeel","after":[0]}]}"#
        let proposal = try StudioDesign.decode(json, original: graph, host: host)
        let result = try moved.merging(proposal, since: graph)
        XCTAssertEqual(result.node(graph.nodes[0].id)?.title, "Redactie")
        XCTAssertEqual(result.node(graph.nodes[0].id)?.tool, "")
        XCTAssertEqual(result.node(graph.nodes[0].id)?.x, moved.nodes[0].x)
        moved.nodes[0].title = "Conflicterend"
        XCTAssertThrowsError(try moved.merging(proposal, since: graph))
    }

    func testPermissionPrecedenceAndTarget() {
        var policy = StudioPolicy()
        let node = StudioNode(kind: .tool, title: "Tool", x: 0, y: 0, tool: "mail", target: host)
        let agent = UUID()
        func access(_ host: String) -> StudioAccess {
            policy.access(node: node, agents: [agent], host: host, arguments: #"{"to":"owner@example.test"}"#)
        }
        XCTAssertEqual(access(host), .ask)
        policy.tools["mail"] = StudioRule(access: .automatic)
        XCTAssertEqual(access(host), .automatic)
        XCTAssertEqual(access("air"), .deny)
        policy.tools["mail"]?.recipient = "other@example.test"
        XCTAssertEqual(access(host), .deny)
        policy.agents[agent] = .deny
        policy.tools["mail"] = StudioRule(access: .automatic)
        XCTAssertEqual(access(host), .deny)
        policy.agents[agent] = .automatic
        policy.team = .deny
        XCTAssertEqual(access(host), .deny)
    }

    func testKnowledgeAndAmbiguousActions() throws {
        let team = StudioTemplate.assistant.make(host: host)
        var run = StudioRun(team: team.id, version: .init(graph: team.graph, reason: "Test"), input: "",
                            host: host, simulated: false)
        let node = team.graph.nodes[0]
        var item = StudioMemory(team: team.id, project: "", run: run.id, agent: node.id, scope: .agent,
                                text: "Alleen hier", source: "Test")
        XCTAssertTrue(item.visible(to: node, in: team, runID: run.id))
        XCTAssertFalse(item.visible(to: team.graph.nodes[1], in: team, runID: run.id))
        item.scope = .run
        XCTAssertFalse(item.visible(to: node, in: team, runID: UUID()))
        item.scope = .personal
        item.removed = true
        XCTAssertFalse(item.visible(to: node, in: team, runID: run.id))
        run.phase = .running
        run.steps[node.id] = StudioStep(phase: .running, dispatched: true)
        run.interrupted()
        let restored = try JSONDecoder().decode(StudioRun.self, from: JSONEncoder().encode(run))
        XCTAssertEqual(restored.phase, .uncertain)
        XCTAssertEqual(restored.steps[node.id]?.phase, .uncertain)
    }

    func testDutchTiming() {
        XCTAssertEqual(StudioTiming.parse("Laat ook de Air testen"), .once)
        XCTAssertEqual(StudioTiming.parse("Test nu en voortaan ook op de Air"), .both)
        XCTAssertEqual(StudioTiming.parse("Laat de Air vanaf de volgende keer meetesten"), .later)
    }
}
