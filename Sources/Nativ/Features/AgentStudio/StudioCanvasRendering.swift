import SwiftUI

extension StudioKind {
    var canvasTint: Color {
        switch self {
        case .agent: .indigo
        case .task: .teal
        case .tool: .orange
        case .condition: .purple
        }
    }
}

struct StudioCanvasCard: View {
    let node: StudioNode
    let selected: Bool
    let status: String?
    let scale: Double
    let linking: Bool
    let reversed: Bool
    @Environment(\.colorScheme) private var scheme

    private var detail: String {
        if node.kind == .tool, !node.tool.isEmpty { return node.tool }
        if !node.model.isEmpty { return node.model }
        return node.prompt.isEmpty ? "Vul een opdracht in" : node.prompt
    }

    private var statusIcon: (String, Color) {
        switch status {
        case "Klaar": ("checkmark.circle.fill", .green)
        case "Bezig": ("waveform", .blue)
        case "Mislukt": ("exclamationmark.triangle.fill", .red)
        case "Wacht": ("clock", .orange)
        default: ("minus.circle", .secondary)
        }
    }

    var body: some View {
        let color = node.kind.canvasTint
        let box = RoundedRectangle(cornerRadius: 13, style: .continuous)
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Image(systemName: node.kind.symbol).foregroundStyle(color)
                Text(node.kind.title).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if let status {
                    Image(systemName: statusIcon.0).foregroundStyle(statusIcon.1)
                    Text(status)
                }
            }
            .font(.system(size: 11, weight: .medium))

            Text(node.title.isEmpty ? "Naamloos" : node.title)
                .font(.system(size: scale < 0.6 ? 21 : 15, weight: .semibold))
            if scale >= 0.6 {
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .truncationMode(node.model.isEmpty ? .tail : .middle)
            }
        }
        .lineLimit(1)
        .padding(.horizontal, 17)
        .padding(reversed ? .leading : .trailing, node.kind == .condition ? 20 : 0)
        .frame(width: StudioViewport.card.width, height: StudioViewport.card.height, alignment: .leading)
        .background {
            box.fill(Color(nsColor: .controlBackgroundColor))
                .overlay(box.fill(color.opacity(scheme == .dark ? 0.09 : 0.025)))
                .shadow(color: .black.opacity(scheme == .dark ? 0.18 : 0.07), radius: 5, y: 2)
        }
        .overlay {
            box.strokeBorder(selected ? Color.accentColor : .secondary.opacity(0.28),
                             lineWidth: selected ? 2 : 1)
        }
        .overlay(alignment: reversed ? .trailing : .leading) {
            port(color: linking ? .accentColor : .secondary, filled: linking).offset(x: reversed ? 6 : -6)
        }
        .overlay(alignment: reversed ? .leading : .trailing) {
            if node.kind == .condition {
                VStack(alignment: reversed ? .leading : .trailing, spacing: 24) {
                    branch("Ja", color: .green)
                    branch("Nee", color: .orange)
                }
                .offset(x: reversed ? -6 : 6)
            } else {
                port(color: color, filled: true).offset(x: reversed ? -6 : 6)
            }
        }
        .scaleEffect(scale)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(node.kind.title) \(node.title)")
        .accessibilityValue(status ?? detail)
        .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
    }

    private func branch(_ title: String, color: Color) -> some View {
        HStack(spacing: 4) {
            if reversed { port(color: color, filled: true) }
            Text(title).font(.system(size: 10, weight: .medium))
            if !reversed { port(color: color, filled: true) }
        }
        .frame(height: 12)
    }

    private func port(color: Color, filled: Bool) -> some View {
        Circle()
            .fill(filled ? color : Color(nsColor: .controlBackgroundColor))
            .strokeBorder(filled ? Color(nsColor: .controlBackgroundColor) : color, lineWidth: 2)
            .frame(width: 12, height: 12)
    }
}

