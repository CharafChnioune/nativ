#if DEBUG
import Foundation

/// Re-score previously recorded MLX answers for a visible UI check. The temporary
/// store has no model, chat, peer timer, project or tool access. It never runs a graph.
@MainActor
enum StudioLearningReplay {
    private struct Sample {
        let folder: URL
        let date: Date
        let score: String
        let team: StudioTeam
        let candidate: StudioGraph
        let before: [[StudioLearningTrace]]
        let after: [[StudioLearningTrace]]
    }

    private static let invalid = StudioProblem("De opgeslagen bronproef is onvolledig of wijkt af.")

    static func run(using store: StudioStore, folder: URL) async throws -> String {
        let root = store.url.deletingLastPathComponent().appendingPathComponent("Qualification")
        guard CommandLine.arguments.contains("--amsi-studio-review-replay"),
              root.standardizedFileURL.path == NativBuildIdentity.applicationSupportDirectory()
                  .appendingPathComponent("AgentStudio/Qualification").standardizedFileURL.path,
              folder.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path,
              folder.resolvingSymlinksInPath().path == folder.standardizedFileURL.path,
              folder.lastPathComponent.range(of: #"\A[0-9A-F]{8}\z"#, options: .regularExpression) != nil
        else { throw invalid }
        let output = folder.appendingPathComponent("review-replay-evidence.json")
        var report = ["mode": "UI-herhaling met bestaande antwoorden", "newInference": "false",
                      "status": "incomplete", "stage": "broncontrole"]
        defer {
            report["finish"] = Date.now.ISO8601Format()
            try? JSONEncoder().encode(report).write(to: output, options: .withoutOverwriting)
        }
        let sample = try latest(in: root, excluding: folder)
        report["source"] = sample.folder.lastPathComponent
        report["measured"] = sample.date.ISO8601Format()
        report["previousScore"] = sample.score
        report["stage"] = "voorstel"
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("Amsi-review-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: temporary) }
        let local = StudioStore(url: temporary.appendingPathComponent("teams.json"))
        let team = sample.team
        guard let original = team.active else { throw invalid }
        let paused = StudioRun(team: team.id, version: original, input: team.input, host: StudioSync.nodeID,
                               simulated: false, phase: .paused)
        local.library.teams = [team]
        local.library.runs = [paused]
        local.selected = team.id
        try local.recordLearningComparison(team: team, candidate: sample.candidate, baselineKey: local.learningKey(team),
                                           before: sample.before, after: sample.after)

        // Exercise the same post-restart proposal and confirmation buttons as a regular review.
        let visible = StudioStore(url: local.url)
        visible.selected = team.id
        guard visible.proposal?.graph == sample.candidate, visible.selectedTeam?.active == original,
              visible.selectedTeam?.learningEvidence?.verdict == .improved,
              visible.selectedTeam?.learningEvidence?.score == sample.score else { throw invalid }
        visible.testing = "Schermproef met eerder gemeten antwoorden · geen nieuwe modelaanroep"
        report["stage"] = "toepassen"
        let surface = try await StudioReviewSurface(store: visible, team: team.id)
        defer { surface.close() }
        try await surface.press("studio.review.apply.")
        guard let active = visible.selectedTeam?.active, active.id != original.id,
              active.graph == sample.candidate, visible.proposal == nil,
              visible.selectedTeam?.policy == team.policy, visible.run(paused.id) == paused else {
            throw StudioProblem("De schermproef kon de toegepaste versie niet bevestigen.")
        }
        report["apply"] = "Toepassen · AX"
        report["stage"] = "herstellen"
        visible.change { $0.policy.tools["write_file"] = StudioRule(access: .deny) }
        try await surface.press("studio.restore.")
        try await surface.press("studio.restore.confirm.", confirm: true)
        let reopened = StudioStore(url: local.url)
        reopened.selected = team.id
        guard let restored = reopened.selectedTeam?.active, restored.graph == original.graph,
              restored.id != active.id, restored.id != original.id,
              reopened.selectedTeam?.policy.team == .deny,
              reopened.selectedTeam?.policy.tools["write_file"]?.access == .deny,
              reopened.selectedTeam?.tests == team.tests, reopened.run(paused.id) == paused else {
            throw StudioProblem("De teruggezette versie, rechten of onderbroken opdracht wijken af.")
        }
        report["restore"] = "Vorige versie herstellen · Herstel · AX"
        report["stage"] = "complete"
        report["status"] = "ui_verified"
        return "Schermproef · toepassen en terugzetten bevestigd · eerdere meting \(sample.score) · geen nieuwe inferentie"
    }

    private static func latest(in root: URL, excluding current: URL) throws -> Sample {
        let list = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey],
                                                              options: [.skipsHiddenFiles])
        let reader = SafeLocalFileReader(maximumBytes: 64 * 1024)
        var latest: Sample?
        for folder in list where folder.lastPathComponent != current.lastPathComponent {
            try Task.checkCancellation()
            guard folder.lastPathComponent.range(of: #"\A[0-9A-F]{8}\z"#, options: .regularExpression) != nil,
                  let sample = try? load(folder, reader: reader), sample.date > (latest?.date ?? .distantPast)
            else { continue }
            latest = sample
        }
        try Task.checkCancellation()
        guard let latest else { throw StudioProblem("Geen volledige, verbeterde bronproef van deze Mac gevonden.") }
        return latest
    }

    private static func load(_ folder: URL, reader: SafeLocalFileReader) throws -> Sample {
        let source = folder.appendingPathComponent("learning")
        func data(_ name: String) throws -> Data {
            try reader.readSynchronously(url: source.appendingPathComponent(name)).data
        }
        func read<T: Decodable>(_ name: String) throws -> T {
            try JSONDecoder().decode(T.self, from: data(name + ".json"))
        }
        let summary: [String: String] = try read("summary")
        let format = ISO8601DateFormatter()
        guard let date = format.date(from: summary["finish"] ?? ""),
              let start = format.date(from: summary["start"] ?? ""), start <= date, date <= Date.now,
              summary["status"] == nil || summary["status"] == "verified",
              summary["stage"] == nil || summary["stage"] == "complete",
              let model = summary["model"], !model.isEmpty, model.utf8.count <= 1024,
              summary["verdict"] == StudioLearningEvidence.Verdict.improved.rawValue else { throw invalid }
        let versions: [StudioVersion] = try read("versions")
        let publications: [StudioVersion] = try read("publications")
        let measured: StudioLearningEvidence = try read("comparison")
        guard versions.count == 2, publications.count == 3,
              Set((versions + publications).map(\.id)).count == 5,
              versions[0].id.uuidString == summary["originalVersion"],
              versions[1].id.uuidString == summary["candidateVersion"],
              publications[0].id.uuidString == summary["reviewVersion"],
              publications[1].id.uuidString == summary["automaticVersion"],
              publications[2].id.uuidString == summary["rollbackVersion"],
              publications[0].graph == versions[1].graph, publications[1].graph == versions[1].graph,
              publications[2].graph == versions[0].graph,
              publications[0].learningEvidence == measured,
              measured.previousVersion == versions[0].id, measured.verdict == .improved,
              measured.candidateKey == (try StudioLearningEvidence.digest(versions[1].graph)),
              measured.score == summary["score"], measured.issues.isEmpty else { throw invalid }

        // Recreate only the built-in source template and its typed review rule.
        // Never install a graph, policy, fixture or command read from the archive.
        var team = StudioTemplate.learning.make(host: StudioSync.nodeID)
        team.title = "Schermproef met bestaande bronmetingen"
        team.policy.team = .deny
        team.learning = .review
        team.addSourceTests()
        let inputs: [String] = try read("sources")
        guard inputs == team.tests.map(\.input), inputs.count == 5, measured.pairs.count == inputs.count,
              team.graph.nodes.count == 1, let first = versions[0].graph.nodes.first else { throw invalid }
        team.graph.nodes[0].id = first.id
        team.graph.nodes[0].model = model
        guard team.graph == versions[0].graph, team.graph.mode == .fixed else { throw invalid }
        for i in team.tests.indices {
            let pair = measured.pairs[i]
            guard pair.input == inputs[i], pair.holdout == team.tests[i].holdout,
                  pair.forbidden.isEmpty, team.tests[i].sourceCheck?.matches(pair.expected) == true,
                  pair.baseline.count == 2, pair.proposed.count == 2, !pair.varied else { throw invalid }
            team.tests[i].id = pair.id
            team.tests[i].expected = pair.expected
        }
        try team.validateLearningTests()
        try team.publish("Opgenomen bronproef")
        let planner = String(decoding: try data("planner-input.txt"), as: UTF8.self)
        let plan = try StudioLearningPlan.decode(String(decoding: try data("planner-output.txt"), as: UTF8.self))
        guard plan.sourceReview != nil, planner.contains(inputs[0]),
              team.tests.filter(\.holdout).allSatisfy({ !planner.contains($0.input) && !planner.contains($0.expected) })
        else { throw invalid }
        let candidate = try plan.graph(for: team, models: [model], tools: [], host: StudioSync.nodeID)
        let recorded = versions[1].graph
        guard candidate.mode == .fixed, recorded.mode == .fixed, candidate.nodes.map(\.kind) == [.agent, .condition, .agent, .task],
              candidate.nodes.allSatisfy({ $0.tool.isEmpty && $0.fixture.isEmpty && $0.target == StudioSync.nodeID }),
              candidate.nodes.count == recorded.nodes.count, candidate.edges.count == recorded.edges.count else { throw invalid }
        _ = try recorded.ordered()
        let ids = Dictionary(uniqueKeysWithValues: zip(candidate.nodes.map(\.id), recorded.nodes.map(\.id)))
        for (fresh, old) in zip(candidate.nodes, recorded.nodes) {
            var node = fresh
            node.id = old.id
            guard node == old else { throw invalid }
        }
        for (edge, old) in zip(candidate.edges, recorded.edges) {
            guard ids[edge.from] == old.from, ids[edge.to] == old.to, edge.branch == old.branch else { throw invalid }
        }

        func results(_ label: String, version: UUID) throws -> [String] {
            let output: StudioLearningFileTrial.Output = try read(label)
            guard output.version == version, output.results.count == inputs.count else { throw invalid }
            let passed = zip(team.tests, output.results).filter { $0.passes($1) }.count
            guard summary[label] == "\(passed)/\(inputs.count)" else { throw invalid }
            return output.results
        }
        var before = [[StudioLearningTrace]]()
        var after = [[StudioLearningTrace]]()
        for round in 1...2 {
            let baseline = try results("baseline-\(round)", version: versions[0].id)
            let proposed = try results("proposal-\(round)", version: versions[1].id)
            before.append(baseline.map { StudioLearningTrace(output: $0, reached: [first.id]) })
            after.append(try inputs.indices.map { i in
                let check = candidate.nodes[1]
                guard let route = try StudioLearningSources.route(check, input: inputs[i], context: [baseline[i]]),
                      let review = route.branch, review || proposed[i] == baseline[i] else { throw invalid }
                return StudioLearningTrace(output: proposed[i],
                    reached: [first.id, check.id, candidate.nodes[review ? 2 : 3].id], branches: [check.id: review])
            })
        }
        let rollback = try results("rollback", version: publications[2].id)
        let checked = try StudioLearningEvidence.compare(team: team, candidate: candidate, baselineKey: "UI",
                                                         before: before, after: after)
        guard checked.verdict == .improved, checked.pairs == measured.pairs,
              checked.planningCases == measured.planningCases, checked.score == measured.score,
              zip(team.tests, rollback).enumerated().allSatisfy({ index, result in
                  result.0.passes(result.1) == checked.pairs[index].baseline[0].passed
              }) else { throw invalid }
        return Sample(folder: folder, date: date, score: checked.score, team: team, candidate: candidate,
                      before: before, after: after)
    }
}
#endif
