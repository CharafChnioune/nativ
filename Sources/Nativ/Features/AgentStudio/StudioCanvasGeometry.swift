import Foundation
import CoreGraphics

/// Node positions are top-left points in the document. Pan and zoom are local to the Mac.
struct StudioViewport {
    static let card = CGSize(width: 208, height: 92)
    static let limits = 0.08...2.0

    var center: CGPoint
    var size: CGSize
    var zoom: Double

    func world(_ point: CGPoint) -> CGPoint {
        CGPoint(x: center.x + (point.x - size.width / 2) / zoom,
                y: center.y + (point.y - size.height / 2) / zoom)
    }

    func screen(_ point: CGPoint) -> CGPoint {
        CGPoint(x: (point.x - center.x) * zoom + size.width / 2,
                y: (point.y - center.y) * zoom + size.height / 2)
    }

    func magnified(to requested: Double, around point: CGPoint) -> Self {
        var next = self
        next.zoom = max(Self.limits.lowerBound, min(Self.limits.upperBound, requested))
        let fixed = world(point)
        let shifted = next.world(point)
        next.center.x += fixed.x - shifted.x
        next.center.y += fixed.y - shifted.y
        return next
    }

    func fitting(_ nodes: [StudioNode]) -> Self {
        let bounds = nodes.reduce(CGRect.null) { $0.union(Self.frame($1)) }
        guard !bounds.isNull else { return Self(center: .zero, size: size, zoom: 1) }
        let turns: CGFloat = bounds.height > Self.card.height ? 96 : 0
        let scale = min((size.width - 44) / (bounds.width + turns), (size.height - 140) / bounds.height)
        return Self(center: CGPoint(x: bounds.midX, y: bounds.midY),
                    size: size, zoom: max(Self.limits.lowerBound, min(1, scale)))
    }

    static func frame(_ node: StudioNode) -> CGRect {
        CGRect(origin: CGPoint(x: node.x, y: node.y), size: card)
    }

}

/// A row of blocks can run in either direction. Turn the ports around together
/// when the flow returns on the next row, avoiding overlapping cables.
struct StudioCanvasRoutes {
    private let nodes: [UUID: StudioNode]
    private(set) var reversed = Set<UUID>()

    init(_ graph: StudioGraph) {
        nodes = Dictionary(graph.nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var forward = Set<UUID>()
        for edge in graph.edges {
            guard let a = nodes[edge.from], let b = nodes[edge.to],
                  abs(a.y - b.y) < StudioViewport.card.height else { continue }
            if b.x < a.x { reversed.formUnion([a.id, b.id]) }
            else { forward.formUnion([a.id, b.id]) }
        }
        reversed.subtract(forward)
    }

    func inlet(_ node: StudioNode) -> CGPoint {
        let rect = StudioViewport.frame(node)
        return CGPoint(x: reversed.contains(node.id) ? rect.maxX : rect.minX, y: rect.midY)
    }

    func outlet(_ node: StudioNode, branch: Bool?) -> CGPoint {
        let rect = StudioViewport.frame(node)
        return CGPoint(x: reversed.contains(node.id) ? rect.minX : rect.maxX,
                       y: rect.midY + (branch.map { $0 ? -18.0 : 18.0 } ?? 0))
    }

    func path(_ edge: StudioEdge) -> CGPath? {
        guard let a = nodes[edge.from], let b = nodes[edge.to] else { return nil }
        return path(from: a, branch: edge.branch, to: inlet(b), reverseEnd: reversed.contains(b.id))
    }

    func path(from node: StudioNode, branch: Bool?, to end: CGPoint, reverseEnd: Bool) -> CGPath {
        let start = outlet(node, branch: branch)
        let path = CGMutablePath()
        path.move(to: start)
        let exit: CGFloat = reversed.contains(node.id) ? -1 : 1
        let entry: CGFloat = reverseEnd ? -1 : 1
        let distance = (end.x - start.x) * exit
        let sameRow = abs(start.y - end.y) < StudioViewport.card.height + 28
        let skip = distance > StudioViewport.card.width && sameRow
        if entry == exit && (distance < 8 || skip) {
            let y = sameRow ? min(start.y, end.y) - StudioViewport.card.height / 2 - 30 : (start.y + end.y) / 2
            let a = CGPoint(x: start.x + 28 * exit, y: y)
            let b = CGPoint(x: end.x - 28 * entry, y: y)
            let bend: CGFloat = skip ? -16 : 28
            path.addCurve(to: a, control1: CGPoint(x: a.x, y: start.y),
                          control2: CGPoint(x: a.x + exit * bend, y: y))
            path.addLine(to: b)
            path.addCurve(to: end, control1: CGPoint(x: b.x - entry * bend, y: y),
                          control2: CGPoint(x: b.x, y: end.y))
        } else {
            let reach = entry == exit ? max(22, min(132, distance / 2)) : 56
            path.addCurve(to: end, control1: CGPoint(x: start.x + exit * reach, y: start.y),
                          control2: CGPoint(x: end.x - entry * reach, y: end.y))
        }
        return path
    }
}

enum StudioCanvasEdit {
    /// A toolbar click should never hide the new card underneath an existing one.
    static func placement(near point: CGPoint, among nodes: [StudioNode]) -> CGPoint {
        var box = CGRect(origin: point, size: StudioViewport.card)
        let occupied = nodes.map { StudioViewport.frame($0).insetBy(dx: -16, dy: -16) }
        for _ in 0...nodes.count {
            guard occupied.contains(where: { $0.intersects(box) }) else { break }
            box.origin.y += StudioViewport.card.height + 32
        }
        return box.origin
    }

