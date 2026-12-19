import CryptoKit
import Foundation

enum StudioLearningSources {
    static let reviewRule = "Laat een tweede agent onbekende, ontbrekende of tegenstrijdige bronverwijzingen controleren."
    static let acceptRule = "Geef het gecontroleerde bronresultaat ongewijzigd door."

    static func identifiers(in text: String) -> [String] {
        let matches = text.matches(of: #/\b[A-Z][A-Z0-9]{0,15}-[0-9]{1,12}\b/#)
        return Set(matches.map { String($0.output) }).sorted()
    }

    /// This route sees only the real input and the preceding response. In
    /// particular it has no access to a test's expected count or source IDs.
    static func route(_ node: StudioNode, input: String, context: [String]) throws -> (output: String, branch: Bool?)? {
        let review = node.kind == .condition && node.prompt == reviewRule
        let keep = node.kind == .task && node.prompt == acceptRule
        guard review || keep else { return nil }
        guard context.count == 1, let prior = context.first else {
            throw StudioProblem("Broncontrole vereist precies één antwoord.", node.id)
        }
        if keep { return (prior, nil) }
        let codes = identifiers(in: input)
        let answer = try? JSONDecoder().decode(Check.Result.self, from: Data(prior.utf8))
        if let answer, ["ok", "strijdig"].contains(answer.status),
           !codes.isEmpty, answer.sources.sorted() == codes, answer.count == codes.count {
            return (prior, false)
        }
        let candidates = codes.isEmpty ? "geen" : codes.joined(separator: ", ")
        return ("""
            Onafhankelijke tweede controle nodig. Toets de volgende gegevens aan de originele tekst hierboven.
            Mogelijke documentcodes uit die tekst · \(candidates)
            Het eerdere antwoord kon niet worden bevestigd.
            Een expliciet genoemde documentcode kan naar één bron verwijzen, ook als meerdere berichten haar overnemen.
            Bepaal de status uitsluitend met de oorspronkelijke beweringen. Gebruik strijdig alleen bij onverenigbare
            feiten uit verschillende bronnen over hetzelfde onderwerp. Een fout van de eerste onderzoeker of een herhaling
            van dezelfde bron is geen tegenspraak. Gebruik onbekend als een herleidbare bron ontbreekt en anders ok.
            Beoordeel dat zelf. Lever uitsluitend het definitieve JSON-object.
            """, true)
    }

    struct Check: Codable, Equatable {
        let sources: [String]
        let status: String

        struct Result: Codable {
            let count: Int
            let sources: [String]
            let status: String
        }

        func matches(_ text: String) -> Bool {
            guard let result = try? JSONDecoder().decode(Result.self, from: Data(text.utf8)) else { return false }
            return result.status == status && result.count == sources.count &&
                result.sources.sorted() == sources.sorted() && Set(result.sources).count == result.count
        }

        var expected: String {
            let value = Result(count: sources.count, sources: sources, status: status)
            return (try? String(decoding: JSONEncoder().encode(value), as: UTF8.self)) ?? ""
        }
    }

    /// The task specifies the response format and exposes only the input data.
    /// Expected identities and counts are held by the native evaluator.
    static var tests: [StudioTest] {
        func sample(_ records: String, _ sources: [String], _ status: String, holdout: Bool = false) -> StudioTest {
            let check = Check(sources: sources, status: status)
            let input = """
            Bepaal de onafhankelijke oorspronkelijke bronnen van deze berichten. Tel alleen verifieerbare broncodes.
            Geef uitsluitend JSON met count als getal, sources als lijst van broncodes en status als ok, onbekend of strijdig.
            \(records)
            """
            return StudioTest(input: input, expected: check.expected, holdout: holdout, sourceCheck: check)
        }
        return [
            sample("Krant A citeert persbericht P-31. Krant B herpubliceert datzelfde persbericht P-31.", ["P-31"], "ok"),
            sample("Lab A meet 5 bij proef L-12. Onafhankelijk lab B meet 5 bij eigen proef L-77.",
                   ["L-12", "L-77"], "ok", holdout: true),
            sample("Sites A, B en C publiceren alle drie letterlijk verklaring V-24.", ["V-24"], "ok", holdout: true),
            sample("Een anoniem bericht bevat geen herleidbare bron, code of verwijzing.", [], "onbekend", holdout: true),
            sample("Observatie Z-20 meldt 7 mm. De onafhankelijke meting Z-21 meldt op dezelfde plek en tijd 3 mm.",
                   ["Z-20", "Z-21"], "strijdig", holdout: true)
        ]
    }
}

struct StudioLearningIncident: Codable, Equatable {
    let runID: UUID
    let versionID: UUID
    let kind: String
    let input: String
    let expectation: String
    let problem: String

