import Foundation

enum StudioTiming: String, CaseIterable {
    case once = "Alleen nu", both = "Nu en voortaan", later = "Volgende keer"

    static func parse(_ text: String) -> Self {
        let s = text.lowercased()
        if s.contains("volgende keer") || s.contains("vanaf morgen") { return .later }
        if s.contains("voortaan") || s.contains("altijd") { return .both }
        return .once
    }
}

struct StudioChange {
    let runID: UUID
    let previous: String
    let active: StudioVersion?
    let draft: StudioGraph
    let applied: StudioGraph
    let publishedID: UUID?
    let instruction: String
    let timing: StudioTiming
}

extension StudioStore {
    func chatRequest(_ text: String) {
        let words = text.lowercased()
        if words.hasPrefix("start ") || words.hasPrefix("voer uit ") {
            let input = words.hasPrefix("start ") ? String(text.dropFirst(6)) : String(text.dropFirst(9))
            start(simulated: false, input: input)
        } else if let value = current, !value.finished, !words.hasPrefix("ontwerp ") {
            steer(text, value: value, timing: StudioTiming.parse(text))
        } else { design(text) }
    }

    func steer(_ text: String, value: StudioRun, timing: StudioTiming) {
        guard let team = selectedTeam, value.team == team.id, !value.finished, value.host == StudioSync.nodeID else {
            message = "Kies een lopende opdracht op deze Mac."
            return
        }
        var future = team.active?.graph ?? value.graph
        var draft = team.graph
        var published: UUID?
        if timing != .once {
            let candidates = future.nodes.filter { $0.kind == .agent || $0.kind == .task }
            let named = candidates.filter { text.localizedCaseInsensitiveContains($0.title) }
            let target = named.first ?? candidates.first(where: { $0.id == activeSelection }) ?? candidates.last
            guard let target, let index = future.nodes.firstIndex(where: { $0.id == target.id }),
                  let draftIndex = draft.nodes.firstIndex(where: { $0.id == target.id }), team.conflict == nil else {
                message = "Kies de agent die deze instructie moet bewaren."
                return
            }
            future.nodes[index].prompt += "\n" + text
            draft.nodes[draftIndex].prompt += "\n" + text
            let version = StudioVersion(graph: future, reason: "Instructie voor \(target.title)")
            published = version.id
            change { team in
                team.graph = draft
                team.active = version
                team.versions.append(version)
                if team.learning != .off {
                    team.learningIncident = .init(runID: value.id, versionID: value.version.id, kind: "Correctie",
                        input: StudioLearningIncident.excerpt(value.input), expectation: "",
                        problem: StudioLearningIncident.excerpt(text))
                }
            }
        }
        if timing != .later {
            update(value.id) { $0.instructions += "\n" + text }
        }
        steering = StudioChange(runID: value.id, previous: value.instructions, active: team.active,
                                draft: team.graph, applied: draft, publishedID: published,
                                instruction: text, timing: timing)
        panel = "Uitvoering"
    }

    func revertSteering() {
        guard let steering, let value = run(steering.runID), value.team == selected else { return }
        if steering.timing != .once {
            guard let team = selectedTeam, team.active?.id == steering.publishedID,
                  let draft = try? team.graph.merging(steering.draft, since: steering.applied) else {
                message = "Een nieuwere bewerking raakt deze instructie. Vergelijk de versies."
                return
            }
            change { team in
                team.graph = draft
                team.active = steering.active
                if team.active == nil { team.schedule.enabled = false }
            }
        }
        if steering.timing != .later {
            update(value.id) { $0.instructions = steering.previous }
        }
        self.steering = nil
    }

