import Foundation

extension StudioStore {
    /// Called once from the runner's completion path. An unresolved external
    /// action or a dry run can never become training material.
    func learnAfterExecution(_ id: UUID) {
        guard let run = run(id), !run.simulated, !run.localTakeover, run.single == nil,
              run.host == StudioSync.nodeID, run.phase == .failed || run.phase == .done,
              !run.steps.values.contains(where: { $0.phase == .uncertain }),
              var team = owner(run), team.learning != .off, team.conflict == nil,
              team.pendingReview == nil, team.active?.id == run.version.id,
              team.graph == run.graph, team.active?.graph == run.graph else { return }
        if run.phase == .failed {
            guard team.learnAfterFailure ?? (team.learnAfterRun == true) else { return }
            let step = run.graph.nodes.first { run.steps[$0.id]?.phase == .failed }
            let detail = step.flatMap { run.steps[$0.id]?.detail } ?? run.detail
            let expected = team.tests.first { $0.input == run.input }?.expected ?? ""
            let incident = StudioLearningIncident(runID: run.id, versionID: run.version.id,
                kind: step.map { "Mislukt · \($0.title)" } ?? "Mislukt",
                input: StudioLearningIncident.excerpt(run.input), expectation: expected,
                problem: StudioLearningIncident.excerpt(detail))
            if team.learningIncident != incident {
                team.learningIncident = incident
                guard commitLearning(team) else { return }
                guard let updated = owner(run) else { return }
                team = updated
            }
        } else if team.learnAfterRun != true { return }
        improve(after: team)
    }

    /// The comparison key does not expose local project paths, keys or access
    /// rules to the planner or include them as plaintext in a shared proposal.
    func learningKey(_ team: StudioTeam) throws -> String {
        let settings = model?.clientSettings
        let scope = scope(for: teamChats[team.id])
        let agents = Dictionary(uniqueKeysWithValues: team.policy.agents.map { ($0.key.uuidString, $0.value) })
        let toolNames = Set(team.graph.nodes.map(\.tool) + (team.learningFixtures ?? []).map(\.tool)).subtracting([""])
        let tools = definitions(for: teamChats[team.id]).filter { toolNames.contains($0.function.name) }
        let versions = toolNames.isEmpty ? [:] : StudioToolCatalog.shared.versions.filter { toolNames.contains($0.key) }
        let custom = settings?.customTools.filter { toolNames.contains($0.toolName) }
        let context = [team.id.uuidString, team.project, team.projectKey?.uuidString ?? "", team.active?.id.uuidString ?? "", team.learning.rawValue,
                       team.policy.team.rawValue, settings?.languageModelID ?? "",
                       scope?.projectID?.uuidString ?? "", scope?.fileReadRootPath ?? settings?.fileReadRootPath ?? "",
                       scope?.fileWriteRootPath ?? settings?.fileWriteRootPath ?? "",
                       scope?.projectToolsEnabled == true ? "enabled" : "disabled"]
        let keys = try [StudioLearningEvidence.digest(team.graph), StudioLearningEvidence.digest(team.tests),
                        StudioLearningEvidence.digest(team.learningControls), StudioLearningEvidence.digest(team.learningFixtures),
                        StudioLearningEvidence.digest(team.policy.tools), StudioLearningEvidence.digest(agents),
                        StudioLearningEvidence.digest(tools), StudioLearningEvidence.digest(custom),
                        StudioLearningEvidence.digest(versions)]
        return try StudioLearningEvidence.digest(context + keys)
    }

    private func commitLearning(_ team: StudioTeam) -> Bool {
        guard let index = library.teams.firstIndex(where: { $0.id == team.id && $0.revision == team.revision }) else {
            return false
        }
        let saved = library.teams[index]
        var revised = team
        revised.touch()
        if let review = team.pendingReview, review.revision == team.revision, saved.pendingReview != review {
            revised.pendingReview = .init(revision: revised.revision, node: review.node, instruction: review.instruction,
                                          candidate: review.candidate)
        }
        library.teams[index] = revised
        guard save() else { library.teams[index] = saved; return false }
        if selected == team.id { selection.formIntersection(revised.graph.nodes.map(\.id)) }
        return true
    }

    func acceptLearningProposal(_ proposal: StudioProposal, team: StudioTeam) throws {
        guard team.conflict == nil, team.learning != .off, let review = team.pendingReview,
              review.revision == team.revision, review.candidate == proposal.graph,
              let evidence = team.learningEvidence, evidence.verdict != .rejected,
              evidence.baselineKey == (try learningKey(team)),
              evidence.candidateKey == (try StudioLearningEvidence.digest(proposal.graph)) else {
            throw StudioProblem("Ontwerp, testset of toegangsregels zijn gewijzigd. Voer de vergelijking opnieuw uit.")
        }
        try StudioLearningPlan.validate(proposal.graph, team: team)
        var next = team
        next.pendingReview = nil
        next.graph = proposal.graph
        if evidence.verdict == .improved {
            try next.publishLearning(evidence, replacing: team.graph)
        } else {
            message = "Het voorstel staat als concept klaar. Herhaal eerst de vergelijking."
        }
        if commitLearning(next) { self.proposal = nil }
    }