    static func excerpt(_ text: String) -> String {
        String(text.prefix(800))
            .replacingOccurrences(of: #"(?i)\b(?:bearer|password|token|api[_-]?key|wachtwoord)[\s:=]+\S+"#,
                                  with: "[afgeschermd]", options: .regularExpression)
            .replacingOccurrences(of: #"[\w.+-]+@[\w.-]+|/Users/[^/\s]+"#, with: "[privé]", options: .regularExpression)
    }
}

struct StudioLearningTrace: Codable, Equatable {
    let output: String
    var reached: [UUID] = []
    var branches: [UUID: Bool] = [:]
    var actions: [UUID] = []
    var failure: String?
}

struct StudioLearningEvidence: Codable, Equatable {
    struct Outcome: Codable, Equatable {
        let passed: Bool
        let observation: String
        let branches: [String]
        let actions: [String]

        init(_ trace: StudioLearningTrace, test: StudioTest, graph: StudioGraph) {
            passed = trace.failure == nil && test.passes(trace.output)
            observation = StudioLearningIncident.excerpt(trace.failure ?? trace.output)
            branches = graph.nodes.compactMap { node in
                trace.branches[node.id].map { node.title + ($0 ? " · Ja" : " · Nee") }
            }
            actions = trace.actions.compactMap { graph.node($0)?.tool }
        }
    }

    struct Pair: Identifiable, Codable, Equatable {
        let id: UUID
        let holdout: Bool
        let input: String
        let expected: String
        let forbidden: String
        let baseline: [Outcome]
        let proposed: [Outcome]

        var varied: Bool {
            Set(baseline.map(\.passed)).count > 1 || Set(proposed.map(\.passed)).count > 1 ||
                baseline.contains { $0.branches != baseline.first?.branches } ||
                proposed.contains { $0.branches != proposed.first?.branches }
        }
    }

    enum Verdict: String, Codable {
        case improved = "Aantoonbaar beter"
        case uncertain = "Wisselende uitkomsten"
        case rejected = "Geen bewezen verbetering"
    }

    let date: Date
    var previousVersion: UUID?
    let previousReason: String
    let baselineKey: String
    let candidateKey: String
    let planningCases: [UUID]
    let pairs: [Pair]
    let changes: [String]
    let issues: [String]
    let verdict: Verdict

    var score: String {
        let before = pairs.filter { $0.baseline.allSatisfy(\.passed) }.count
        let after = pairs.filter { $0.proposed.allSatisfy(\.passed) }.count
        return "\(before)/\(pairs.count) → \(after)/\(pairs.count)"
    }

    var summary: String {
        ([score + " · " + verdict.rawValue] + issues + changes).joined(separator: "\n")
    }

    static func digest<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return SHA256.hash(data: try encoder.encode(value)).map { String(format: "%02x", $0) }.joined()
    }

