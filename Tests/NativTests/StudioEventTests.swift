import XCTest

final class StudioEventTests: XCTestCase {
    private func sample() -> (StudioTeam, StudioEventJournal) {
        var team = StudioTeam(title: "Service", input: "Beoordeel")
        team.active = StudioVersion(graph: team.graph, reason: "Test")
        var journal = StudioEventJournal()
        for kind in StudioEventKind.allCases {
            journal.rules.append(StudioEventRule(id: UUID(), teamID: team.id, versionID: team.active?.id,
                workHost: "pro", kind: kind, contains: "", action: .both, tools: []))
        }
        return (team, journal)
    }

    private func restart(_ data: StudioEventJournal) throws -> StudioEventJournal {
        try JSONDecoder().decode(StudioEventJournal.self, from: JSONEncoder().encode(data))
    }

    func testOneReceiptAndOneRunAfterRepeatedDeliveryRestartAndLostAcknowledgement() throws {
        var (team, journal) = sample()
        let event = try journal.post(source: "air", ticket: "T-1", kind: .opened, body: "Eerste vraag")
        _ = try journal.post(source: "air", ticket: "T-1", kind: .opened, body: "Eerste vraag", id: event.id)
        XCTAssertThrowsError(try journal.post(source: "air", ticket: "T-1", kind: .opened, body: "Anders", id: event.id))
        journal.enqueue(on: "air")
        XCTAssertTrue(journal.deliveries.isEmpty)
        journal.enqueue(on: "pro")
        let outbox = try restart(journal)
        let context = try XCTUnwrap(outbox.deliveries.first?.context)
        var runs: [StudioRun] = []
        try journal.apply(on: "pro", teams: [team], runs: &runs)
        XCTAssertEqual(journal.receipt(for: context)?.id, context.actionID)
        XCTAssertFalse(journal.deliveries[0].acknowledged)
        let savedRun = try XCTUnwrap(runs.first)
        XCTAssertFalse(journal.allowsStart(savedRun, team: team, host: "pro"))
        journal = try restart(journal)
        journal.merge(outbox)
        journal.enqueue(on: "pro")
        try journal.apply(on: "pro", teams: [team], runs: &runs)
        journal.acknowledge(on: "pro", runs: runs)
        XCTAssertEqual(runs, [savedRun])
        XCTAssertTrue(journal.allowsStart(savedRun, team: team, host: "pro"))
        XCTAssertFalse(journal.allowsStart(savedRun, team: team, host: "air"))
        XCTAssertEqual(journal.notices.count, 2)
        XCTAssertEqual(journal.deliveries.count, 1)
        XCTAssertTrue(journal.notices.last?.rules.isEmpty == true)
        XCTAssertEqual(journal.position("air"), 1)
        XCTAssertEqual(journal.position("pro"), 1)
        let changed = try journal.ticket("T-1", on: "pro", event: event.id, mark: true,
                                         actionID: UUID(), runContext: context)
        XCTAssertEqual(changed.id, context.actionID)
        _ = try journal.post(source: "air", ticket: "T-1", kind: .reply, body: "Vervolgvraag")
        journal.enqueue(on: "pro")
        try journal.apply(on: "pro", teams: [team], runs: &runs)
        XCTAssertEqual(runs.count, 2)
        XCTAssertEqual(journal.deliveries.count, 2)
        XCTAssertThrowsError(try journal.ticket("T-1", on: "pro", event: event.id, mark: true,
                                                actionID: UUID(), runContext: context))
        team.active = nil
        XCTAssertFalse(journal.allowsStart(savedRun, team: team, host: "pro"))
    }

    func testGapsReconcileFromSourceAndRevocationIsSticky() throws {
        var (team, journal) = sample()
        try journal.post(source: "air", ticket: "T-1", kind: .opened, body: "Een")
        try journal.post(source: "air", ticket: "T-1", kind: .opened, body: "Twee")
        let data = try JSONEncoder().encode(journal)
        var wire = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let records = try XCTUnwrap(wire["notices"] as? [[String: Any]])
        wire["notices"] = Array(records.suffix(1))
        var remote = try JSONDecoder().decode(StudioEventJournal.self, from: JSONSerialization.data(withJSONObject: wire))
        XCTAssertEqual(remote.gaps["air"], 1...1)
        remote.enqueue(on: "pro")
        XCTAssertTrue(remote.deliveries.isEmpty)
        remote.merge(journal)
        XCTAssertTrue(remote.gaps.isEmpty)
        remote.enqueue(on: "pro")
        XCTAssertEqual(remote.deliveries.count, 2)
        journal.rules[0].revoked = true
        remote.merge(journal)
        journal.rules[0].revoked = false
        remote.merge(journal)
        XCTAssertTrue(remote.rules[0].revoked)
        var runs: [StudioRun] = []
        try remote.apply(on: "pro", teams: [team], runs: &runs)
        XCTAssertTrue(runs.isEmpty)
        XCTAssertEqual(remote.notices.count, 2)
    }