/// Keep all grid points and connections in one drawing pass. Node labels remain
/// regular SwiftUI elements to preserve accessibility and native text rendering.
struct StudioCanvasDrawing: View {
    let viewport: StudioViewport
    let routes: StudioCanvasRoutes
    let edges: [StudioEdge]
    let selected: Set<UUID>
    let selectedEdge: UUID?
    let preview: CGPath?
    let overview: [StudioNode]
    let statuses: [UUID: String]

    var body: some View {
        Canvas { context, size in
            let origin = viewport.screen(.zero)
            let spacing: CGFloat = max(14, viewport.zoom * (viewport.zoom < 0.6 ? 60 : 24))
            var grid = Path()
            for y in stride(from: origin.y.truncatingRemainder(dividingBy: spacing), to: size.height, by: spacing) {
                for x in stride(from: origin.x.truncatingRemainder(dividingBy: spacing), to: size.width, by: spacing) {
                    grid.addEllipse(in: CGRect(x: x, y: y, width: 1.5, height: 1.5))
                }
            }
            context.fill(grid, with: .color(.secondary.opacity(0.28)))
            context.translateBy(x: origin.x, y: origin.y)
            context.scaleBy(x: viewport.zoom, y: viewport.zoom)
            for edge in edges {
                guard let cable = routes.path(edge) else { continue }
                let path = Path(cable)
                let end = cable.currentPoint
                let direction: CGFloat = routes.reversed.contains(edge.to) ? -1 : 1
                let emphasis = selectedEdge == edge.id || selected.contains(edge.from) || selected.contains(edge.to)
                let tint = edge.branch.map { $0 ? Color.green : Color.orange } ?? .secondary
                let color = emphasis ? Color.accentColor : tint.opacity(0.72)
                let style = StrokeStyle(lineWidth: selectedEdge == edge.id ? 4 : emphasis ? 2.5 : 1.8,
                                        lineCap: .round, dash: edge.branch == false ? [4, 4] : [])
                context.stroke(path, with: .color(color), style: style)
                var arrow = Path()
                arrow.move(to: CGPoint(x: end.x - 16 * direction, y: end.y - 4))
                arrow.addLine(to: CGPoint(x: end.x - 10 * direction, y: end.y))
                arrow.addLine(to: CGPoint(x: end.x - 16 * direction, y: end.y + 4))
                context.stroke(arrow, with: .color(color), style: StrokeStyle(lineWidth: 2, lineCap: .round))
            }
            for node in overview { drawOverview(node, in: &context) }
            if let preview {
                context.stroke(Path(preview),
                               with: .color(.accentColor), style: StrokeStyle(lineWidth: 2.5, dash: [7, 5]))
            }
        }
        .accessibilityHidden(true)
    }

    /// At overview scale a full SwiftUI hierarchy for hundreds of tiny cards
    /// wastes layout work. Draw the essentials in the existing canvas instead.
    private func drawOverview(_ node: StudioNode, in context: inout GraphicsContext) {
        let rect = StudioViewport.frame(node)
        let style = Path(roundedRect: rect, cornerRadius: 13)
        let tint = node.kind.canvasTint
        context.fill(style, with: .color(Color(nsColor: .controlBackgroundColor)))
        context.fill(style, with: .color(tint.opacity(0.06)))
        let focused = selected.contains(node.id)
        context.stroke(style, with: .color(focused ? .accentColor : tint.opacity(0.46)), lineWidth: focused ? 5 : 2)
        let detail = statuses[node.id] ?? node.kind.title
        let title = node.title.count > 14 ? String(node.title.prefix(13)) + "…" : node.title
        context.draw(Text(detail).font(.system(size: 16)).foregroundColor(.secondary),
                     at: CGPoint(x: rect.midX, y: rect.minY + 25))
        context.draw(Text(title).font(.system(size: 20, weight: .semibold)),
                     at: CGPoint(x: rect.midX, y: rect.minY + 59))
        for branch: Bool? in (node.kind == .condition ? [true, false] : [nil]) {
            let port = routes.outlet(node, branch: branch)
            let dot = Path(ellipseIn: CGRect(x: port.x - 7, y: port.y - 7, width: 14, height: 14))
            context.fill(dot, with: .color(branch.map { $0 ? .green : .orange } ?? tint))
        }
    }
}
