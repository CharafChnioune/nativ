import XCTest

@MainActor
final class StudioBudgetTests: XCTestCase {
    private func fixture(simulated: Bool = true) -> (StudioStore, StudioRun, StudioNode) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let store = StudioStore(url: directory.appendingPathComponent("studio.json"))
        let node = StudioNode(kind: .tool, title: "Test", prompt: "Lees", x: 0, y: 0, tool: "read_file",
                              target: StudioSync.nodeID, fixture: "resultaat")
        var team = StudioTeam(title: "Budget", input: "Lees", graph: StudioGraph(nodes: [node]))
        team.policy.tools[node.tool] = StudioRule(access: .automatic)
        store.library.teams = [team]
        var run = StudioRun(team: team.id, version: StudioVersion(graph: team.graph, reason: "Test"),
                            input: team.input, host: StudioSync.nodeID, simulated: simulated)
        run.budget = StudioBudget()
        return (store, run, node)
    }

    func testPauseAtStepLimitAndExplicitExtensionAfterRelaunch() async throws {
        let (store, original, node) = fixture()
        var run = original
        let limit = StudioBudget().maxSteps
        run.budget?.steps = limit
        run.budget?.repairs = 2
        store.library.runs = [run]
        store.resume(run.id)
        await store.jobs[run.id]?.value
        let paused = try XCTUnwrap(store.run(run.id))
        XCTAssertEqual(paused.phase, .paused)
        XCTAssertEqual(paused.budget?.stopped, .steps)
        XCTAssertTrue(paused.steps.isEmpty)

        let restored = StudioStore(url: store.url)
        restored.resume(run.id)
        XCTAssertNil(restored.jobs[run.id])
        restored.extendBudget(run.id)
        await restored.jobs[run.id]?.value
        let done = try XCTUnwrap(restored.run(run.id))
        XCTAssertEqual(done.phase, .done)
        XCTAssertEqual(done.steps[node.id]?.output, node.fixture)
        XCTAssertEqual(done.budget?.steps, limit + 1)
        XCTAssertEqual(done.budget?.repairs, 2)
        XCTAssertEqual(done.budget?.tools, 0)
        XCTAssertFalse(done.budget?.canExtend ?? true)
    }

    func testRepairCeilingPreservesFailureAndRetryConsumesOneRepair() async throws {
        let (store, original, node) = fixture()
        var run = original
        run.phase = .failed
        let limit = StudioBudget().maxRepairs
        run.budget?.repairs = limit
        let previous = StudioStep(phase: .failed, output: "laatste fout", evidence: ["bewijs"])
        run.steps[node.id] = previous
        store.library.runs = [run]
        store.resume(run.id)
        await store.jobs[run.id]?.value
        XCTAssertEqual(store.run(run.id)?.phase, .paused)
        XCTAssertEqual(store.run(run.id)?.steps[node.id], previous)
        XCTAssertEqual(store.run(run.id)?.budget?.stopped, .repairs)
        store.extendBudget(run.id)
        await store.jobs[run.id]?.value
        XCTAssertEqual(store.run(run.id)?.budget?.repairs, limit + 1)
        XCTAssertEqual(store.run(run.id)?.steps[node.id]?.evidence, previous.evidence)
    }

    func testToolAndNodeLimitsPrecedeAnyModelCall() async throws {
        let (store, original, node) = fixture(simulated: false)
        for reason in [StudioBudgetStop.tools, .attempts] {
            var run = original
            run.id = UUID()
            run.phase = .failed
            if reason == .tools { run.budget?.tools = StudioBudget().maxTools }
            let previous = StudioStep(phase: .failed, output: "fout", attempts: reason == .attempts ? 3 : 1)
            run.steps[node.id] = previous
            store.library.runs = [run]
            store.resume(run.id)
            await store.jobs[run.id]?.value
            XCTAssertEqual(store.run(run.id)?.phase, .paused)
            XCTAssertEqual(store.run(run.id)?.budget?.stopped, reason)
            XCTAssertEqual(store.run(run.id)?.budget?.steps, 0)
            XCTAssertEqual(store.run(run.id)?.steps[node.id], previous)
        }
    }

    func testSameCanonicalActionNeedsApprovalEvenAcrossNodesAndRelaunch() async throws {
        let (store, original, node) = fixture(simulated: false)
        var run = original
        var other = node
        other.id = UUID()
        let key = StudioBudget.action(other, #"{"path":"map/a","length":2}"#)
        let args = #" { "length": 2, "path": "map\/a" } "#
        XCTAssertEqual(StudioBudget.action(node, args), key)
        other.target += "-air"
        XCTAssertNotEqual(StudioBudget.action(other, args), key)
        try run.budget?.chargeTool(attempts: 0, action: key)
        run.phase = .waiting
        run.steps[node.id] = StudioStep(phase: .waiting, input: run.input, arguments: args)
        store.library.runs = [run]
        XCTAssertTrue(store.save())
        let restored = StudioStore(url: store.url)
        for _ in 0..<2 {
            restored.resume(run.id)
            await restored.jobs[run.id]?.value
            let waiting = try XCTUnwrap(restored.run(run.id))
            XCTAssertEqual(waiting.phase, .waiting)
            XCTAssertEqual(waiting.steps[node.id]?.access, .ask)
            XCTAssertEqual(waiting.budget?.tools, 1)
            XCTAssertEqual(waiting.budget?.steps, 0)
        }
        restored.update(run.id) { $0.budget?.failedActions[key] = node.tool }
        restored.resume(run.id)
        await restored.jobs[run.id]?.value
        XCTAssertEqual(restored.run(run.id)?.budget?.stopped, .repeated)
        XCTAssertEqual(restored.run(run.id)?.steps[node.id]?.arguments, args)
        XCTAssertEqual(restored.run(run.id)?.budget?.tools, 1)
    }

    func testActiveTimeCrashRecoveryAndDeadlinePreserveUncertainty() async throws {
        let (store, original, node) = fixture(simulated: false)
        var run = original
        run.phase = .running
        run.budget?.seconds = 14
        run.budget?.steps = 3
        run.updated = Date().addingTimeInterval(-5)
        store.library.runs = [run]
        store.update(run.id) { _ in }
        let before = try XCTUnwrap(store.run(run.id)?.budget)
        XCTAssertGreaterThanOrEqual(before.seconds, 19)
        let restored = StudioStore(url: store.url)
        XCTAssertEqual(restored.run(run.id)?.phase, .paused)
        XCTAssertEqual(restored.run(run.id)?.budget, before)
        restored.update(run.id) {
            $0.phase = .running
            $0.budget?.seconds = before.maxSeconds - 0.02
            $0.steps[node.id] = StudioStep(phase: .running, dispatched: true)
        }
        let active = try XCTUnwrap(restored.run(run.id)?.budget)
        await restored.watchBudget(run.id, budget: active)
        let stopped = try XCTUnwrap(restored.run(run.id))
        XCTAssertEqual(stopped.budget?.stopped, .time)
        XCTAssertEqual(stopped.phase, .uncertain)
        XCTAssertEqual(stopped.steps[node.id]?.phase, .uncertain)
        restored.extendBudget(run.id)
        XCTAssertNil(restored.jobs[run.id])
    }

    func testLegacyAttemptsAndConfirmedDiagnosticsSurviveMigration() throws {
        let (_, original, node) = fixture(simulated: false)
        var run = original
        run.budget = nil
        run.steps[node.id] = StudioStep(phase: .failed, output: "fout", arguments: "{}", attempts: 2)
        let prior = try JSONDecoder().decode(StudioRun.self, from: JSONEncoder().encode(run))
        var recovered = StudioBudget.recovered(prior)
        XCTAssertEqual(recovered.repairs, 1)
        XCTAssertEqual(recovered.steps, 2)
        XCTAssertEqual(recovered.tools, 2)
        XCTAssertThrowsError(try recovered.chargeTool(attempts: 2, action: StudioBudget.action(node, "{ }")))
        XCTAssertEqual(recovered.tools, 2)
    }

    func testVerifiedFileEditOnlyUnlocksTheTerminalRecheck() throws {
        var budget = StudioBudget()
        budget.failedActions = ["test": "terminal", "bericht": "mail"]
        XCTAssertThrowsError(try budget.chargeTool(attempts: 1, action: "test"))
        budget.recordVerifiedEdit()
        try budget.chargeTool(attempts: 1, action: "test")
        XCTAssertThrowsError(try budget.chargeTool(attempts: 1, action: "bericht"))
        XCTAssertEqual(budget.tools, 1)
    }
}
