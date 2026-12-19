import AppKit
import SwiftUI

struct StudioCanvas: View {
    let graph: StudioGraph
    @Binding var selection: Set<UUID>
    @Binding var zoom: Double
    let statuses: [UUID: String]
    let onEdit: (StudioGraph) -> Void
    let onAdd: (StudioKind, CGPoint) -> Void
    let onError: (String) -> Void
    var insertionHost: String? = nil

    private struct Outlet {
        let id: UUID
        let branch: Bool?
    }

    private enum Drag {
        case cards(Set<UUID>)
        case connect
        case pan(CGPoint)
        case marquee(Set<UUID>)
    }

    @State private var center = CGPoint.zero
    @State private var size = CGSize.zero
    @State private var drag: Drag?
    @State private var start = CGPoint.zero
    @State private var pointer = CGPoint.zero
    @State private var pending: Outlet?
    @State private var edgeID: UUID?
    @State private var multiple = false

    private var viewport: StudioViewport {
        StudioViewport(center: center, size: size, zoom: max(StudioViewport.limits.lowerBound, min(2, zoom)))
    }

    private var marquee: CGRect {
        CGRect(x: min(start.x, pointer.x), y: min(start.y, pointer.y),
               width: abs(start.x - pointer.x), height: abs(start.y - pointer.y))
    }

    /// During a drag, only the canvas changes. The document and undo stack see
    /// one position edit on mouse-up, on top of any unrelated inspector edits.
    private var previewGraph: StudioGraph {
        guard case .cards(let ids) = drag else { return graph }
        var copy = graph
        for index in copy.nodes.indices where ids.contains(copy.nodes[index].id) {
            copy.nodes[index].x += (pointer.x - start.x) / viewport.zoom
            copy.nodes[index].y += (pointer.y - start.y) / viewport.zoom
        }
        return copy
    }

    private func previewLink(_ routes: StudioCanvasRoutes) -> CGPath? {
        guard case .connect = drag, let pending, let source = graph.node(pending.id) else { return nil }
        return routes.path(from: source, branch: pending.branch, to: viewport.world(pointer),
                           reverseEnd: routes.reversed.contains(source.id))
    }

