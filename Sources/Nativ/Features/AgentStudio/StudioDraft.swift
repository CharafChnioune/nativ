import Foundation

/// A deterministic write_file request. The usual folder, approval, budget and verification checks still apply.
enum StudioDraft {
    static func arguments(_ node: StudioNode, run: StudioRun?) throws -> String? {
        let parts = node.prompt.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        guard node.tool == "write_file", parts.first == "/bewaar" else { return nil }
        guard let run, parts.count == 2, parts[1].utf8.count <= 100,
              parts[1].hasSuffix(".md"), parts[1].count > 3,
              parts[1].dropLast(3).allSatisfy({ $0.isLetter || $0.isNumber || "-_ ".contains($0) }) else {
            throw StudioProblem("Gebruik /bewaar Naam.md met een eenvoudige bestandsnaam.", node.id)
        }
        let incoming = run.graph.edges.filter { $0.to == node.id }
        guard incoming.count == 1, let edge = incoming.first, run.graph.node(edge.from)?.kind == .agent,
              let draft = run.steps[edge.from], draft.phase == .done, edge.branch == nil || edge.branch == draft.branch,
              !draft.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw StudioProblem("Verbind één afgeronde schrijver rechtstreeks met dit bewaarblok.", node.id)
        }
        // Never ask the model to reconstruct a finished draft. A new run gets a new file.
        let name = String(parts[1].dropLast(3)) + "-\(run.id.uuidString.prefix(12)).md"
        let parents = run.graph.predecessors(of: node.id)
        let sources = run.graph.nodes.filter { parents.contains($0.id) && $0.tool == PublicSourceTool.name }
        var content = draft.output
        if !sources.isEmpty {
            var citations = [String](), warnings = [String]()
            for source in sources {
                guard let step = run.steps[source.id], step.phase == .done else {
                    warnings.append("Bronstap niet afgerond.")
                    continue
                }
                let lines = step.output.components(separatedBy: .newlines)
                let links = lines.filter { $0.contains("](https://") && $0.contains(" · versie ") }
                for link in links where !citations.contains(link) { citations.append(link) }
                if links.isEmpty || step.output.contains("Actualiteit niet bevestigd")
                    || step.output.contains("Ontbrekende verwijzingen") || step.output.contains("Hercontrole nodig")
                    || step.output.contains("[Ingekort.") {
                    warnings.append("Onvoldoende actuele informatie bij \(source.title).")
                }
            }
            var coverage = [String]()
            for step in run.graph.nodes where parents.contains(step.id) && step.tool == StudioDossier.name {
                guard let dossier = run.steps[step.id], dossier.phase == .done,
                      let header = dossier.output.split(separator: "\n").first,
                      let numbers = header.firstMatch(of: #/ · totaal (?:minstens )?\d+ · volledig gelezen \d+ · deels gelezen \d+ · onleesbaar \d+ · overgeslagen \d+ · meer resultaten (?:nee|ja|onbekend)/#) else {
                    warnings.append("Dossierdekking niet bevestigd.")
                    continue
                }
                coverage.append("> Dossier" + numbers.0)
                if dossier.output.contains("Kennishiaten ·") || !numbers.0.hasSuffix("meer resultaten nee") {
                    warnings.append("Het dossier is onvolledig beoordeeld.")
                }
            }
            var notice = "> **Concept voor beoordeling** · Geen besluit, vrijgave of opdrachtverlening."
            if !coverage.isEmpty { notice += "\n" + coverage.joined(separator: "\n") }
            if !warnings.isEmpty { notice += "\n> **Hercontrole nodig.** " + warnings.joined(separator: " ") }
            content = notice + "\n\n" + content
            if !citations.isEmpty {
                content += "\n\n---\n\n## Geraadpleegde bronfragmenten\n\n"
                    + "Dit zijn de zoekresultaten van deze uitvoering. Controleer per conclusie de toepasselijkheid.\n\n"
                    + citations.map { "- " + $0 }.joined(separator: "\n") + "\n"
            }
        }
        let payload = try JSONSerialization.data(withJSONObject: ["path": name, "content": content],
                                                 options: [.sortedKeys, .withoutEscapingSlashes])
        guard payload.count <= 256 * 1024 else {
            throw StudioProblem("Het concept is te groot voor één schrijfactie. Splits het in hoofdstukken.", node.id)
        }
        return String(decoding: payload, as: UTF8.self)
    }
}
