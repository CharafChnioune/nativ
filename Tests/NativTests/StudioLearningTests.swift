import XCTest

@MainActor
final class StudioLearningTests: XCTestCase {
    private func local(_ team: StudioTeam) -> StudioStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let store = StudioStore(url: root.appendingPathComponent("studio.json"))
        store.library.teams = [team]
        store.selected = team.id
        return store
    }

    private let split = """
    {"steps":[
      {"existing":0,"kind":"agent","title":"Brononderzoeker","prompt":"Lees de broncodes.","after":[]},
      {"kind":"condition","title":"Controle","prompt":"Is de bron bekend?","after":[0]},
      {"kind":"agent","title":"Controleur","prompt":"Tel onafhankelijke bronnen.","yesAfter":[1],"model":"mlx-test"},
      {"kind":"task","title":"Uitval","prompt":"Meld een onbekende bron.","noAfter":[1]},
      {"kind":"agent","title":"Redactie","prompt":"Geef het resultaat.","after":[2,3]}
    ]}
    """

    func testRehearsalFollowsBothBranchesAndExcludesMemoryInEveryManagerMode() async throws {
        for mode in StudioMode.allCases {
            var team = StudioTemplate.learning.make(host: "host")
            team.graph.mode = mode
            let graph = try StudioLearningPlan.decode(split).graph(for: team, models: ["mlx-test"], tools: [], host: "host")
            XCTAssertEqual(graph.mode, mode)
            XCTAssertTrue(graph.nodes.dropFirst().allSatisfy { !$0.readsMemory })
            XCTAssertEqual(graph.nodes[2].model, "mlx-test")
            let store = local(team)
            store.library.memory = [.init(team: team.id, project: "", scope: .personal, text: "Privé-geheim", source: "Test")]
            for yes in [true, false] {
                let trace = try await store.replayLearning(graph, team: team, input: "Proef", role: { node, context in
                    XCTAssertFalse(context.contains("Privé-geheim"))
                    if node.title == "AI-manager" {
                        return #"{"assignments":[{"step":0,"task":"Controleer de codes."}]}"#
                    }
                    if node.title == "Redactie" {
                        XCTAssertTrue(context.contains(yes ? "Positieve tak" : "Negatieve tak"))
                        XCTAssertFalse(context.contains(yes ? "Negatieve tak" : "Positieve tak"))
                        return "Klaar"
                    }
                    if node.title == "Controleur" { return "Positieve tak" }
                    if node.title == "Uitval" { return "Negatieve tak" }
                    return "Invoer"
                }, decide: { _, _ in yes ? "ja" : "nee" })
                XCTAssertEqual(trace.output, "Klaar")
                XCTAssertEqual(trace.branches[graph.nodes[1].id], yes)
                XCTAssertFalse(trace.reached.contains(graph.nodes[yes ? 3 : 2].id))
            }
        }
    }

    func testSourceIDsAndCountsAreCheckedAfterReadback() throws {
        var team = StudioTemplate.learning.make(host: "host")
        team.addSourceTests()
        team.addSourceTests()
        XCTAssertEqual(team.tests.count, 5)
        XCTAssertEqual(team.tests.compactMap { $0.sourceCheck?.sources.count }, [1, 2, 1, 0, 2])
        XCTAssertEqual(team.tests.filter(\.holdout).count, 4)
        XCTAssertNoThrow(try team.validateLearningTests())
        let version = UUID()
        func check(_ outputs: [String], for id: UUID) throws -> Int {
            let envelope = StudioLearningFileTrial.Output(version: version, results: outputs)
            let data = try JSONEncoder().encode(envelope)
            return try StudioLearningFileTrial.verify(String(decoding: data, as: UTF8.self), version: id, cases: team.tests)
        }
        var outputs = team.tests.map(\.expected)
        XCTAssertEqual(try check(outputs, for: version), 5)
        XCTAssertThrowsError(try check(outputs, for: UUID()))
        XCTAssertThrowsError(try check(Array(outputs.dropLast()), for: version))
        outputs[0] = #"{"count":1,"sources":["Verzonnen"],"status":"ok"}"#
        outputs[1] = #"{"count":2,"sources":["L-12","L-12"],"status":"ok"}"#
        outputs[3] = #"{"count":0,"sources":[],"status":"ok"}"#
        outputs[4] = #"{"count":1,"sources":["Z-20","Z-21"],"status":"strijdig"}"#
        XCTAssertEqual(try check(outputs, for: version), 1)
    }

    func testUntrustedPlanCannotChangeTestsTargetsPermissionsFixturesOrControls() throws {
        var team = StudioTemplate.learning.make(host: "host")
        for key in ["target", "fixture", "tests", "holdout", "policy", "readsMemory"] {
            let payload = "{\"steps\":[{\"title\":\"A\",\"prompt\":\"B\",\"\(key)\":\"eigen\"}]}"
            XCTAssertThrowsError(try StudioLearningPlan.decode(payload))
        }
        let plan = try StudioLearningPlan.decode(split)
        XCTAssertThrowsError(try plan.graph(for: team, models: [], tools: [], host: "host"))
        team.learningControls = [team.graph.nodes[0].id]
        XCTAssertThrowsError(try plan.graph(for: team, models: ["mlx-test"], tools: [], host: "host"))
        team.learningControls = nil
        team.tests[1].input = team.tests[0].input.uppercased()
        XCTAssertThrowsError(try team.validateLearningTests())
        let renamed = try StudioLearningPlan.decode(#"{"steps":[{"existing":0,"title":"Nieuw","prompt":"Nieuwe rol"}]}"#)
            .graph(for: team, models: [], tools: [], host: "host")
        XCTAssertNotEqual(renamed.nodes.first?.id, team.graph.nodes.first?.id)
        XCTAssertFalse(renamed.nodes[0].readsMemory)
    }

    func testNewToolRequiresAnIndependentFixtureAndChecksTheProposedArguments() async throws {
        var team = StudioTemplate.learning.make(host: "host")
        let plan = try StudioLearningPlan.decode("""
        {"steps":[{"kind":"tool","title":"Test","prompt":"Lees","tool":"read_file","after":[]},
                  {"existing":0,"title":"Brononderzoeker","prompt":"Tel","after":[0]}]}
        """)
        XCTAssertThrowsError(try plan.graph(for: team, models: [], tools: ["read_file"], host: "host"))
        team.learningFixtures = [.init(tool: "read_file", request: #"{"path":"test.txt"}"#, response: "Gecontroleerde bron")]
        let graph = try plan.graph(for: team, models: [], tools: ["read_file"], host: "host")
        let store = local(team)
        let trace = try await store.replayLearning(graph, team: team, input: "test", role: { _, value in value },
                                                  request: { _, _ in #"{"path":"test.txt"}"# })
        XCTAssertTrue(trace.output.contains("Gecontroleerde bron"))
        XCTAssertEqual(trace.actions, [graph.nodes[0].id])
        let bad = try await store.replayLearning(graph, team: team, input: "test", role: { _, value in value },
                                                request: { _, _ in #"{"path":"other.txt"}"# })
        XCTAssertNotNil(bad.failure)
        team.policy.tools["read_file"] = StudioRule(access: .deny)
        XCTAssertThrowsError(try plan.graph(for: team, models: [], tools: ["read_file"], host: "host"))
    }

    func testExtraRoleCannotRelayMemoryOrAnotherToolsDataToANewAction() throws {
        var team = StudioTemplate.learning.make(host: "host")
        team.learningFixtures = [.init(tool: "write_file", request: #"{"path":"probe.txt","content":"safe"}"#, response: "ok")]
        let plan = try StudioLearningPlan.decode("""
        {"steps":[
          {"existing":0,"title":"Brononderzoeker","prompt":"Lees"},
          {"title":"Redactie","prompt":"Orden","after":[0]},
          {"kind":"tool","title":"Bewaren","prompt":"Bewaar","tool":"write_file","after":[1]}
        ]}
        """)
        XCTAssertThrowsError(try plan.graph(for: team, models: [], tools: ["write_file"], host: "host"))
        team.graph.nodes[0].readsMemory = false
        let candidate = try plan.graph(for: team, models: [], tools: ["write_file"], host: "host")
        XCTAssertFalse(candidate.nodes[2].readsMemory)
        let source = StudioNode(kind: .tool, title: "Invoer", prompt: "Lees", x: 0, y: 0,
                                tool: "read_file", target: "host", fixture: "Bron", readsMemory: false)
        let edge = StudioEdge(from: source.id, to: team.graph.nodes[0].id)
        team.graph.nodes.append(source)
        team.graph.edges.append(edge)
        var rerouted = candidate
        rerouted.nodes.append(source)
        rerouted.edges.append(edge)
        XCTAssertThrowsError(try StudioLearningPlan.validate(rerouted, team: team)) { error in
            XCTAssertTrue(error.localizedDescription.contains("extra gegevens"))
        }
    }

    func testFileProofPreflightRequiresBothToolsAndCurrentAccessBeforeWriting() throws {
        var team = StudioTemplate.learning.make(host: "host")
        team.addSourceTests()
        try team.publish("A")
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let proof = try StudioLearningFileTrial(owner: team.id, revision: team.revision, version: XCTUnwrap(team.active),
                                                key: "test", root: root, cases: team.tests)
        let both: Set<String> = ["read_file", "write_file"]
        XCTAssertNoThrow(try proof.preflight(team, host: "host", tools: both))
        for tool in both {
            XCTAssertThrowsError(try proof.preflight(team, host: "host", tools: [tool]))
            team.policy.tools[tool] = StudioRule(access: .deny)
            XCTAssertThrowsError(try proof.preflight(team, host: "host", tools: both))
            team.policy.tools.removeValue(forKey: tool)
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        let destination = root.appendingPathComponent("eigen.txt")
        try Data("eigen".utf8).write(to: destination)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent(proof.inputName),
                                                   withDestinationURL: destination)
        XCTAssertThrowsError(try proof.preflight(team, host: "host", tools: both))
        XCTAssertEqual(try Data(contentsOf: destination), Data("eigen".utf8))
    }

    func testUnobservedBranchAndVariableBaselineBlockAutomaticPublication() throws {
        let team = StudioTemplate.learning.make(host: "host")
        let candidate = try StudioLearningPlan.decode(split).graph(for: team, models: ["mlx-test"], tools: [], host: "host")
        let a = team.tests.map { _ in StudioLearningTrace(output: "-", reached: team.graph.nodes.map(\.id)) }
        let condition = candidate.nodes[1].id
        var b = team.tests.map { StudioLearningTrace(output: $0.expected, reached: candidate.nodes.map(\.id), branches: [condition: true]) }
        func compare(_ before: [[StudioLearningTrace]], _ after: [[StudioLearningTrace]]) throws -> StudioLearningEvidence {
            try StudioLearningEvidence.compare(team: team, candidate: candidate, baselineKey: "test", before: before, after: after)
        }
        XCTAssertEqual(try compare([a], [b]).verdict, .rejected)
        b[1].branches[condition] = false
        XCTAssertEqual(try compare([a], [b]).verdict, .improved)
        var variable = a
        variable[1] = .init(output: team.tests[1].expected, reached: team.graph.nodes.map(\.id))
        XCTAssertEqual(try compare([a, variable], [b, b]).verdict, .uncertain)
    }

    func testFullWorkflowEvidenceSurvivesRestartAndRevocationBlocksAcceptance() async throws {
        var team = StudioTemplate.learning.make(host: StudioSync.nodeID)
        try team.publish("Origineel")
        let store = local(team)
        let plan = """
        {"steps":[{"existing":0,"title":"Brononderzoeker","prompt":"Verzamel broncodes"},
                  {"kind":"agent","title":"Controleur","prompt":"Tel onafhankelijke bronnen","after":[0]}]}
        """
        store.improve(evaluateCase: { graph, input in
            let test = try XCTUnwrap(team.tests.first { $0.input == input })
            return graph.nodes.count == 1 ? "-" : test.expected
        }, suggest: { examples in
            for sample in team.tests { XCTAssertEqual(examples.contains(sample.input), !sample.holdout) }
            return plan
        })
        for _ in 0..<120 where store.preparing { try await Task.sleep(for: .milliseconds(10)) }
        let restarted = StudioStore(url: store.url)
        restarted.selected = team.id
        let proposal = try XCTUnwrap(restarted.proposal)
        XCTAssertEqual(proposal.graph.nodes.count, 2)
        XCTAssertEqual(restarted.selectedTeam?.learningEvidence?.planningCases, [team.tests[0].id])
        restarted.library.teams[0].policy.team = .deny
        restarted.applyProposal()
        XCTAssertFalse(restarted.message.isEmpty)
        XCTAssertEqual(restarted.selectedTeam?.active, team.active)
        store.applyProposal()
        XCTAssertEqual(store.selectedTeam?.active?.graph, proposal.graph)
        store.change { $0.policy.team = .deny }
        store.restoreLearningVersion(try XCTUnwrap(team.active?.id))
        XCTAssertEqual(store.selectedTeam?.active?.graph, team.graph)
        XCTAssertEqual(store.selectedTeam?.policy.team, .deny)
    }

    func testFailureCaptureSkipsSimulationUncertaintyAndOffMode() throws {
        var team = StudioTemplate.summary.make(host: StudioSync.nodeID)
        team.learnAfterFailure = true
        try team.publish("Origineel")
        let store = local(team)
        let current = StudioRun(team: team.id, version: try XCTUnwrap(team.active), input: "Contact test@example.org",
                                host: StudioSync.nodeID, simulated: true, phase: .failed, detail: "token=abc")
        store.library.runs = [current]
        store.learnAfterExecution(current.id)
        XCTAssertNil(store.selectedTeam?.learningIncident)
        store.library.runs[0].simulated = false
        store.library.runs[0].phase = .uncertain
        store.learnAfterExecution(current.id)
        XCTAssertNil(store.selectedTeam?.learningIncident)
        store.library.runs[0].phase = .failed
        store.library.teams[0].learning = .off
        store.learnAfterExecution(current.id)
        XCTAssertNil(store.selectedTeam?.learningIncident)
        store.library.teams[0].learning = .review
        store.learnAfterExecution(current.id)
        let incident = try XCTUnwrap(store.selectedTeam?.learningIncident)
        XCTAssertFalse(incident.input.contains("example.org"))
        XCTAssertFalse(incident.problem.contains("abc"))
        XCTAssertFalse(store.preparing)
    }
}

extension StudioLearningTests {
    func testSourceReviewerUsesTheResearchersModelAndOnlyTrainingTraces() throws {
        var team = StudioTemplate.learning.make(host: "air")
        team.graph.nodes[0].model = "mlx-model-on-pro"
        team.addSourceTests()
        let traces = team.tests.map {
            StudioLearningTrace(output: $0.holdout ? "Afgeschermde uitkomst" : "Oefenuitkomst", reached: [])
        }
        XCTAssertThrowsError(try team.learningExamples(from: Array(traces.dropFirst())))
        let examples = try team.learningExamples(from: traces)
        let request = try team.learningRequest(examples: examples, models: ["ander-model"], tools: [])
        XCTAssertEqual(request.modelID, "mlx-model-on-pro")
        XCTAssertTrue(request.prompt.contains("Oefenuitkomst"))
        XCTAssertFalse(request.prompt.contains("Afgeschermde uitkomst"))
        for test in team.tests where test.holdout {
            XCTAssertFalse(request.prompt.contains(test.input))
            XCTAssertFalse(request.prompt.contains(test.expected))
        }
        team.graph.nodes[0].model = ""
        XCTAssertEqual(try team.learningRequest(examples: examples, models: [], tools: []).modelID, "")
    }

    func testConditionalReviewerSeesOnlyLiveInputAndIsExercisedInBothDirections() async throws {
        var team = StudioTemplate.learning.make(host: StudioSync.nodeID)
        team.addSourceTests()
        let examples = team.tests.filter { !$0.holdout }.map(\.input).joined(separator: "\n")
        let instruction = StudioLearningPlan.reviewerPrompt(examples: examples)
        for hidden in team.tests.filter(\.holdout) {
            XCTAssertFalse(instruction.contains(hidden.input))
            XCTAssertFalse(instruction.contains(hidden.expected))
        }
        let answer = #"{"sourceReview":{"rule":"unknownOrMissing","title":"Controleur","prompt":"Controleer elke bron."}}"#
        let candidate = try StudioLearningPlan.decode(answer).graph(for: team, models: [], tools: [], host: StudioSync.nodeID)
        let store = local(team)
        var calls = 0
        let question = "Beide nieuwsbrieven verwijzen naar notitie AZ-678."
        let previous = #"{"count":1,"sources":["AZ-678"],"status":"ok"}"#
        for first in [previous, #"{"count":0,"sources":[],"status":"onbekend","private":"Eigen notitie"}"#] {
            let evidence = try await store.replayLearning(candidate, team: team, input: question, role: { node, context in
                if node.id == team.graph.nodes[0].id { return first }
                calls += 1
                XCTAssertFalse(node.readsMemory)
                XCTAssertEqual(node.title, "Controleur")
                XCTAssertTrue(context.contains("AZ-678"))
                XCTAssertFalse(context.contains("P-31"))
                XCTAssertFalse(context.contains("Eigen notitie"))
                return previous
            })
            XCTAssertEqual(evidence.branches[candidate.nodes[1].id], first != previous)
            XCTAssertEqual(evidence.output, previous)
        }
        XCTAssertEqual(calls, 1)
        let embedded = answer.replacingOccurrences(of: "elke bron", with: "alleen AZ-678")
        XCTAssertThrowsError(try StudioLearningPlan.decode(embedded))
    }
}