    func restoreLearningVersion(_ versionID: UUID) {
        guard var team = selectedTeam, team.pendingReview == nil, team.conflict == nil,
              let previous = team.versions.first(where: { $0.id == versionID }),
              team.active?.graph == team.graph, team.active?.id != previous.id else {
            message = "Beoordeel eerst je voorstel of bewaar je huidige ontwerp."
            return
        }
        do {
            team.graph = previous.graph
            try team.publish("Herstel van \(previous.reason)")
            if commitLearning(team) { message = "Vorige werkstroom actief. Rechten en lopende opdrachten zijn behouden." }
        } catch { report(error) }
    }

    func improve(
        after completed: StudioTeam? = nil,
        evaluateCase: (@MainActor (StudioGraph, String) async throws -> String)? = nil,
        suggest: (@MainActor (String) async throws -> String)? = nil
    ) {
        guard let team = completed ?? selectedTeam, !preparing, team.learning != .off, team.conflict == nil,
              team.pendingReview == nil, selected != team.id || proposal == nil else { return }
        do {
            try team.validateLearningTests()
            _ = try team.graph.ordered()
        } catch {
            if completed == nil { report(error) }
            return
        }
        preparing = true
        if selected == team.id { testing = "Bestaande versie controleren…" }
        Task {
            defer { preparing = false }
            do {
                if suggest == nil { await refreshModels() }
                let key = try learningKey(team)
                @MainActor func current() throws -> StudioTeam {
                    try Task.checkCancellation()
                    guard let live = library.teams.first(where: { $0.id == team.id && !$0.archived }),
                          live.revision == team.revision, live.conflict == nil, live.pendingReview == nil,
                          live.learning != .off, live.graph == team.graph, live.tests == team.tests,
                          live.policy == team.policy, try learningKey(live) == key else {
                        throw StudioProblem("Ontwerp, proeven of rechten zijn gewijzigd. Vergelijk opnieuw.")
                    }
                    return live
                }
                @MainActor func round(_ graph: StudioGraph, title: String) async throws -> [StudioLearningTrace] {
                    var traces = [StudioLearningTrace]()
                    for (i, test) in team.tests.enumerated() {
                        _ = try current()
                        if selected == team.id { testing = "\(title) · \(i + 1) van \(team.tests.count)" }
                        if let evaluateCase {
                            let text = try await evaluateCase(graph, test.input)
                            traces.append(.init(output: text, reached: graph.nodes.map(\.id)))
                        } else {
                            let trace = try await replayLearning(graph, team: team, input: test.input)
                            traces.append(trace)
                        }
                    }
                    return traces
                }
                var before = [try await round(team.graph, title: "Huidige versie")]
                _ = try current()
                let examples = try team.learningExamples(from: before[0])
                let names = Set(definitions(for: teamChats[team.id]).map(\.function.name))
                let tools = names.intersection(team.graph.nodes.filter { !$0.fixture.isEmpty }.map(\.tool) +
                                               (team.learningFixtures ?? []).map(\.tool))
                let suggestion: String
                if selected == team.id { testing = "Een nieuwe werkstroom ontwerpen…" }
                if let suggest {
                    suggestion = try await suggest(examples)
                } else {
                    let request = try team.learningRequest(examples: examples, models: models, tools: tools.sorted())
                    suggestion = try await completion(request.prompt, modelID: request.modelID).content
                }
                _ = try current()
                let candidate: StudioGraph
                if suggest != nil, !suggestion.contains("{"), !suggestion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   let i = team.graph.nodes.firstIndex(where: { $0.kind == .agent }) {
                    // Programmatic single-instruction proposals use the same test and publication gates.
                    var next = team.graph
                    next.nodes[i].prompt = suggestion
                    try StudioLearningPlan.validate(next, team: team)
                    candidate = next
                } else {
                    candidate = try StudioLearningPlan.decode(suggestion).graph(for: team, models: Set(models),
                                                                                 tools: tools, host: StudioSync.nodeID)
                }
                var after = [try await round(candidate, title: "Voorstel")]
                // An injected deterministic evaluator needs one pair. Model calls
                // use independent replications, with a third pair on variation.
                if evaluateCase == nil {
                    before.append(try await round(team.graph, title: "Herhaling huidige versie"))
                    after.append(try await round(candidate, title: "Herhaling voorstel"))
                    let first = try StudioLearningEvidence.compare(team: team, candidate: candidate, baselineKey: key,
                                                                 before: before, after: after)
                    if first.pairs.contains(where: \.varied) {
                        before.append(try await round(team.graph, title: "Extra controle huidige versie"))
                        after.append(try await round(candidate, title: "Extra controle voorstel"))
                    }
                }
                let live = try current()
                try recordLearningComparison(team: live, candidate: candidate, baselineKey: key, before: before, after: after)
                if selected == team.id {
                    testing = ""
                    if selectedTeam?.pendingReview != nil && completed == nil { panel = "Leren" }
                }
            } catch {
                if selected == team.id { testing = error.localizedDescription }
            }
        }
    }
    /// The signed diagnostic and the interactive learner use the same gate.
    func recordLearningComparison(team: StudioTeam, candidate: StudioGraph, baselineKey: String,
                                  before: [[StudioLearningTrace]], after: [[StudioLearningTrace]]) throws {
        guard var live = library.teams.first(where: { $0.id == team.id && !$0.archived }),
              live.learning != .off, live.revision == team.revision, live.conflict == nil,
              live.pendingReview == nil, try learningKey(live) == baselineKey else {
            throw StudioProblem("Vergelijk opnieuw met de actuele instellingen.")
        }
        try live.validateLearningTests()
        try StudioLearningPlan.validate(candidate, team: live)
        let evidence = try StudioLearningEvidence.compare(team: live, candidate: candidate, baselineKey: baselineKey,
                                                        before: before, after: after)
        live.learningEvidence = evidence
        live.evaluation = evidence.summary
        if evidence.verdict == .improved && live.learning == .auto && (live.active == nil || live.graph == live.active?.graph) {
            live.graph = candidate
            try live.publishLearning(evidence, replacing: team.graph)
        } else if evidence.verdict != .rejected, let node = candidate.nodes.first {
            live.pendingReview = .init(revision: live.revision, node: node.id, instruction: evidence.summary, candidate: candidate)
        }
        guard commitLearning(live) else { throw StudioProblem("Opslaan van de vergelijking is mislukt.") }
    }

}