    /// One edit preserves existing card positions and the upstream condition.
    /// A newly inserted condition sends its positive result along the original route.
    static func insert(_ node: StudioNode, on edgeID: UUID, in graph: inout StudioGraph) {
        guard let index = graph.edges.firstIndex(where: { $0.id == edgeID }),
              !graph.edges.contains(where: { $0.from == node.id || $0.to == node.id }) else { return }
        let target = graph.edges[index].to
        let occupied = graph.nodes.filter { $0.id != node.id }
        let point = placement(near: StudioViewport.frame(node).origin, among: occupied)
        var inserted = node
        inserted.x = point.x
        inserted.y = point.y
        if let position = graph.nodes.firstIndex(where: { $0.id == node.id }) {
            graph.nodes[position] = inserted
        } else {
            graph.nodes.append(inserted)
        }
        graph.edges[index].to = node.id
        graph.edges.append(StudioEdge(from: node.id, to: target, branch: node.kind == .condition ? true : nil))
    }

    static func linkError(_ edge: StudioEdge, in graph: StudioGraph) -> String? {
        guard let source = graph.nodes.first(where: { $0.id == edge.from }),
              graph.nodes.contains(where: { $0.id == edge.to }) else {
            return "Dit blok bestaat niet meer."
        }
        guard (source.kind == .condition) == (edge.branch != nil) else {
            return "Kies voor een voorwaarde de uitgang Ja of Nee."
        }
        if graph.edges.contains(where: { $0.from == edge.from && $0.to == edge.to }) {
            return "Deze verbinding bestaat al."
        }
        let outgoing = Dictionary(grouping: graph.edges, by: \.from)
        var pending = [edge.to]
        var seen = Set<UUID>()
        while let id = pending.popLast() {
            if id == edge.from { return "Deze verbinding zou een onbeperkte lus maken." }
            guard seen.insert(id).inserted else { continue }
            pending.append(contentsOf: (outgoing[id] ?? []).map(\.to))
        }
        return nil
    }

    static func duplicate(_ ids: Set<UUID>, in graph: inout StudioGraph) -> Set<UUID> {
        let originals = graph.nodes.filter { ids.contains($0.id) }
        guard !originals.isEmpty else { return [] }
        var copies: [UUID: UUID] = [:]
        let bounds = originals.reduce(CGRect.null) { $0.union(StudioViewport.frame($1)) }
        let occupied = graph.nodes.map { StudioViewport.frame($0).insetBy(dx: -12, dy: -12) }
        var dy = bounds.height + 32
        for _ in 0...graph.nodes.count {
            guard occupied.contains(where: { $0.intersects(bounds.offsetBy(dx: 0, dy: dy)) }) else { break }
            dy += bounds.height + 32
        }
        for var node in originals {
            let newID = UUID()
            copies[node.id] = newID
            node.id = newID
            node.y += dy
            node.title += " (kopie)"
            graph.nodes.append(node)
        }
        let internalLinks = graph.edges.compactMap { edge -> StudioEdge? in
            guard let from = copies[edge.from], let to = copies[edge.to] else { return nil }
            return StudioEdge(from: from, to: to, branch: edge.branch)
        }
        graph.edges.append(contentsOf: internalLinks)
        return Set(copies.values)
    }

    static func arrange(_ ids: Set<UUID>, horizontally: Bool, in graph: inout StudioGraph) {
        let key: KeyPath<StudioNode, Double> = horizontally ? \.x : \.y
        let indices = graph.nodes.indices.filter { ids.contains(graph.nodes[$0].id) }
            .sorted { graph.nodes[$0][keyPath: key] < graph.nodes[$1][keyPath: key] }
        let bounds = indices.reduce(CGRect.null) { $0.union(StudioViewport.frame(graph.nodes[$1])) }
        for (n, index) in indices.enumerated() {
            graph.nodes[index].x = bounds.minX + (horizontally ? Double(n) * (StudioViewport.card.width + 64) : 0)
            graph.nodes[index].y = bounds.minY + (horizontally ? 0 : Double(n) * (StudioViewport.card.height + 50))
        }
    }
}
