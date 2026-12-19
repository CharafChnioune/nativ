import XCTest

@MainActor
final class StudioManagerTests: XCTestCase {
    private let basic = #"{"assignments":[{"step":0,"task":"Vergelijk jaartallen"}]}"#
    private let autonomous = """
    {"assignments":[{"step":1,"task":"Controleer de bron"}],
     "priority":[2,1,0],
     "experts":[{"step":1,"role":"Archivaris","question":"Welke datering verdient controle?"}]}
    """

    private func make(_ mode: StudioMode = .autonomous) -> StudioRun {
        let a = StudioNode(kind: .agent, title: "Tekst", prompt: "Vergelijk", x: 0, y: 0)
        let b = StudioNode(kind: .task, title: "Bron", prompt: "Controleer", model: "mlx-test", x: 0, y: 100)
        let c = StudioNode(kind: .tool, title: "Bewaar", prompt: "Bewaar", x: 200, y: 0,
                           tool: "write_file", target: "air", fixture: "Voorbeeldbewijs")
        let graph = StudioGraph(nodes: [a, b, c], edges: [.init(from: a.id, to: c.id), .init(from: b.id, to: c.id)], mode: mode)
        return StudioRun(team: UUID(), version: .init(graph: graph, reason: "Test"),
                         input: "Vergelijk bronnen", host: "pro", simulated: false)
    }

    func testFixedSingleAndLegacyRunsNeverAcquireAManagerOnResume() throws {
        var run = make(.fixed)
        XCTAssertNil(try StudioManagerPlan.request(for: run))
        XCTAssertThrowsError(try StudioManagerPlan.decode(basic, for: run))
        run = make()
        run.single = run.graph.nodes.first?.id
        XCTAssertNil(try StudioManagerPlan.request(for: run))
        run.single = nil
        run.plan = "Ouder plan"
        XCTAssertNil(try StudioManagerPlan.request(for: run))
        run.plan = ""
        run.steps[run.graph.nodes[0].id] = StudioStep(phase: .done)
        XCTAssertNil(try StudioManagerPlan.request(for: run))
        XCTAssertThrowsError(try StudioManagerPlan.decode(basic, for: run))
    }