extension StudioTeam {
    func learningExamples(from baseline: [StudioLearningTrace]) throws -> String {
        guard baseline.count == tests.count else { throw StudioProblem("De startmeting is onvolledig.") }
        return tests.indices.filter { !tests[$0].holdout }.map { index in
            let test = tests[index]
            let result = baseline[index]
            return "Vraag \(test.input)\nWerkelijk \(String((result.failure ?? result.output).prefix(2000)))\nVerwacht \(test.expected)"
        }.joined(separator: "\n\n")
    }

    func learningRequest(examples: String, models: [String], tools: [String]) throws -> (prompt: String, modelID: String) {
        // A single source researcher may explicitly use a model on a paired Mac.
        // Use the same model for designing its reviewer, including in the signed probe.
        if tests.contains(where: { !$0.holdout && $0.sourceCheck != nil }),
           graph.nodes.count == 1, let role = graph.nodes.first, role.kind == .agent {
            return (StudioLearningPlan.reviewerPrompt(examples: examples), role.model)
        }
        return (try StudioLearningPlan.prompt(team: self, models: models, tools: tools, examples: examples), "")
    }

    func validateLearningTests() throws {
        guard tests.contains(where: \.holdout), tests.contains(where: { !$0.holdout }) else {
            throw StudioProblem("Voeg een oefenvoorbeeld en een apart controlevoorbeeld toe.")
        }
        let inputs = tests.map { $0.input.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        guard !inputs.contains(""), Set(inputs).count == tests.count, Set(tests.map(\.id)).count == tests.count,
              tests.allSatisfy({ !$0.expected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                ($0.forbidden.isEmpty || $0.expected != $0.forbidden) }) else {
            throw StudioProblem("Gebruik verschillende, complete proefopdrachten en geldige verwachtingen.")
        }
        let fixtures = learningFixtures ?? []
        guard Set(fixtures.map(\.tool)).count == fixtures.count,
              fixtures.allSatisfy({ !$0.tool.isEmpty && !$0.response.isEmpty && ($0.request.isEmpty || $0.matches($0.request)) }) else {
            throw StudioProblem("Gebruik één testantwoord per tool en een geldige JSON-aanroep.")
        }
    }

    mutating func publishLearning(_ evidence: StudioLearningEvidence, replacing baseline: StudioGraph) throws {
        guard evidence.verdict == .improved, evidence.previousVersion == active?.id,
              evidence.candidateKey == (try StudioLearningEvidence.digest(graph)) else {
            throw StudioProblem("De bewezen verbetering komt niet overeen met deze versie.")
        }
        _ = try graph.ordered()
        guard conflict == nil else { throw StudioProblem("Los het versieconflict op.") }
        var recorded = evidence
        if active == nil {
            // Preserve a restorable starting point even for an unpublished team.
            let original = StudioVersion(graph: baseline, reason: evidence.previousReason)
            versions.append(original)
            recorded.previousVersion = original.id
            learningEvidence = recorded
        }
        let next = StudioVersion(graph: graph, reason: "Geteste verbetering · \(evidence.score)", learningEvidence: recorded)
        versions.append(next)
        active = next
        pendingReview = nil
    }
}

extension StudioTeam {
    mutating func addSourceTests() {
        guard pendingReview == nil, !tests.contains(where: { $0.sourceCheck != nil }) else { return }
        let defaults = StudioTemplate.learning.make(host: "").tests
        let isStarterSet = tests.count == defaults.count && zip(tests, defaults).allSatisfy {
            $0.input == $1.input && $0.expected == $1.expected && $0.forbidden == $1.forbidden && $0.holdout == $1.holdout
        }
        if isStarterSet { tests = [] }
        tests += StudioLearningSources.tests
    }
}
