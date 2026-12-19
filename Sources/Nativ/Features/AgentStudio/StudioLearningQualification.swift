#if DEBUG
import Foundation
import NativServerKit

/// Opt-in signed development probe. Only synthetic cases enter inference.
/// Neither the user's library nor their configured project folders are touched.
@MainActor
enum StudioLearningQualification {
    static func run(using store: StudioStore, folder: URL) async throws -> String {
        guard let model = store.model, let modelID = StudioQualification.languageModel(model), !modelID.isEmpty else {
            throw StudioProblem("Kies eerst een MLX-taalmodel voor de leerproef.")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Amsi-learning-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let evidence = folder.appendingPathComponent("learning")
        try FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let local = StudioStore(url: root.appendingPathComponent("review.json"))
        local.model = model
        var team = StudioTemplate.learning.make(host: StudioSync.nodeID)
        team.learning = .review
        team.addSourceTests()
        team.graph.nodes[0].model = modelID
        try team.validateLearningTests()
        try team.publish("Oorspronkelijk lerend team")
        guard let original = team.active else { throw StudioProblem("De startversie ontbreekt.") }
        local.library.teams = [team]
        local.selected = team.id
        let paused = StudioRun(team: team.id, version: original, input: team.input, host: StudioSync.nodeID,
                               simulated: false, phase: .paused)
        local.library.runs = [paused]
        guard local.save() else { throw StudioProblem(local.message) }
        let key = try local.learningKey(team)
        var report = ["model": modelID, "mac": StudioSync.localName, "team": team.id.uuidString,
                      "status": "incomplete", "stage": "sources",
                      "originalVersion": original.id.uuidString, "start": Date.now.ISO8601Format()]
        defer {
            report["finish"] = Date.now.ISO8601Format()
            try? JSONEncoder().encode(report).write(to: evidence.appendingPathComponent("summary.json"), options: .atomic)
        }
        let bytes = try await roundTrip(JSONEncoder().encode(team.tests.map(\.input)), name: "sources.json",
                                        root: root, evidence: evidence)
        let inputs = try JSONDecoder().decode([String].self, from: bytes)
        guard inputs == team.tests.map(\.input) else { throw StudioProblem("De brongegevens zijn gewijzigd.") }

        @MainActor func measure(_ version: StudioVersion, label: String) async throws -> [StudioLearningTrace] {
            var traces = [StudioLearningTrace]()
            for (index, input) in inputs.enumerated() {
                report["stage"] = "\(label) · \(index + 1)/\(inputs.count)"
                try Task.checkCancellation()
                guard StudioQualification.languageModel(model) == modelID else { throw StudioProblem("Het model is gewisseld.") }
                traces.append(try await local.replayLearning(version.graph, team: team, input: input))
            }
            report["stage"] = "\(label) · readback"
            let output = StudioLearningFileTrial.Output(version: version.id, results: traces.map { $0.failure ?? $0.output })
            let read = try await roundTrip(JSONEncoder().encode(output), name: "\(label).json", root: root, evidence: evidence)
            let score = try StudioLearningFileTrial.verify(String(decoding: read, as: UTF8.self),
                                                          version: version.id, cases: team.tests)
            report[label] = "\(score)/\(inputs.count)"
            try JSONEncoder().encode(report).write(to: evidence.appendingPathComponent("progress.json"), options: .atomic)
            return traces
        }

        var before = [try await measure(original, label: "baseline-1")]
        report["stage"] = "planner"
        let examples = try team.learningExamples(from: before[0])
        let (prompt, planner) = try team.learningRequest(examples: examples, models: [modelID], tools: [])
        guard planner == modelID else { throw StudioProblem("Het gekozen model voor de controleur is gewijzigd.") }
        guard team.tests.filter(\.holdout).allSatisfy({ !prompt.contains($0.input) }) else {
            throw StudioProblem("Er is een controlevoorbeeld in de ontwerpopdracht terechtgekomen.")
        }
        try Data(prompt.utf8).write(to: evidence.appendingPathComponent("planner-input.txt"), options: .atomic)
        let answer = try await local.completion(prompt, modelID: planner).content
        try Data(answer.utf8).write(to: evidence.appendingPathComponent("planner-output.txt"), options: .atomic)
        let plan = try StudioLearningPlan.decode(answer)
        guard plan.sourceReview != nil else {
            throw StudioProblem("Het model stelde geen onafhankelijke controleur voor.")
        }
        let candidate = try plan.graph(for: team, models: [modelID], tools: [], host: StudioSync.nodeID)
        let proposed = StudioVersion(graph: candidate, reason: "MLX-voorstel")
        report["candidateVersion"] = proposed.id.uuidString
        try JSONEncoder().encode([original, proposed]).write(to: evidence.appendingPathComponent("versions.json"), options: .atomic)
        var after = [try await measure(proposed, label: "proposal-1")]
        before.append(try await measure(original, label: "baseline-2"))
        after.append(try await measure(proposed, label: "proposal-2"))
        let first = try StudioLearningEvidence.compare(team: team, candidate: candidate, baselineKey: key,
                                                      before: before, after: after)
        if first.pairs.contains(where: \.varied) {
            before.append(try await measure(original, label: "baseline-3"))
            after.append(try await measure(proposed, label: "proposal-3"))
        }
        report["stage"] = "comparison"
        try local.recordLearningComparison(team: team, candidate: candidate, baselineKey: key, before: before, after: after)
        guard let measured = local.selectedTeam?.learningEvidence else { throw StudioProblem("De meting ontbreekt.") }
        report["score"] = measured.score
        report["verdict"] = measured.verdict.rawValue
        try JSONEncoder().encode(measured).write(to: evidence.appendingPathComponent("comparison.json"), options: .atomic)
        guard measured.verdict == .improved else {
            report["status"] = "not_promoted"
            return "\(measured.score) · \(measured.verdict.rawValue). Geen nieuwe versie ingevoerd."
        }

        // Two publication modes use identical measured data, each validated
        // against its own current access rules. No second inferred score.
        report["stage"] = "review"
        let restored = StudioStore(url: local.url)
        restored.selected = team.id
        restored.model = model
        guard restored.selectedTeam?.active == original, restored.proposal?.graph == candidate else {
            throw StudioProblem("Beoordeling is niet bewaard na herstart.")
        }
        let visible = CommandLine.arguments.contains("--amsi-studio-review-ui")
        let surface = try visible ? await StudioReviewSurface(store: restored, team: team.id) : nil
        defer { surface?.close() }
        if let surface {
            try await surface.press("studio.review.apply.")
            report["reviewUI"] = "Toepassen · AX"
        } else { restored.applyProposal() }
        guard let active = restored.selectedTeam?.active, active.graph == candidate,
              restored.run(paused.id)?.version == original else { throw StudioProblem("Beoordeling niet toegepast.") }
        report["reviewVersion"] = active.id.uuidString

        report["stage"] = "auto"
        let automatic = StudioStore(url: root.appendingPathComponent("auto.json"))
        automatic.model = model
        var second = team
        second.learning = .auto
        automatic.library.teams = [second]
        automatic.selected = second.id
        try automatic.recordLearningComparison(team: second, candidate: candidate, baselineKey: automatic.learningKey(second),
                                                before: before, after: after)
        guard let published = automatic.selectedTeam?.active, published.graph == candidate else {
            throw StudioProblem("Automatische invoering is mislukt.")
        }
        report["automaticVersion"] = published.id.uuidString
        report["stage"] = "restore"
        restored.change { $0.policy.tools["write_file"] = StudioRule(access: .deny) }
        if let surface {
            try await surface.press("studio.restore.")
            try await surface.press("studio.restore.confirm.", confirm: true)
            report["restoreUI"] = "Vorige versie herstellen · Herstel · AX"
            surface.close()
        } else { restored.restoreLearningVersion(original.id) }
        guard let rollback = restored.selectedTeam?.active, rollback.graph == original.graph,
              restored.selectedTeam?.policy.tools["write_file"]?.access == .deny,
              restored.run(paused.id)?.version == original else { throw StudioProblem("Terugzetten is mislukt.") }
        report["rollbackVersion"] = rollback.id.uuidString
        _ = try await measure(rollback, label: "rollback")
        try JSONEncoder().encode([active, published, rollback]).write(to: evidence.appendingPathComponent("publications.json"),
                                                                     options: .atomic)
        report["stage"] = "complete"
        report["status"] = "verified"
        return "\(measured.score) · handmatig en automatisch ingevoerd · hersteld \(report["rollback"] ?? "") · intrekking behouden"
    }

    private static func roundTrip(_ data: Data, name: String, root: URL, evidence: URL) async throws -> Data {
        // This context has neither a project nor credentials. Only the two
        // named file tools receive an app-owned temporary test directory.
        let context = ChatToolExecutionContext(imageGenerationModelID: nil, baseURL: root, apiKey: nil,
            imageReferences: [], modelSearchPath: "", additionalModelSearchPaths: [],
            fileReadRootPath: root.path, fileReadTracker: ChatReadFileTracker(), fileReadMaximumResultCharacters: 128_000,
            fileWriteRootPath: root.path)
        let content = String(decoding: data, as: UTF8.self)
        let write = try JSONEncoder().encode(["path": name, "content": content])
        let call = MLXChatToolCall(id: UUID().uuidString, function: .init(name: "write_file",
                                                                         arguments: String(decoding: write, as: UTF8.self)))
        let outcome = try await ChatToolDispatcher.execute(call: call, context: context)
        let receipt = try StudioToolReceipt(outcome, name: "write_file", root: root.path)
        guard receipt.files.count == 1 else { throw StudioProblem("Onvolledig schrijfbewijs.") }
        let read = try JSONEncoder().encode(["path": name])
        let query = MLXChatToolCall(id: UUID().uuidString, function: .init(name: "read_file",
                                                                          arguments: String(decoding: read, as: UTF8.self)))
        let result = try await ChatToolDispatcher.execute(call: query, context: context)
        guard let object = try JSONSerialization.jsonObject(with: Data(result.content.utf8)) as? [String: Any],
              let numbered = object["content"] as? String, object["ok"] as? Bool == true,
              numbered == "1|" + content else { throw StudioProblem("Teruglezen van \(name) wijkt af.") }
        let verified = Data(numbered.dropFirst(2).utf8)
        try verified.write(to: evidence.appendingPathComponent(name), options: .atomic)
        return verified
    }
}
#endif
