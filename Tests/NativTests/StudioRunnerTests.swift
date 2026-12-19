import NativServerKit
import XCTest

@MainActor
final class StudioRunnerTests: XCTestCase {
    private func local(_ team: StudioTeam) throws -> StudioStore {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let store = StudioStore(url: directory.appendingPathComponent("studio.json"))
        store.library.teams = [team]
        store.selected = team.id
        return store
    }

    private func completed(_ store: StudioStore) async throws -> StudioRun {
        for _ in 0..<120 where !store.jobs.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(store.jobs.isEmpty)
        return try XCTUnwrap(store.current)
    }

    func testToolsInAllFiveScenariosUseFixturesAndIgnoreSharedKnowledge() async throws {
        for template in [StudioTemplate.research, .assistant, .production, .software, .learning] {
            var team = template.make(host: StudioSync.nodeID)
            if !team.graph.nodes.contains(where: { $0.kind == .tool }) {
                team.graph.nodes.append(StudioNode(kind: .tool, title: "Test", prompt: "Test", x: 0, y: 0,
                                                   tool: "web_search", target: StudioSync.nodeID, fixture: "Proef"))
            }
            let store = try local(team)
            store.library.memory = [StudioMemory(team: team.id, project: "", scope: .personal,
                                                 text: "Buiten de proef", source: "Test")]
            for node in team.graph.nodes where node.kind == .tool {
                store.start(simulated: true, single: node.id)
                let run = try await completed(store)
                XCTAssertEqual(run.phase, .done)
                let step = try XCTUnwrap(run.steps[node.id])
                XCTAssertEqual(step.output, node.fixture)
                XCTAssertFalse(step.input.contains("Buiten de proef"))
                XCTAssertFalse(step.dispatched)
                XCTAssertEqual(run.steps.count, 1)
            }
        }
    }

    func testMissingFixtureStopsEvenWhenToolIsAllowed() async throws {
        var team = StudioTemplate.software.make(host: StudioSync.nodeID)
        let index = try XCTUnwrap(team.graph.nodes.firstIndex { $0.kind == .tool })
        team.graph.nodes[index].fixture = ""
        let node = team.graph.nodes[index]
        team.policy.tools[node.tool] = StudioRule(access: .automatic)
        let store = try local(team)
        store.start(simulated: true, single: node.id)
        let run = try await completed(store)
        XCTAssertEqual(run.phase, .failed)
        XCTAssertEqual(run.steps[node.id]?.dispatched, false)
        XCTAssertTrue(run.steps[node.id]?.detail.contains("gesimuleerd") == true)
    }

    func testStoppingBeforeWorkerStartsDoesNotResurrectRun() async throws {
        let team = StudioTemplate.assistant.make(host: StudioSync.nodeID)
        let store = try local(team)
        store.start(simulated: true, single: team.graph.nodes[0].id)
        store.pause(try XCTUnwrap(store.current?.id), stop: true)
        let run = try await completed(store)
        XCTAssertEqual(run.phase, .cancelled)
        XCTAssertTrue(run.steps.isEmpty)
        let restored = StudioStore(url: store.url)
        XCTAssertEqual(restored.library.runs.first?.phase, .cancelled)
    }

    func testPermanentInstructionNeverPublishesUnrelatedDraftEdits() throws {
        var team = StudioTemplate.research.make(host: StudioSync.nodeID)
        try team.publish("Actief")
        let initial = try XCTUnwrap(team.active)
        team.graph.nodes[0].title = "Ongepubliceerde titel"
        let store = try local(team)
        let run = StudioRun(team: team.id, version: initial, input: "Test", host: StudioSync.nodeID,
                            simulated: false, phase: .paused)
        store.library.runs = [run]
        store.steer("Laat de redacteur voortaan bronlinks tonen", value: run, timing: .both)
        XCTAssertEqual(store.selectedTeam?.active?.graph.nodes[0].title, initial.graph.nodes[0].title)
        XCTAssertEqual(store.selectedTeam?.graph.nodes[0].title, "Ongepubliceerde titel")
        let updated = try XCTUnwrap(store.selectedTeam?.active?.graph)
        XCTAssertTrue(updated.nodes.first { $0.title == "Redacteur" }?.prompt.contains("voortaan") == true)
        XCTAssertEqual(updated.nodes.last?.tool, "write_file")
        XCTAssertEqual(updated.nodes.last?.prompt, initial.graph.nodes.last?.prompt)
        store.revertSteering()
        XCTAssertEqual(store.selectedTeam?.active, team.active)
        XCTAssertEqual(store.selectedTeam?.graph, team.graph)
        XCTAssertEqual(store.run(run.id)?.instructions, "")
    }
}


