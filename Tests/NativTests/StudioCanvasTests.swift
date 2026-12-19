import XCTest

final class StudioCanvasTests: XCTestCase {
    private func block(_ x: Double, _ y: Double, _ kind: StudioKind = .agent) -> StudioNode {
        StudioNode(kind: kind, title: kind.title, prompt: "Test", x: x, y: y)
    }

    func testPinchKeepsWorldPointUnderCursorEvenAtZoomLimits() {
        let view = StudioViewport(center: CGPoint(x: -308, y: 241), size: CGSize(width: 720, height: 480), zoom: 1.15)
        let cursor = CGPoint(x: 86, y: 151)
        let world = view.world(cursor)
        for scale in [0.001, 0.6, 1, 1.44, 80] {
            let zoomed = view.magnified(to: scale, around: cursor)
            XCTAssertTrue(StudioViewport.limits.contains(zoomed.zoom))
            XCTAssertEqual(zoomed.screen(world).x, cursor.x, accuracy: 0.001)
            XCTAssertEqual(zoomed.screen(world).y, cursor.y, accuracy: 0.001)
        }
    }

    func testAutoFitIncludesOneHundredBlocksAndToolbarClearance() {
        let nodes = (0..<100).map { block(Double($0 % 10) * 272, Double($0 / 10) * 142) }
        let size = CGSize(width: 560, height: 420)
        let fitted = StudioViewport(center: .zero, size: size, zoom: 1).fitting(nodes)
        let available = CGRect(origin: .zero, size: size).insetBy(dx: 10, dy: 56)
        for node in nodes {
            let frame = StudioViewport.frame(node)
            XCTAssertTrue(available.contains(fitted.screen(frame.origin)))
            XCTAssertTrue(available.contains(fitted.screen(CGPoint(x: frame.maxX, y: frame.maxY))))
        }
    }

    func testSerpentineRowsAndConditionalPorts() throws {
        let a = block(0, 0), b = block(272, 0), c = block(272, 160, .condition), d = block(0, 160)
        let edges = [StudioEdge(from: a.id, to: b.id), StudioEdge(from: b.id, to: c.id),
                     StudioEdge(from: c.id, to: d.id, branch: false)]
        let graph = StudioGraph(nodes: [a, b, c, d], edges: edges)
        let routes = StudioCanvasRoutes(graph)
        XCTAssertEqual(routes.reversed, [c.id, d.id])
        XCTAssertGreaterThan(routes.outlet(c, branch: false).y, routes.outlet(c, branch: true).y)
        XCTAssertEqual(routes.outlet(c, branch: false).x, c.x)
        XCTAssertEqual(try XCTUnwrap(routes.path(edges[2])).currentPoint, routes.inlet(d))
        XCTAssertEqual(try XCTUnwrap(routes.path(edges[1])).boundingBoxOfPath.minX, routes.inlet(c).x)
    }

    func testRejectsCyclesDuplicatesAndMismatchedBranchesBeforeEditing() {
        let a = block(0, 0), b = block(272, 0, .condition), c = block(544, 0), d = block(544, 160)
        let edges = [StudioEdge(from: a.id, to: b.id), StudioEdge(from: b.id, to: c.id, branch: true)]
        let graph = StudioGraph(nodes: [a, b, c, d], edges: edges)
        for edge in [edges[0], StudioEdge(from: a.id, to: a.id), StudioEdge(from: c.id, to: a.id),
                     StudioEdge(from: b.id, to: c.id, branch: false), StudioEdge(from: b.id, to: d.id),
                     StudioEdge(from: a.id, to: d.id, branch: true), StudioEdge(from: UUID(), to: c.id)] {
            XCTAssertNotNil(StudioCanvasEdit.linkError(edge, in: graph))
        }
        XCTAssertNil(StudioCanvasEdit.linkError(StudioEdge(from: b.id, to: d.id, branch: false), in: graph))
    }

    func testInsertKeepsConditionAndPositionsWithoutReusingAnExistingLink() throws {
        let a = block(0, 0), b = block(272, 0, .condition), c = block(544, 0)
        let edges = [StudioEdge(from: a.id, to: b.id), StudioEdge(from: b.id, to: c.id, branch: false)]
        var graph = StudioGraph(nodes: [a, b, c], edges: edges)
        let added = block(408, 0)
        StudioCanvasEdit.insert(added, on: edges[1].id, in: &graph)
        XCTAssertEqual(Array(graph.nodes.prefix(3)), [a, b, c])
        XCTAssertEqual(graph.edges[1].branch, false)
        XCTAssertEqual(graph.edges[1].to, added.id)
        XCTAssertEqual(graph.edges.last?.from, added.id)
        XCTAssertEqual(graph.edges.last?.to, c.id)
        XCTAssertEqual(try graph.ordered().map(\.id), [a.id, b.id, added.id, c.id])
        let complete = graph
        StudioCanvasEdit.insert(added, on: edges[0].id, in: &graph)
        XCTAssertEqual(graph, complete)
    }

    func testDuplicatingAGroupOnlyCopiesItsInternalConnections() throws {
        let a = block(0, 0), b = block(272, 0, .condition), c = block(544, 0)
        let edges = [StudioEdge(from: a.id, to: b.id), StudioEdge(from: b.id, to: c.id, branch: false)]
        var graph = StudioGraph(nodes: [a, b, c], edges: edges, mode: .guided)
        let copies = StudioCanvasEdit.duplicate([b.id, c.id], in: &graph)
        XCTAssertEqual(copies.count, 2)
        XCTAssertTrue(copies.isDisjoint(with: [a.id, b.id, c.id]))
        XCTAssertEqual(graph.mode, .guided)
        XCTAssertEqual(graph.edges.count, 3)
        let added = try XCTUnwrap(graph.edges.last)
        XCTAssertTrue(copies.contains(added.from) && copies.contains(added.to))
        XCTAssertEqual(added.branch, false)
        XCTAssertEqual(Set(graph.edges.map(\.id)).count, 3)
        XCTAssertEqual(Array(graph.nodes.prefix(3)), [a, b, c])
        XCTAssertFalse(StudioViewport.frame(graph.nodes[3]).intersects(StudioViewport.frame(b)))
    }

    func testAlignAndAddDoNotStackCardsOrMoveUnselectedOnes() {
        let a = block(0, 0), b = block(272, 0), c = block(544, 0)
        var graph = StudioGraph(nodes: [a, b, c])
        StudioCanvasEdit.arrange([a.id, b.id], horizontally: false, in: &graph)
        XCTAssertEqual(graph.nodes[0].x, graph.nodes[1].x)
        XCTAssertEqual(graph.nodes[2], c)
        let newOrigin = StudioCanvasEdit.placement(near: .zero, among: graph.nodes)
        XCTAssertFalse(graph.nodes.contains { StudioViewport.frame($0).intersects(CGRect(origin: newOrigin, size: StudioViewport.card)) })
        StudioCanvasEdit.arrange([a.id, b.id], horizontally: true, in: &graph)
        XCTAssertEqual(graph.nodes[0].y, graph.nodes[1].y)
        XCTAssertFalse(StudioViewport.frame(graph.nodes[0]).intersects(StudioViewport.frame(graph.nodes[1])))
    }
}
