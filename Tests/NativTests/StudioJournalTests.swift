import XCTest

final class StudioJournalTests: XCTestCase {
    private func journal() throws -> StudioJournal {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return StudioJournal(source: folder.appendingPathComponent("teams.json"))
    }

    func testInterruptedMigrationIsRepeatableAndPreservesOpenActions() throws {
        let journal = try journal()
        var team = StudioTemplate.software.make(host: "A")
        team.policy.team = .deny
        var run = StudioRun(team: team.id, version: .init(graph: team.graph, reason: "V1"),
                            input: "Test", host: "A", simulated: false)
        let id = try XCTUnwrap(team.graph.nodes.first { $0.kind == .tool }?.id)
        run.steps[id] = StudioStep(phase: .running, arguments: "{}", dispatched: true)
        run.phase = .running
        var library = StudioLibrary(teams: [team], runs: [run])
        let data = try JSONEncoder().encode(library)
        try data.write(to: journal.source)
        XCTAssertThrowsError(try journal.load { throw CancellationError() })
        XCTAssertEqual(try Data(contentsOf: journal.backup), data)
        XCTAssertEqual(try journal.load(), library)
        XCTAssertEqual(try journal.load(), library)
        library.runs[0].interrupted()
        try journal.save(JSONEncoder().encode(library))
        XCTAssertEqual(try journal.load()?.runs[0].phase, .uncertain)
        XCTAssertEqual(try Data(contentsOf: journal.source), data)
    }

    func testInvalidLegacyLibraryIsNeverOverwritten() throws {
        let journal = try journal()
        let corrupt = Data("invalid".utf8)
        try corrupt.write(to: journal.source)
        XCTAssertThrowsError(try journal.load())
        XCTAssertThrowsError(try journal.load())
        XCTAssertEqual(try Data(contentsOf: journal.source), corrupt)
    }

    func testIdenticalNamesDoNotGrantAccessToKnowledge() {
        var a = StudioTeam(title: "A")
        var b = StudioTeam(title: "B")
        a.project = "Gelijk"
        b.project = a.project
        let record = StudioMemory(team: a.id, project: a.project, scope: .project, text: "Test", source: "Test")
        XCTAssertTrue(record.belongs(to: a))
        XCTAssertFalse(record.belongs(to: b))
        b.projectKey = a.id
        XCTAssertTrue(record.belongs(to: b))
        b.projectKey = nil
        XCTAssertFalse(record.belongs(to: b))
    }
}