extension StudioRunnerTests {
    /// Keep model output deterministic while exercising the store's actual
    /// baseline, holdout, publication, revision and persistence decisions.
    private func evaluateSourceCounts(_ store: StudioStore, mergeIndependentSources: Bool = false) async throws {
        let team = try XCTUnwrap(store.selectedTeam)
        let baseline = try XCTUnwrap(team.graph.nodes.first?.prompt)
        let instruction = "Tel onafhankelijke oorspronkelijke bronnen. Herpublicaties tellen samen één keer."
        let samples = [
            (articles: 2, origins: 1), // Two newspapers, one press release.
            (articles: 2, origins: 2), // Two independent experiments.
            (articles: 3, origins: 1)  // Three sites, one statement.
        ]
        XCTAssertEqual(team.tests.count, samples.count)
        var evaluated = [String]()
        var suggestions = 0
        store.improve(evaluateCase: { graph, input in
            let i = try XCTUnwrap(team.tests.firstIndex { $0.input == input })
            let prompt = try XCTUnwrap(graph.nodes.first?.prompt)
            evaluated.append(input)
            if prompt == baseline { return String(samples[i].articles) }
            XCTAssertEqual(prompt, instruction)
            return mergeIndependentSources ? "1" : String(samples[i].origins)
        }, suggest: { examples in
            suggestions += 1
            for sample in team.tests {
                XCTAssertEqual(examples.contains(sample.input), !sample.holdout)
            }
            return instruction
        })
        for _ in 0..<120 where store.preparing { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(store.preparing)
        XCTAssertEqual(suggestions, 1)
        XCTAssertEqual(evaluated, team.tests.map(\.input) + team.tests.map(\.input))
    }

    func testRecurringSourceErrorRequiresApprovalOrAutoPublishesAndRollsBackWithoutRestoringPermissions() async throws {
        for mode in [StudioLearning.review, .auto] {
            var team = StudioTemplate.learning.make(host: "Test")
            team.learning = mode
            team.policy.tools["write_file"] = StudioRule(access: .automatic)
            try team.publish("Artikelen tellen")
            let original = try XCTUnwrap(team.active)
            let store = try local(team)
            let run = StudioRun(team: team.id, version: original, input: team.input, host: "Test",
                                simulated: false, phase: .paused)
            store.library.runs = [run]
            try await evaluateSourceCounts(store)

            let score = try XCTUnwrap(store.selectedTeam?.evaluation)
            XCTAssertTrue(score.contains("1/3 → 3/3"))
            if mode == .review {
                let pending = try XCTUnwrap(store.proposal)
                XCTAssertEqual(pending.testedRevision, store.selectedTeam?.revision)
                XCTAssertEqual(pending.benchmark, score)
                XCTAssertEqual(store.selectedTeam?.active, original)
                XCTAssertEqual(store.selectedTeam?.graph, original.graph)
                XCTAssertEqual(StudioStore(url: store.url).library.teams.first?.active, original)
                let restarted = StudioStore(url: store.url)
                restarted.selected = team.id
                XCTAssertEqual(restarted.proposal?.testedRevision, pending.testedRevision)
                XCTAssertEqual(restarted.proposal?.graph, pending.graph)
                XCTAssertEqual(restarted.proposal?.benchmark, score)
                store.applyProposal()
            }
            XCTAssertNil(store.proposal)
            let improved = try XCTUnwrap(store.selectedTeam?.active)
            XCTAssertNotEqual(improved.id, original.id)
            XCTAssertTrue(improved.graph.nodes.first?.prompt.contains("Herpublicaties") == true)
            XCTAssertEqual(store.selectedTeam?.versions, [original, improved])
            XCTAssertEqual(store.run(run.id)?.version, original)
            XCTAssertEqual(store.selectedTeam?.tests, team.tests)

            // Restore through the same draft and publish operations as the version tab.
            store.change { $0.policy.tools["write_file"]?.access = .deny }
            store.edit(original.graph)
            XCTAssertEqual(store.selectedTeam?.active, improved)
            store.publish("Herstel")
            let restored = StudioStore(url: store.url)
            let saved = try XCTUnwrap(restored.library.teams.first)
            XCTAssertEqual(saved.active?.graph, original.graph)
            XCTAssertEqual(saved.versions.count, 3)
            XCTAssertEqual(saved.versions[1], improved)
            XCTAssertEqual(saved.policy.tools["write_file"]?.access, .deny)
            XCTAssertEqual(saved.tests, team.tests)
            XCTAssertEqual(restored.run(run.id)?.version, original)
        }
    }

    func testBetterAggregateScoreCannotHideARegressionOnIndependentSources() async throws {
        for mode in [StudioLearning.review, .auto] {
            var team = StudioTemplate.learning.make(host: "Test")
            team.learning = mode
            try team.publish("Artikelen tellen")
            let store = try local(team)
            try await evaluateSourceCounts(store, mergeIndependentSources: true)
            XCTAssertTrue(store.selectedTeam?.evaluation?.contains("1/3 → 2/3") == true)
            XCTAssertNil(store.proposal)
            XCTAssertEqual(store.selectedTeam?.active, team.active)
            XCTAssertEqual(store.selectedTeam?.versions, team.versions)
        }
    }

    func testRejectedLearningProposalStaysRejectedAfterRestart() async throws {
        var team = StudioTemplate.learning.make(host: "Test")
        try team.publish("Artikelen tellen")
        let store = try local(team)
        try await evaluateSourceCounts(store)
        XCTAssertNotNil(store.proposal)
        store.dismissProposal()
        let restarted = StudioStore(url: store.url)
        restarted.selected = team.id
        XCTAssertNil(restarted.proposal)
        XCTAssertEqual(restarted.selectedTeam?.active, team.active)
        XCTAssertNotNil(restarted.selectedTeam?.evaluation)
    }

    func testReviewCannotApplyEvidenceFromAnOlderTestSet() async throws {
        var team = StudioTemplate.learning.make(host: "Test")
        team.learning = .review
        try team.publish("Artikelen tellen")
        let store = try local(team)
        try await evaluateSourceCounts(store)
        let proposal = try XCTUnwrap(store.proposal)
        store.change {
            $0.tests.append(StudioTest(input: "Twee websites melden elk eigen onderzoek.", expected: "2", holdout: true))
        }
        XCTAssertNotEqual(proposal.testedRevision, store.selectedTeam?.revision)
        store.applyProposal()
        XCTAssertEqual(store.selectedTeam?.active, team.active)
        XCTAssertEqual(store.selectedTeam?.graph, team.graph)
        XCTAssertEqual(store.selectedTeam?.versions, team.versions)
        XCTAssertFalse(store.message.isEmpty)
    }
}

private final class StudioStopTransport: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var requests: [URLRequest] = []