    var body: some View {
        GeometryReader { proxy in
            let drawing = previewGraph
            let routes = StudioCanvasRoutes(drawing)
            let compact = drawing.nodes.count > 24 && viewport.zoom < 0.6
            ZStack {
                StudioCanvasDrawing(viewport: viewport, routes: routes, edges: graph.edges, selected: selection,
                                    selectedEdge: edgeID, preview: previewLink(routes),
                                    overview: compact ? drawing.nodes : [], statuses: statuses)
                if graph.nodes.isEmpty {
                    ContentUnavailableView {
                        Label("Begin met een blok", systemImage: "square.on.square.dashed")
                    } description: {
                        Text("Klik hierboven op een blok of sleep het naar je werkstroom.")
                    }
                }
                if compact {
                    Color.clear.accessibilityChildren {
                        ForEach(drawing.nodes) { node in
                            Button(node.title) { choose(node.id) }
                                .accessibilityValue(statuses[node.id] ?? node.kind.title)
                                .accessibilityAddTraits(selection.contains(node.id) ? .isSelected : [])
                                .accessibilityAction(named: "Selectie uitbreiden") { toggle(node.id) }
                        }
                    }
                } else {
                    ForEach(visible(drawing.nodes)) { node in
                        card(node, reversed: routes.reversed.contains(node.id))
                    }
                }
                if case .marquee = drag {
                    Rectangle().fill(Color.accentColor.opacity(0.12))
                        .border(Color.accentColor)
                        .frame(width: marquee.width, height: marquee.height)
                        .position(x: marquee.midX, y: marquee.midY)
                }
                StudioCanvasInput(press: press, move: move, release: release, pan: pan, magnify: magnify,
                                  key: key, selectAll: selectAll)
                    .accessibilityHidden(true)
                    .dropDestination(for: String.self) { payload, point in
                        guard let item = payload.first,
                              let kind = StudioKind.allCases.first(where: { token($0) == item }) else { return false }
                        add(kind, at: point)
                        return true
                    }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .clipped()
            .overlay(alignment: .top) { palette.padding(.top, 12) }
            .overlay(alignment: .bottom) { controls.padding(.bottom, 12) }
            .onChange(of: proxy.size, initial: true) { _, value in
                let previous = viewport.fitting(graph.nodes)
                let initial = size == .zero
                size = value
                if initial, value.width > 0, value.height > 0 { frameGraph() }
                else if previous.center == center && previous.zoom == zoom { fit() }
            }
        }
        .onChange(of: graph.nodes.map(\.id)) { old, new in
            if Set(old).isDisjoint(with: new) { frameGraph() }
            if let pending, !new.contains(pending.id) { self.pending = nil }
        }
        .onChange(of: graph.edges) {
            if let edgeID, !graph.edges.contains(where: { $0.id == edgeID }) { self.edgeID = nil }
        }
        .onChange(of: selection) {
            if !selection.isEmpty { edgeID = nil }
            if drag == nil { revealSelection() }
        }
    }

    private func visible(_ nodes: [StudioNode]) -> [StudioNode] {
        let bounds = CGRect(origin: viewport.world(.zero), size: CGSize(
            width: size.width / viewport.zoom, height: size.height / viewport.zoom))
        return nodes.filter { bounds.insetBy(dx: -16, dy: -16).intersects(StudioViewport.frame($0)) }
    }

    private func card(_ node: StudioNode, reversed: Bool) -> some View {
        let rect = StudioViewport.frame(node)
        let point = viewport.screen(CGPoint(x: rect.midX, y: rect.midY))
        return StudioCanvasCard(node: node, selected: selection.contains(node.id), status: statuses[node.id],
                                scale: viewport.zoom, linking: pending != nil && pending?.id != node.id,
                                reversed: reversed)
            .position(point)
            .accessibilityAction { choose(node.id) }
            .accessibilityAction(named: "Selectie uitbreiden") { toggle(node.id) }
            .accessibilityAction(named: "Dupliceer") { duplicate([node.id]) }
            .accessibilityAction(named: "Verwijder") { remove([node.id]) }
    }

    private func frameGraph() {
        cancel()
        let fit = viewport.fitting(graph.nodes)
        center = fit.center
        if zoom == 0.9 || zoom == 1 { zoom = fit.zoom }
        revealSelection()
    }

    private func revealSelection() {
        let selected = graph.nodes.filter { selection.contains($0.id) }
        guard !selected.isEmpty else { return }
        let target = viewport.fitting(selected).center
        if !CGRect(origin: .zero, size: size).insetBy(dx: 42, dy: 76).contains(viewport.screen(target)) {
            center = target
        }
    }

    private func press(_ point: CGPoint, extend: Bool) {
        start = point
        pointer = point
        edgeID = nil
        let world = viewport.world(point)
        if let source = outlet(at: world) {
            begin(source)
            drag = .connect
        } else if let id = cardID(at: world) {
            if let pending {
                connect(pending, to: id)
            } else {
                if multiple || extend { toggle(id) }
                else if !selection.contains(id) { selection = [id] }
                if selection.contains(id) { drag = .cards(selection) }
            }
        } else if let id = edge(at: world) {
            cancel()
            edgeID = id
            selection = []
        } else {
            pending = nil
            if multiple || extend {
                drag = .marquee(selection)
            } else {
                drag = .pan(center)
            }
        }
    }

    private func move(_ point: CGPoint) {
        pointer = point
        switch drag {
        case .pan(let origin):
            center = CGPoint(x: origin.x - (point.x - start.x) / viewport.zoom,
                             y: origin.y - (point.y - start.y) / viewport.zoom)
        case .marquee(let existing):
            let region = CGRect(origin: viewport.world(marquee.origin),
                                size: CGSize(width: marquee.width / viewport.zoom, height: marquee.height / viewport.zoom))
            selection = existing.union(graph.nodes.filter { region.intersects(StudioViewport.frame($0)) }.map(\.id))
        default: break
        }
    }

    private func release(_ point: CGPoint) {
        defer { drag = nil }
        let moved = hypot(point.x - start.x, point.y - start.y) > 3
        if moved { move(point) }
        switch drag {
        case .connect where moved:
            if let pending, let id = cardID(at: viewport.world(point)) {
                connect(pending, to: id)
            } else { pending = nil }
        case .cards(let ids) where moved:
            var updated = previewGraph
            if ids.count == 1, let id = ids.first, let node = updated.node(id),
               let edge = edge(at: viewport.world(point)) {
                StudioCanvasEdit.insert(node, on: edge, in: &updated)
            }
            if updated != graph { onEdit(updated) }
        case .pan where !moved, .marquee where !moved:
            selection = []
        default: break
        }
    }

    private func cardID(at point: CGPoint) -> UUID? {
        graph.nodes.last { StudioViewport.frame($0).insetBy(dx: -10, dy: -5).contains(point) }?.id
    }

    private func outlet(at point: CGPoint) -> Outlet? {
        let routes = StudioCanvasRoutes(graph)
        for node in graph.nodes.reversed() {
            for branch: Bool? in (node.kind == .condition ? [true, false] : [nil]) {
                let port = routes.outlet(node, branch: branch)
                if hypot(port.x - point.x, port.y - point.y) < min(17, 12 / viewport.zoom) {
                    return Outlet(id: node.id, branch: branch)
                }
            }
        }
        return nil
    }

    private func edge(at point: CGPoint) -> UUID? {
        let routes = StudioCanvasRoutes(graph)
        return graph.edges.last { link in
            guard let path = routes.path(link) else { return false }
            return path.copy(strokingWithWidth: 12 / viewport.zoom, lineCap: .round,
                             lineJoin: .round, miterLimit: 1).contains(point)
        }?.id
    }

    private func begin(_ source: Outlet) {
        selection = [source.id]
        pending = source
        if let node = graph.node(source.id) {
            pointer = viewport.screen(StudioCanvasRoutes(graph).outlet(node, branch: source.branch))
        }
    }

    private func connect(_ source: Outlet, to destination: UUID) {
        pending = nil
        let edge = StudioEdge(from: source.id, to: destination, branch: source.branch)
        if let message = StudioCanvasEdit.linkError(edge, in: graph) { onError(message); return }
        var copy = graph
        copy.edges.append(edge)
        onEdit(copy)
        selection = [destination]
    }

    private func choose(_ id: UUID) {
        if let pending { connect(pending, to: id) }
        else { selection = [id] }
    }

    private func toggle(_ id: UUID) {
        selection.formSymmetricDifference([id])
    }

    private func selectAll() {
        cancel()
        selection = Set(graph.nodes.map(\.id))
    }

    private func cancel() {
        pending = nil
        drag = nil
        edgeID = nil
    }

    private func add(_ kind: StudioKind, at point: CGPoint? = nil) {
        cancel()
        let target = point.map(viewport.world) ?? center
        let origin = CGPoint(x: target.x - StudioViewport.card.width / 2,
                             y: target.y - StudioViewport.card.height / 2)
        if point != nil, let id = edge(at: target), let insertionHost, cardID(at: target) == nil {
            insert(kind, on: id, at: origin, host: insertionHost)
        } else {
            onAdd(kind, StudioCanvasEdit.placement(near: origin, among: graph.nodes))
        }
    }

    private func insert(_ kind: StudioKind, on id: UUID, at point: CGPoint, host: String) {
        let node = StudioNode(kind: kind, title: kind.title, x: point.x, y: point.y, target: host)
        var copy = graph
        StudioCanvasEdit.insert(node, on: id, in: &copy)
        guard copy != graph else { return }
        cancel()
        onEdit(copy)
        selection = [node.id]
    }

    private func duplicate(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        cancel()
        var copy = graph
        let newIDs = StudioCanvasEdit.duplicate(ids, in: &copy)
        onEdit(copy)
        selection = newIDs
    }

    private func arrange(horizontal: Bool) {
        var copy = graph
        StudioCanvasEdit.arrange(selection, horizontally: horizontal, in: &copy)
        if graph != copy { onEdit(copy) }
    }

    private func remove(_ ids: Set<UUID>) {
        var copy = graph
        copy.nodes.removeAll { ids.contains($0.id) }
        copy.edges.removeAll { $0.id == edgeID || ids.contains($0.from) || ids.contains($0.to) }
        cancel()
        selection.subtract(ids)
        if graph != copy { onEdit(copy) }
    }

    private func pan(_ delta: CGSize) {
        guard drag == nil else { return }
        center.x -= delta.width / viewport.zoom
        center.y -= delta.height / viewport.zoom
    }

    private func magnify(_ point: CGPoint, by factor: CGFloat) {
        guard drag == nil else { return }
        let updated = viewport.magnified(to: viewport.zoom * factor, around: point)
        center = updated.center
        zoom = updated.zoom
    }

    private func fit() {
        let fit = viewport.fitting(graph.nodes)
        center = fit.center
        zoom = fit.zoom
    }

    private func key(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.option, .control]).isEmpty else { return false }
        let key = event.charactersIgnoringModifiers?.lowercased()
        if event.modifierFlags.contains(.command) {
            switch key {
            case "d": duplicate(selection)
            case "a": selectAll()
            default: return false
            }
            return true
        }
        switch event.keyCode {
        case 51, 117: remove(selection)
        case 53: cancel(); multiple = false
        case 123...126:
            guard !selection.isEmpty else { return false }
            let step = event.modifierFlags.contains(.shift) ? 10.0 : 1.0
            var copy = graph
            for index in copy.nodes.indices where selection.contains(copy.nodes[index].id) {
                switch event.keyCode {
                case 123: copy.nodes[index].x -= step
                case 124: copy.nodes[index].x += step
                case 125: copy.nodes[index].y += step
                default: copy.nodes[index].y -= step
                }
            }
            onEdit(copy)
        default:
            switch key {
            case "f": fit()
            case "+", "=": zoom = min(2, zoom * 1.2)
            case "-": zoom = max(StudioViewport.limits.lowerBound, zoom / 1.2)
            case "0": zoom = 1
            default: return false
            }
        }
        return true
    }
}