    func testLocalTicketReadBackAndNewRulesDontReplayHistory() throws {
        var (team, journal) = sample()
        journal.rules = []
        let notice = try journal.post(source: "air", ticket: "T-1", kind: .opened, body: "Vraag")
        journal.rules.append(StudioEventRule(id: UUID(), teamID: team.id, versionID: nil, workHost: "air",
            kind: .opened, contains: "Vraag", action: .record, tools: []))
        journal.enqueue(on: "air")
        XCTAssertTrue(journal.deliveries.isEmpty)
        XCTAssertThrowsError(try journal.ticket("T-1", on: "pro", event: notice.id, mark: true, actionID: UUID()))
        let receipt = try journal.ticket("T-1", on: "air", event: notice.id, mark: true, actionID: UUID())
        journal = try restart(journal)
        let read = try journal.ticket("T-1", on: "air", event: nil, mark: false, actionID: UUID())
        XCTAssertEqual(receipt, read)
        XCTAssertEqual(read.kind, .status)
        XCTAssertEqual(journal.notices.count, 2)
        XCTAssertEqual(journal.notices.last?.cause?.eventID, notice.id)
    }

    @MainActor
    func testSQLiteRestartAfterLostAcknowledgementAndLateStaleDelivery() throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "AgentStudio/teams.json")
        let team = StudioTeam(title: "Service")
        let source = StudioStore(url: url)
        source.library.teams = [team]
        var journal = StudioEventJournal()
        let rule = StudioEventRule(id: UUID(), teamID: team.id, versionID: nil, workHost: StudioSync.nodeID,
            kind: .opened, contains: "Vraag", action: .record, tools: [])
        journal.rules = [rule]
        let event = try journal.post(source: "other", ticket: "T-1", kind: .opened, body: "Een vraag")
        try source.commitEvents(journal)
        try source.processEvents(loseAck: true)
        let old = try XCTUnwrap(source.library.events)
        XCTAssertEqual(old.deliveries.count, 1)
        XCTAssertFalse(old.deliveries[0].acknowledged)
        let restored = StudioStore(url: url)
        try restored.processEvents()
        restored.library.receive(source.library.publication, host: StudioSync.nodeID)
        try restored.processEvents()
        let check = StudioStore(url: url)
        let confirmed = try XCTUnwrap(check.library.events)
        XCTAssertTrue(confirmed.deliveries[0].acknowledged)
        XCTAssertEqual(confirmed.notices.filter { $0.cause?.eventID == event.id }.count, 1)
        XCTAssertEqual(confirmed.notices, old.notices)
    }

    func testRevokedToolAndLaterHumanChangeBlockStaleAutomaticWrite() throws {
        var team = StudioTeam(title: "Service")
        var journal = StudioEventJournal()
        journal.rules = [StudioEventRule(id: UUID(), teamID: team.id, versionID: nil, workHost: "pro",
            kind: .opened, contains: "Vraag", action: .record, tools: [])]
        try journal.post(source: "air", ticket: "T1", kind: .opened, body: "Vraag")
        journal.enqueue(on: "pro")
        var runs = [StudioRun]()
        team.policy.tools["studio_ticket"] = StudioRule(access: .deny)
        try journal.apply(on: "pro", teams: [team], runs: &runs)
        XCTAssertEqual(journal.notices.count, 1)
        team.policy.tools.removeAll()
        try journal.post(source: "air", ticket: "T1", kind: .reply, body: "Ingetrokken")
        try journal.apply(on: "pro", teams: [team], runs: &runs)
        XCTAssertEqual(journal.notices.count, 2)
        XCTAssertTrue(journal.notices.allSatisfy { $0.cause == nil })
    }
}