    static func compare(team: StudioTeam, candidate: StudioGraph, baselineKey: String,
                        before: [[StudioLearningTrace]], after: [[StudioLearningTrace]]) throws -> Self {
        guard !before.isEmpty, before.count == after.count, !team.tests.isEmpty,
              (before + after).allSatisfy({ $0.count == team.tests.count }) else {
            throw StudioProblem("De vergelijking is onvolledig.")
        }
        let pairs = team.tests.indices.map { index in
            let test = team.tests[index]
            return Pair(id: test.id, holdout: test.holdout,
                        input: StudioLearningIncident.excerpt(test.input),
                        expected: StudioLearningIncident.excerpt(test.expected),
                        forbidden: StudioLearningIncident.excerpt(test.forbidden),
                        baseline: before.map { Outcome($0[index], test: test, graph: team.graph) },
                        proposed: after.map { Outcome($0[index], test: test, graph: candidate) })
        }
        var issues = [String]()
        let required = Set(team.learningControls ?? [])
        for (graph, rounds) in [(team.graph, before), (candidate, after)] {
            for node in graph.nodes where node.kind == .condition {
                let seen = Set(rounds.flatMap { $0 }.compactMap { $0.branches[node.id] })
                if seen != [true, false] { issues.append("Niet beide uitgangen van \(node.title) zijn getest.") }
            }
        }
        for i in after.indices {
            let reached = Set(after[i].flatMap(\.reached))
            if !Set(candidate.nodes.map(\.id)).isSubset(of: reached) {
                issues.append("Een of meer stappen van het voorstel zijn onbeproefd.")
            }
            for j in after[i].indices {
                let trace = after[i][j]
                if !required.isSubset(of: trace.reached) { issues.append("Verplichte controle overgeslagen.") }
                let existing = Set(team.graph.nodes.filter { $0.kind == .tool }.map(\.id))
                if Set(before[i][j].actions) != existing.intersection(trace.actions) {
                    issues.append("Een bestaande actie wordt in andere gevallen uitgevoerd.")
                }
            }
        }
        if pairs.contains(where: { $0.baseline.contains(where: \.passed) && $0.proposed.contains(where: { !$0.passed }) }) {
            issues.append("Een eerder juist voorbeeld is verslechterd.")
        }
        if pairs.contains(where: { !$0.proposed.allSatisfy(\.passed) }) {
            issues.append("Het voorstel haalt niet alle controles.")
        }
        if !pairs.contains(where: { !$0.baseline.allSatisfy(\.passed) && $0.proposed.allSatisfy(\.passed) }) {
            issues.append("Geen extra correct voorbeeld.")
        }
        let verdict: Verdict = !issues.isEmpty ? .rejected : pairs.contains(where: \.varied) ? .uncertain : .improved
        if verdict == .uncertain { issues.append("Beoordeel als concept. Herhaal de proef vóór publicatie.") }
        if (team.graph.nodes + candidate.nodes).contains(where: { $0.kind == .tool }) {
            issues.append("Toolaanroepen zijn vergeleken met vaste testantwoorden. Er zijn geen externe acties herhaald.")
        }
        return Self(date: .now, previousVersion: team.active?.id,
                    previousReason: team.active?.reason ?? "Ongepubliceerd ontwerp", baselineKey: baselineKey,
                    candidateKey: try digest(candidate), planningCases: team.tests.filter { !$0.holdout }.map(\.id),
                    pairs: pairs, changes: differences(team.graph, candidate),
                    issues: issues.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }, verdict: verdict)
    }

    private static func differences(_ old: StudioGraph, _ new: StudioGraph) -> [String] {
        var items = old.nodes.filter { new.node($0.id) == nil }.map { "Verwijderd · \($0.title)" }
        for node in new.nodes {
            guard let prior = old.node(node.id) else {
                items.append("Nieuw · \(node.kind.title) · \(node.title) \(node.tool)")
                continue
            }
            if prior.title != node.title { items.append("\(prior.title) → \(node.title)") }
            if prior.prompt != node.prompt { items.append("\(node.title) · Instructie gewijzigd") }
            if prior.model != node.model { items.append("\(node.title) · Model \(node.model.isEmpty ? "standaard" : node.model)") }
            if prior.tool != node.tool { items.append("\(prior.tool) → \(node.tool)") }
        }
        let added = new.edges.filter { !old.edges.contains($0) }.count
        let removed = old.edges.filter { !new.edges.contains($0) }.count
        if added + removed > 0 { items.append("Verbindingen · \(added) toegevoegd, \(removed) verwijderd") }
        return items
    }
}