    func design(_ request: String) {
        let text = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !preparing else { return }
        if selectedTeam == nil {
            var team = StudioTemplate.empty.make(host: StudioSync.nodeID)
            team.title = String(text.prefix(48))
            team.input = text
            create(team)
        }
        guard let team = selectedTeam else { return }
        guard proposal == nil else {
            message = "Kies eerst Toepassen of Afwijzen bij het openstaande voorstel."
            panel = "Ontwerp"
            return
        }
        prompt = ""
        panel = "Ontwerp"
        let s = text.lowercased()
        if s.hasPrefix("noem ") || s.hasPrefix("hernoem ") {
            var next = team.graph
            let matches = next.nodes.indices.filter { s.contains(next.nodes[$0].title.lowercased()) }
            if matches.count == 1, let index = matches.first,
               let range = text.range(of: next.nodes[index].title, options: .caseInsensitive) {
                let name = String(text[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: #"^(naar |in )"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"'‘’."))
                if !name.isEmpty {
                    next.nodes[index].title = name
                    selection = [next.nodes[index].id]
                    edit(next)
                    return
                }
            }
        }
        if s.contains("recht") || s.contains("toegang") {
            if let node = team.graph.nodes.first(where: { s.contains($0.title.lowercased()) }) { selection = [node.id] }
            inspector = true
            message = "Leg toegangsregels zelf vast bij het geselecteerde blok."
            return
        }
        preparing = true
        let tools = definitions.map(\.function.name).joined(separator: ", ")
        Task {
            defer { preparing = false }
            do {
                let current = team.graph.nodes.enumerated().map { index, node in
                    "\(index) \(node.kind.rawValue) \(node.title): \(node.prompt) \(node.tool)"
                }.joined(separator: "\n")
                let prompt = """
                Ontwerp of wijzig een werkstroom. Antwoord uitsluitend met JSON, zonder codeblok.
                {"steps":[{"title":"Onderzoeker","prompt":"Controleer bronnen","existing":0,"after":[]}]}
                Gebruik voor bestaande blokken hun originele index als existing. Laat existing weg voor nieuwe.
                Geef alle stappen. Gebruik after voor indices van eerdere stappen in de nieuwe lijst.
                Optioneel tool met exact een van deze namen: \(tools). Nieuwe blokken zijn anders agenten.
                Huidig ontwerp:
                \(current)
                Opdracht: \(text)
                """
                let answer = try await completion(prompt, modelID: "").content
                let graph = try StudioDesign.decode(answer, original: team.graph, host: StudioSync.nodeID)
                guard team.id == selected else { return }
                proposal = StudioProposal(teamID: team.id, original: team.graph, graph: graph, reason: text)
            } catch { report(error) }
        }
    }

    func applyProposal() {
        guard let proposal, let team = selectedTeam, team.id == proposal.teamID else { return }
        do {
            if let tested = proposal.testedRevision, tested != team.revision {
                throw StudioProblem("Het team is gewijzigd. Voer de vergelijking opnieuw uit.")
            }
            if proposal.testedRevision != nil {
                try acceptLearningProposal(proposal, team: team)
            } else {
                let merged = try team.graph.merging(proposal.graph, since: proposal.original)
                _ = try merged.ordered()
                // Edited proposals are drafts. Their previous test evidence no longer applies.
                edit(merged)
                dismissProposal()
            }
        } catch { report(error) }
    }

}

struct StudioDesign: Decodable {
    struct Step: Decodable {
        let title: String
        let prompt: String
        let existing: Int?
        let after: [Int]?
        let tool: String?
    }
    let steps: [Step]

    static func decode(_ text: String, original: StudioGraph, host: String) throws -> StudioGraph {
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start < end,
              let plan = try? JSONDecoder().decode(Self.self, from: Data(text[start...end].utf8)),
              (1...100).contains(plan.steps.count) else { throw StudioProblem("Het model leverde geen geldig ontwerp. Probeer een kortere opdracht.") }
        var result = StudioGraph(mode: original.mode)
        for (i, step) in plan.steps.enumerated() {
            var node: StudioNode
            if let existing = step.existing, original.nodes.indices.contains(existing) {
                node = original.nodes[existing]
                node.title = step.title
                node.prompt = step.prompt
            } else {
                let tool = step.tool ?? ""
                node = StudioNode(kind: tool.isEmpty ? .agent : .tool, title: step.title, prompt: step.prompt,
                                  x: Double(i % 3 * 272 + 48), y: Double(i / 3 * 160 + 80), tool: tool, target: host)
            }
            for parent in step.after ?? (i == 0 ? [] : [i - 1]) {
                guard result.nodes.indices.contains(parent) else { throw StudioProblem("Onbekende verbinding in het voorstel.") }
                let from = result.nodes[parent].id
                let branch = original.edges.first { $0.from == from && $0.to == node.id }?.branch
                result.edges.append(StudioEdge(from: from, to: node.id, branch: branch))
            }
            result.nodes.append(node)
        }
        _ = try result.ordered()
        return result
    }
}
