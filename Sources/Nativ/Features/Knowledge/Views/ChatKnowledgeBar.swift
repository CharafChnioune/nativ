import SwiftUI

/// In the composer: which libraries this chat searches, and how far the chat's own large files are indexed.
struct ChatKnowledgeBar: View {
    @ObservedObject var chat: ChatViewModel
    @State private var hub = KnowledgeHub.shared

    var body: some View {
        let own = chat.currentChatLibraryIDs
        let fromProject = chat.currentProjectLibraryIDs
        let connected = hub.searchable.filter { own.contains($0.id) || fromProject.contains($0.id) }
        let indexing = chat.currentSessionID.flatMap { hub.progress[$0] }.flatMap { $0.isComplete ? nil : $0 }
        if !hub.searchable.isEmpty || indexing != nil {
            Menu {
                if let indexing {
                    Text("Indexing attachments: \(indexing.ready) of \(indexing.sources) files")
                    Divider()
                }
                Section("Search in") {
                    ForEach(hub.searchable) { library in
                        if fromProject.contains(library.id) {
                            Toggle("\(library.name) (project)", isOn: .constant(true)).disabled(true)
                        } else {
                            Toggle(library.name, isOn: Binding(
                                get: { own.contains(library.id) },
                                set: { on in chat.setKnowledgeLibraries(on ? own + [library.id] : own.filter { $0 != library.id }) }
                            ))
                        }
                    }
                }
                if hub.searchable.isEmpty {
                    Text("Make libraries on the Knowledge page.")
                }
            } label: {
                HStack(spacing: 4) {
                    if indexing != nil {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "books.vertical").accessibilityLabel("Knowledge")
                    }
                    if !connected.isEmpty {
                        Text(connected.count == 1 ? connected[0].name : String(localized: "\(connected.count) libraries"))
                            .lineLimit(1)
                    }
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help(connected.isEmpty ? "Search a library from this chat" : "Libraries this chat searches")
        }
    }
}
