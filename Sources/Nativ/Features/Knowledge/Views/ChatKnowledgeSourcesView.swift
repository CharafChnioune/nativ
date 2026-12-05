import AppKit
import SwiftUI

/// The places in the user's files an answer rests on, shown under the answer. Each opens to the passage itself.
struct ChatKnowledgeSourcesView: View {
    let sources: [ChatKnowledgeSource]
    @State private var opened: ChatKnowledgeSource?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(sources.contains(where: \.isCited) ? "Sources" : "Found in your files")
                .font(.caption)
                .foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(sources) { source in
                        Button {
                            opened = source
                        } label: {
                            Label(Self.title(of: source), systemImage: Self.symbol(for: source))
                                .font(.caption)
                                .lineLimit(1)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(.quaternary, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help(source.excerpt.isEmpty ? Self.title(of: source) : String(source.excerpt.prefix(300)))
                        .popover(isPresented: Binding(get: { opened == source }, set: { if !$0 { opened = nil } }), arrowEdge: .bottom) {
                            ChatKnowledgeSourceDetail(source: source)
                        }
                    }
                }
            }
        }
    }

    static func title(of source: ChatKnowledgeSource) -> String {
        ([source.label, source.title] + (source.location.isEmpty ? [] : [source.location])).joined(separator: " · ")
    }

    static func symbol(for source: ChatKnowledgeSource) -> String {
        if source.imagePath != nil { return "photo" }
        switch source.kind {
        case .document: return "doc.text"
        case .image: return "photo"
        case .video: return "film"
        case .audio, .records: return "waveform"
        case .web: return "globe"
        }
    }
}

private struct ChatKnowledgeSourceDetail: View {
    let source: ChatKnowledgeSource

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(ChatKnowledgeSourcesView.title(of: source))
                .font(.headline)
            if let path = source.imagePath, let image = NSImage(contentsOfFile: path) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxHeight: 320)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            if !source.excerpt.isEmpty {
                ScrollView {
                    Text(source.excerpt)
                        .font(.callout)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 240)
            }
            if let link = source.link, let url = URL(string: link) {
                Button("Open in Browser") { NSWorkspace.shared.open(url) }
            }
            if let path = source.path {
                HStack {
                    if FileManager.default.fileExists(atPath: path) {
                        Button("Open") { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
                    } else {
                        Text("The file is no longer where it was.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 440)
    }
}