    static var history: [URLRequest] { lock.withLock { requests } }
    static func reset() { lock.withLock { requests.removeAll() } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let state = Self.lock.withLock {
            let previous = Self.requests.contains(where: { $0.httpMethod == "POST" })
            Self.requests.append(request)
            return request.httpMethod == "POST" ? "cancel_requested" : previous ? "cancelled" : "running"
        }
        let body = """
        {"job_id":"job","store_id":"studio","session_id":"session","modality":"video","state":"\(state)",
         "stage":"test","created_at":1,"updated_at":2,"request":{},"profile":{},"revision":1}
        """
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200,
            httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

extension StudioRunnerTests {
    private func mediaSample() throws -> (StudioStore, StudioRun, StudioNode, StudioStep) {
        let host = StudioSync.nodeID
        let node = StudioNode(kind: .tool, title: "Video", x: 0, y: 0, tool: "generate_video", target: host)
        var team = StudioTeam(title: "Media")
        team.graph.nodes = [node]
        let store = try local(team)
        var run = StudioRun(team: team.id, version: StudioVersion(graph: team.graph, reason: "Test"),
                            input: "Film", host: host, simulated: false, phase: .running)
        let ref = GenerationChatJobReference(storeID: "studio", jobID: "job", sessionID: "session", modality: .video)
        let output = String(decoding: try JSONEncoder().encode(ref), as: UTF8.self)
        let step = StudioStep(phase: .running, output: output, dispatched: true, pendingMedia: ref, actionID: UUID())
        run.steps[node.id] = step
        store.library.runs = [run]
        return (store, run, node, step)
    }

    func testStopRequiresLocalIntentAndConfirmedJobStatusAcrossRestart() async throws {
        StudioStopTransport.reset()
        let (store, run, node, step) = try mediaSample()
        store.pause(run.id)
        XCTAssertEqual(store.run(run.id)?.phase, .paused)
        XCTAssertEqual(store.run(run.id)?.steps[node.id]?.pendingMedia, step.pendingMedia)
        store.pause(run.id, stop: true)
        XCTAssertEqual(store.run(run.id)?.phase, .uncertain)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StudioStopTransport.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let connection = GenerationConnection(baseURL: URL(string: "http://127.0.0.1:7777")!, apiKey: "test")
        let journal = GenerationIntentJournal(url: store.url.deletingLastPathComponent().appending(path: "requests.json"))
        let id = "studio-\(run.id)-\(node.id)"
        do {
            try await store.reconcileMediaStop(run.id, nodeID: node.id, connection: connection, journal: journal, session: session)
            XCTFail("No local intent")
        } catch is StudioProblem {}
        XCTAssertTrue(StudioStopTransport.history.isEmpty)
        _ = try await journal.freeze(id: id, storeID: "studio", connectionID: "studio-local:" + connection.baseURL.absoluteString,
                                     modality: "video", request: Data(#"{"allow_remote":false}"#.utf8))
        try await journal.acknowledge(id: id, storeID: "studio", jobID: "job")
        try await store.reconcileMediaStop(run.id, nodeID: node.id, connection: connection, journal: journal, session: session)
        XCTAssertEqual(store.run(run.id)?.phase, .uncertain)
        XCTAssertEqual(StudioStopTransport.history.map(\.httpMethod), ["GET", "POST"])
        XCTAssertTrue(StudioStopTransport.history.last?.url?.path.hasSuffix("/job/cancel") == true)
        let restored = StudioStore(url: store.url)
        restored.resume(run.id)
        XCTAssertTrue(restored.jobs.isEmpty)
        try await restored.reconcileMediaStop(run.id, nodeID: node.id, connection: connection, journal: journal, session: session)
        XCTAssertEqual(restored.run(run.id)?.phase, .cancelled)
        XCTAssertEqual(restored.run(run.id)?.steps[node.id]?.phase, .cancelled)
        XCTAssertEqual(restored.run(run.id)?.steps[node.id]?.output, step.output)
        XCTAssertEqual(StudioStopTransport.history.map(\.httpMethod), ["GET", "POST", "GET"])
        XCTAssertTrue(StudioStopTransport.history.allSatisfy { $0.value(forHTTPHeaderField: "X-Nativ-Store-ID") == "studio" })
    }

    func testLateMediaReceiptAfterPauseOrStopNeverRestartsWorkflow() throws {
        for stop in [true, false] {
            let (store, run, node, receipt) = try mediaSample()
            store.library.runs[0].steps[node.id]?.pendingMedia = nil
            store.library.runs[0].steps[node.id]?.output = ""
            store.pause(run.id, stop: stop)
            XCTAssertTrue(store.keepLateMediaReceipt(id: run.id, node: node, receipt: receipt))
            let saved = try XCTUnwrap(store.run(run.id))
            XCTAssertEqual(saved.phase, stop ? .uncertain : .paused)
            XCTAssertEqual(saved.steps[node.id]?.phase, stop ? .waiting : .queued)
            XCTAssertEqual(saved.steps[node.id]?.pendingMedia, receipt.pendingMedia)
            XCTAssertEqual(saved.steps[node.id]?.mediaStopRequested, stop)
            XCTAssertTrue(store.jobs.isEmpty)
        }
    }

    func testEvidenceBindsToolResponseWithoutCopyingContents() {
        let statement = StudioToolReceipt("Privétekst").evidence(for: "read_file")
        XCTAssertTrue(statement.contains("read_file"))
        XCTAssertTrue(statement.contains("SHA-256"))
        XCTAssertFalse(statement.contains("Privétekst"))
        XCTAssertNotEqual(statement, StudioToolReceipt("Andere tekst").evidence(for: "read_file"))
    }
}
