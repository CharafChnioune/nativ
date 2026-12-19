import Foundation

enum StudioKind: String, Codable, CaseIterable {
    case agent, task, tool, condition

    var title: String {
        switch self {
        case .agent: "Agent"
        case .task: "Taak"
        case .tool: "Tool"
        case .condition: "Voorwaarde"
        }
    }

    var symbol: String {
        switch self {
        case .agent: "person.crop.circle"
        case .task: "checklist"
        case .tool: "wrench.and.screwdriver"
        case .condition: "arrow.triangle.branch"
        }
    }
}

enum StudioMode: String, CaseIterable, Codable {
    case fixed = "Vast", guided = "Deels autonoom", autonomous = "Autonoom"
}

struct StudioNode: Identifiable, Codable, Equatable {
    var id = UUID()
    var kind: StudioKind
    var title: String
    var prompt = ""
    var model = ""
    var x: Double
    var y: Double
    var tool = ""
    var target = "" // Stable installation ID, never inferred from a model response.
    var fixture = ""
    var readsMemory = true
    var mediaProfile: String?
}

struct StudioEdge: Identifiable, Codable, Equatable {
    var id = UUID()
    var from: UUID
    var to: UUID
    var branch: Bool? = nil
}

struct StudioProblem: LocalizedError, Equatable {
    let message: String
    var node: UUID?
    var errorDescription: String? { message }

    init(_ message: String, _ node: UUID? = nil) {
        self.message = message
        self.node = node
    }
}

struct StudioGraph: Codable, Equatable {
    var nodes: [StudioNode] = []
    var edges: [StudioEdge] = []
    var mode: StudioMode = .fixed

    func node(_ id: UUID) -> StudioNode? { nodes.first { $0.id == id } }

    func predecessors(of node: UUID) -> Set<UUID> {
        var todo = [node]
        var seen = Set<UUID>()
        while let current = todo.popLast() {
            for edge in edges where edge.to == current && seen.insert(edge.from).inserted {
                todo.append(edge.from)
            }
        }
        return seen
    }

    func ordered() throws -> [StudioNode] {
        guard !nodes.isEmpty else { throw StudioProblem("Voeg eerst een blok toe.") }
        guard nodes.count <= 500, edges.count <= 2500, Set(nodes.map(\.id)).count == nodes.count,
              Set(edges.map(\.id)).count == edges.count else { throw StudioProblem("Ongeldige of te grote werkstroom.") }
        var deps = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, Set<UUID>()) })
        for edge in edges {
            guard let source = node(edge.from), deps[edge.to] != nil,
                  deps[edge.to]?.insert(edge.from).inserted == true,
                  (source.kind == .condition) == (edge.branch != nil) else {
                throw StudioProblem("Controleer deze verbinding en de Ja/Nee-uitgang.", edge.from)
            }
        }
        var order = [StudioNode]()
        for n in nodes {
            guard !n.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !n.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw StudioProblem("Geef dit blok een naam en opdracht.", n.id)
            }
            if n.kind == .tool && n.tool.isEmpty { throw StudioProblem("Kies een tool voor \(n.title).", n.id) }
            if n.kind == .condition && (deps[n.id]?.isEmpty == true || !edges.contains(where: { $0.from == n.id })) {
                throw StudioProblem("Verbind de invoer en minstens één uitgang van \(n.title).", n.id)
            }
            if nodes.count > 1, deps[n.id]?.isEmpty == true, !edges.contains(where: { $0.from == n.id }) {
                throw StudioProblem("Verbind het losse blok \(n.title).", n.id)
            }
        }
        while !deps.isEmpty {
            guard let next = nodes.first(where: { deps[$0.id]?.isEmpty == true }) else {
                throw StudioProblem("Doorbreek de lus in je werkstroom.", deps.keys.first)
            }
            order.append(next)
            deps.removeValue(forKey: next.id)
            for edge in edges where edge.from == next.id { deps[edge.to]?.remove(next.id) }
        }
        return order
    }

    // Merge position-only edits while a model is preparing a proposal.
    func merging(_ other: StudioGraph, since base: StudioGraph) throws -> StudioGraph {
        var result = self
        func merge<T: Equatable>(_ a: T, _ b: T, _ original: T) throws -> T {
            if a == original { return b }
            if a == b || b == original { return a }
            throw StudioProblem("Beide versies wijzigen hetzelfde onderdeel. Vergelijk ze voor je verdergaat.")
        }
        result.mode = try merge(mode, other.mode, base.mode)
        for id in Set((base.nodes + other.nodes).map(\.id)) {
            if let original = base.node(id), let mine = node(id), let theirs = other.node(id),
               let index = result.nodes.firstIndex(where: { $0.id == id }) {
                var a = mine, b = theirs
                a.x = original.x; a.y = original.y
                b.x = original.x; b.y = original.y
                var merged = try merge(a, b, original)
                merged.x = try merge(mine.x, theirs.x, original.x)
                merged.y = try merge(mine.y, theirs.y, original.y)
                result.nodes[index] = merged
            } else {
                let merged = try merge(node(id), other.node(id), base.node(id))
                if merged == nil { result.nodes.removeAll { $0.id == id } }
                else if node(id) == nil, let merged { result.nodes.append(merged) }
            }
        }
        result.edges = try merge(edges, other.edges, base.edges)
        return result
    }
}