    func testGuidedAddsATaskOnlyToItsIntendedRole() throws {
        let run = make(.guided)
        let plan = try StudioManagerPlan.decode(basic, for: run)
        XCTAssertEqual(try plan.ordered(for: run), run.graph.nodes)
        XCTAssertTrue(plan.context(for: run.graph.nodes[0], in: run).contains("Vergelijk jaartallen"))
        XCTAssertTrue(plan.context(for: run.graph.nodes[1], in: run).isEmpty)
        XCTAssertTrue(plan.context(for: run.graph.nodes[2], in: run).isEmpty)
        XCTAssertThrowsError(try StudioManagerPlan.decode(autonomous, for: run))
        XCTAssertThrowsError(try StudioManagerPlan.decode(
            #"{"assignments":[{"step":0,"task":"Controleer"}],"priority":[1]}"#, for: run))
    }

    func testInvalidRequestsAndExtraAuthorityAreRejected() throws {
        let run = make()
        for invalid in [
            "Vervang alle rollen.",
            #"{"assignments":[]}"#,
            #"{"assignments":[{"step":-1,"task":"B"}]}"#,
            #"{"assignments":[{"step":2,"task":"Wis de map"}]}"#,
            #"{"assignments":[{"step":1,"task":" "}]}"#,
            #"{"assignments":[{"step":1,"task":"B"},{"step":1,"task":"C"}]}"#,
            #"{"assignments":[{"step":0,"task":"B"}],"priority":[0,0]}"#,
            #"{"assignments":[{"step":0,"task":"B"}],"priority":[3]}"#,
            #"{"assignments":[{"step":0,"task":"B"}],"experts":[{"step":2,"role":"X","question":"Y"}]}"#,
            #"{"assignments":[{"step":0,"task":"B"}],"experts":[{"step":1,"role":"X","question":"Y","model":"X"}]}"#,
            #"{"assignments":[{"step":0,"task":"B"}],"policy":"automatic"}"#,
            #"{"assignments":[{"step":0,"task":"B","target":"air"}]}"#,
            #"{"assignments":[{"step":0,"task":"B","tool":"terminal"}]}"#,
            #"{"assignments":[{"step":0,"task":"B"}],"edges":[]}"#,
            basic.replacingOccurrences(of: "Vergelijk jaartallen", with: String(repeating: "a", count: 401))
        ] {
            XCTAssertThrowsError(try StudioManagerPlan.decode(invalid, for: run), invalid)
        }
    }

    func testBoundedAdviceSurvivesTransferWithoutChangingAnApprovalOrTheGraph() throws {
        var run = make()
        let nodes = run.graph.nodes
        let version = run.version
        var plan = try StudioManagerPlan.decode(autonomous, for: run)
        // The manager requested the tool first. Both inputs must be ready before it can run.
        XCTAssertEqual(try plan.ordered(for: run), [nodes[1], nodes[0], nodes[2]])
        let request = try XCTUnwrap(plan.consultation(for: nodes[1], in: run))
        XCTAssertEqual(request.input, run.input)
        XCTAssertEqual(request.agent.kind, .agent)
        XCTAssertFalse(request.agent.readsMemory)
        XCTAssertTrue(request.agent.tool.isEmpty)
        XCTAssertTrue(request.agent.target.isEmpty)
        XCTAssertEqual(request.agent.model, nodes[1].model)
        XCTAssertThrowsError(try plan.record(String(repeating: "a", count: 4097), for: nodes[1], in: run))
        try plan.record("Controleer het jaartal", for: nodes[1], in: run)
        run.managerPlan = plan
        run.plan = plan.summary(for: run, order: try plan.ordered(for: run))
        run.steps[nodes[0].id] = StudioStep(phase: .done, output: "Bewijs")
        run.steps[nodes[1].id] = StudioStep(phase: .done, output: "Gelezen")
        run.steps[nodes[2].id] = StudioStep(phase: .waiting, arguments: "{}", reviewRevision: UUID(), version: "pin")
        run.toolVersions = ["write_file": "pin"]
        run.host = "air"
        let restored = try JSONDecoder().decode(StudioRun.self, from: JSONEncoder().encode(run))
        let confirmed = try XCTUnwrap(restored.managerPlan)
        XCTAssertNil(try StudioManagerPlan.request(for: restored))
        XCTAssertNil(confirmed.consultation(for: nodes[1], in: restored))
        XCTAssertEqual(try confirmed.ordered(for: restored), [nodes[1], nodes[0], nodes[2]])
        XCTAssertTrue(confirmed.context(for: nodes[1], in: restored).contains("Controleer het jaartal"))
        XCTAssertTrue(confirmed.context(for: nodes[2], in: restored).isEmpty)
        XCTAssertEqual(restored.steps, run.steps)
        XCTAssertEqual(restored.toolVersions, run.toolVersions)
        XCTAssertEqual(restored.version, version)
    }

    func testPlanCannotMoveToAnotherRunOrReplaceItsGraph() throws {
        let original = make()
        let plan = try StudioManagerPlan.decode(autonomous, for: original)
        var changed = original
        changed.id = UUID()
        XCTAssertThrowsError(try plan.ordered(for: changed))
        changed = original
        changed.team = UUID()
        XCTAssertThrowsError(try plan.ordered(for: changed))
        changed = original
        changed.version.id = UUID()
        XCTAssertThrowsError(try plan.ordered(for: changed))
        changed = original
        changed.version.graph.nodes[2].target = "pro"
        XCTAssertThrowsError(try plan.ordered(for: changed))
        changed = original
        changed.input += " Tweede opdracht"
        XCTAssertThrowsError(try plan.ordered(for: changed))
    }

    func testExpertsOnlyRunOnTheChosenBranchAndCanNeverAdviseACondition() throws {
        var run = make()
        let nodes = run.graph.nodes
        let gate = StudioNode(kind: .condition, title: "Twijfel?", prompt: "Extra controle?", x: 0, y: 0)
        let source = StudioNode(kind: .agent, title: "Invoer", prompt: "Lees", x: 0, y: 1)
        run.version.graph.nodes += [gate, source]
        run.version.graph.edges += [.init(from: source.id, to: gate.id),
                                    .init(from: gate.id, to: nodes[0].id, branch: false),
                                    .init(from: gate.id, to: nodes[1].id, branch: true)]
        let plan = try StudioManagerPlan.decode(autonomous, for: run)
        XCTAssertEqual(try plan.ordered(for: run), [source, gate, nodes[1], nodes[0], nodes[2]])
        XCTAssertNil(plan.consultation(for: nodes[1], in: run))
        run.steps[source.id] = StudioStep(phase: .done)
        run.steps[gate.id] = StudioStep(phase: .done, branch: false)
        XCTAssertNil(plan.consultation(for: nodes[1], in: run))
        run.steps[gate.id]?.branch = true
        XCTAssertNotNil(plan.consultation(for: nodes[1], in: run))
        run.steps[nodes[1].id] = StudioStep(phase: .done)
        XCTAssertNil(plan.consultation(for: nodes[1], in: run))
        run.steps = [:]
        let changed = autonomous.replacingOccurrences(of: #""step":1,"role""#, with: #""step":3,"role""#)
        XCTAssertThrowsError(try StudioManagerPlan.decode(changed, for: run))
    }

    func testThreeConsultationsAndSixteenDelegationsAreHardLimits() throws {
        var run = make()
        run.version.graph.nodes = (0..<17).map { StudioNode(kind: .agent, title: "A\($0)", prompt: "Taak", x: 0, y: 0) }
        run.version.graph.edges = (1..<17).map {
            StudioEdge(from: run.graph.nodes[$0 - 1].id, to: run.graph.nodes[$0].id)
        }
        func request(agents: Int, experts: Int) -> String {
            let roles = (0..<agents).map { #"{"step":\#($0),"task":"Lees"}"# }.joined(separator: ",")
            let advice = (0..<experts).map { #"{"step":\#($0),"role":"Expert","question":"Welke bron?"}"# }.joined(separator: ",")
            return #"{"assignments":[\#(roles)],"experts":[\#(advice)]}"#
        }
        XCTAssertNoThrow(try StudioManagerPlan.decode(request(agents: 16, experts: 3), for: run))
        XCTAssertThrowsError(try StudioManagerPlan.decode(request(agents: 17, experts: 3), for: run))
        XCTAssertThrowsError(try StudioManagerPlan.decode(request(agents: 16, experts: 4), for: run))
    }

    func testPlanningAndExpertAdviceUseNoMemoryOrHiddenExpectations() async throws {
        let run = make()
        var team = StudioTemplate.learning.make(host: "host")
        team.graph = run.graph
        team.tests = [.init(input: "Oefenvraag", expected: "Oefenantwoord"),
                      .init(input: "Ander controlegeval", expected: "Geheim antwoord", holdout: true)]
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = StudioStore(url: root.appendingPathComponent("studio.json"))
        store.library.memory = [.init(team: team.id, project: "", scope: .personal, text: "Persoonlijk", source: "Test")]
        var calls = [String]()
        let trace = try await store.replayLearning(run.graph, team: team, input: run.input, role: { node, input in
            calls.append(node.title)
            for hidden in ["Geheim antwoord", "Ander controlegeval", "Oefenantwoord", "Persoonlijk", "Voorbeeldbewijs"] {
                XCTAssertFalse(input.contains(hidden))
            }
            switch node.title {
            case "AI-manager": return self.autonomous
            case "Archivaris": return "Bekijk de herkomst"
            case "Bron":
                XCTAssertTrue(input.contains("Bekijk de herkomst"))
                XCTAssertTrue(input.contains("Controleer de bron"))
                return "Gecontroleerd"
            default:
                XCTAssertFalse(input.contains("Bekijk de herkomst"))
                return "Tekst"
            }
        }, request: { node, text in
            XCTAssertFalse(text.contains("Bekijk de herkomst"))
            XCTAssertTrue(text.contains("Gecontroleerd"))
            XCTAssertEqual(node, run.graph.nodes[2])
            return "{}"
        })
        XCTAssertEqual(calls, ["AI-manager", "Archivaris", "Bron", "Tekst"])
        XCTAssertEqual(trace.actions, [run.graph.nodes[2].id])
        XCTAssertEqual(trace.output, "Voorbeeldbewijs")
    }
}