private extension StudioCanvas {
    func token(_ kind: StudioKind) -> String {
        "amsi-studio-block/\(kind.rawValue)"
    }

    var palette: some View {
        HStack(spacing: 4) {
            if pending != nil {
                Label("Kies het doelblok", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                    .padding(.horizontal, 6)
                icon("Annuleer verbinding", "xmark.circle", cancel)
            } else if let edgeID {
                if let insertionHost, let edge = graph.edges.first(where: { $0.id == edgeID }),
                   let a = graph.node(edge.from), let b = graph.node(edge.to) {
                    Menu("Tussenvoegen") {
                        ForEach(StudioKind.allCases, id: \.self) { kind in
                            Button(kind.title, systemImage: kind.symbol) {
                                let point = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
                                insert(kind, on: edgeID, at: point, host: insertionHost)
                            }
                        }
                    }
                    .fixedSize()
                }
                Button(role: .destructive) { remove([]) } label: {
                    Label("Verbreek", systemImage: "scissors")
                }
                .padding(.horizontal, 6)
                icon("Deselecteer", "xmark.circle", cancel)
            } else {
                ForEach(StudioKind.allCases, id: \.self) { kind in
                    Button { add(kind) } label: {
                        HStack(spacing: 5) {
                            Image(systemName: kind.symbol).foregroundStyle(kind.canvasTint).font(.body.weight(.medium))
                            if size.width >= 420 { Text(kind.title).lineLimit(1) }
                        }
                        .frame(minWidth: 18, minHeight: 26)
                        .padding(.horizontal, 7)
                        .contentShape(.rect)
                    }
                    .draggable(token(kind)) {
                        Label(kind.title, systemImage: kind.symbol)
                            .padding(9).background(.regularMaterial, in: .rect(cornerRadius: 10))
                    }
                    .accessibilityLabel("Voeg \(kind.title) toe")
                    .help("Klik of sleep om \(kind.title) toe te voegen")
                }
            }
        }
        .font(.callout.weight(.medium))
        .buttonStyle(.borderless)
        .padding(5)
        .canvasBar()
    }

    var controls: some View {
        HStack(spacing: 2) {
            icon("Zoom uit (−)", "minus") { zoom = max(StudioViewport.limits.lowerBound, zoom / 1.2) }.disabled(zoom <= StudioViewport.limits.lowerBound)
            Button { zoom = 1 } label: {
                Text(zoom.formatted(.percent.precision(.fractionLength(0))))
                    .font(.callout.monospacedDigit()).frame(minWidth: 43)
            }
            .help("Ware grootte (0)")
            icon("Zoom in (+)", "plus") { zoom = min(2, zoom * 1.2) }.disabled(zoom >= 2)
            icon("Toon alle blokken (F)", "arrow.up.left.and.arrow.down.right") { fit() }
            Divider().frame(height: 17).padding(.horizontal, 4)
            icon("Selecteer meerdere blokken (⇧ of ⌘)", "rectangle.dashed") { multiple.toggle() }
                .foregroundStyle(multiple ? Color.accentColor : .primary)
                .background(multiple ? Color.accentColor.opacity(0.13) : Color.clear, in: .rect(cornerRadius: 6))
                .accessibilityValue(multiple ? "Aan" : "Uit")
            if size.width >= 360 {
                icon("Dupliceer (⌘D)", "plus.square.on.square") { duplicate(selection) }
                    .disabled(selection.isEmpty)
                icon("Verwijder selectie (⌫)", "trash") { remove(selection) }
                    .disabled(selection.isEmpty && edgeID == nil)
            }
            Menu {
                Button("Selecteer alles", action: selectAll)
                Button("Dupliceer selectie") { duplicate(selection) }.disabled(selection.isEmpty)
                Button("Zet naast elkaar") { arrange(horizontal: true) }.disabled(selection.count < 2)
                Button("Zet onder elkaar") { arrange(horizontal: false) }.disabled(selection.count < 2)
                if selection.count == 1, let id = selection.first, let node = graph.node(id) {
                    Divider()
                    if node.kind == .condition {
                        targets(node, branch: true)
                        targets(node, branch: false)
                    } else { targets(node, branch: nil) }
                    ForEach(graph.edges.filter { $0.from == id || $0.to == id }) { edge in
                        let from = graph.node(edge.from)?.title ?? "?"
                        let to = graph.node(edge.to)?.title ?? "?"
                        Button("Verbreek \(from) → \(to)") {
                            var copy = graph
                            copy.edges.removeAll { $0.id == edge.id }
                            onEdit(copy)
                        }
                    }
                }
                Divider()
                Button("Verwijder selectie", role: .destructive) { remove(selection) }
                    .disabled(selection.isEmpty && edgeID == nil)
            } label: {
                Image(systemName: "ellipsis.circle").frame(width: 24, height: 24)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Selecteren, uitlijnen en verbinden")
            .accessibilityLabel("Blokacties")
        }
        .buttonStyle(.borderless)
        .padding(5)
        .canvasBar()
    }

    func targets(_ node: StudioNode, branch: Bool?) -> some View {
        Menu(branch.map { $0 ? "Verbind Ja met" : "Verbind Nee met" } ?? "Verbind met") {
            ForEach(graph.nodes.filter { $0.id != node.id }) { target in
                Button(target.title) { connect(Outlet(id: node.id, branch: branch), to: target.id) }
            }
        }
    }

    func icon(_ label: String, _ symbol: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).frame(width: 26, height: 26).contentShape(.rect)
        }
        .help(label)
        .accessibilityLabel(label)
    }
}

private extension View {
    func canvasBar() -> some View {
        background(.regularMaterial, in: .rect(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.quaternary))
            .shadow(color: .black.opacity(0.08), radius: 5, y: 2)
    }
}
