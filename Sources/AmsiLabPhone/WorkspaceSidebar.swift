import SwiftUI

struct NewChatButton<Label: View>: View {
    @Environment(Workspace.self) private var workspace
    @Environment(Mac.self) private var mac
    @Environment(Local.self) private var local
    @ViewBuilder let label: () -> Label

    var body: some View {
        if mac.paired && local.ready.contains(.chat) {
            Menu {
                Button("On the Mac", systemImage: "desktopcomputer") { workspace.newChat(onDevice: false) }
                Button("On this device", systemImage: "cpu") { workspace.newChat(onDevice: true) }
            } label: { label() }
        } else {
            Button { workspace.newChat(onDevice: !mac.paired) } label: { label() }
        }
    }
}

/// Mac sessions and private, on-device conversations stay in separate sections.
struct WorkspaceSidebar: View {
    private struct Listed: Identifiable {
        let id: String
        let title: String
        let project: String
        let busy: Bool
    }

    @Environment(Workspace.self) private var workspace
    @Environment(ChatStore.self) private var local
    @Environment(Mac.self) private var mac
    @Environment(\.scenePhase) private var phase
    @State private var chats: [Listed] = []
    @State private var projects: [ChatMessage.Named] = []
    @State private var problem = ""
    @State private var searching = false
    @State private var query = ""
    @FocusState private var focus: Bool
    @ScaledMetric(relativeTo: .subheadline) private var symbolSize = 16

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if searching {
                    TextField("Search conversations", text: $query).focused($focus)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                        .onAppear { focus = true }
                } else {
                    Brand()
                    Spacer()
                }
                Button {
                    query = ""
                    searching.toggle()
                } label: {
                    Image(systemName: searching ? "xmark" : "magnifyingglass").frame(width: 44, height: 44)
                }
                .accessibilityLabel(searching ? "Cancel" : "Search")
                .accessibilityIdentifier("search-sessions")
            }
            .padding(.leading, 17)
            .padding(.trailing, 7)
            .padding(.vertical, 5)

            List {
                Group {
                    if !searching { pages }
                    if !problem.isEmpty { Text(problem).font(.footnote).foregroundStyle(.red).padding(.horizontal) }
                    sessions
                }
                .listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8))
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            }
            .environment(\.defaultMinListRowHeight, 40)
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .refreshable { await load() }
            .task(id: workspace.refresh) { await load() }
            .onChange(of: phase) { if phase == .active { workspace.refresh += 1 } }

            Divider()
            Button { workspace.select(.settings) } label: {
                HStack(spacing: 10) {
                    Image(systemName: "gearshape").font(.body)
                    Text("Settings").lineLimit(1).layoutPriority(1)
                    Spacer()
                    if mac.paired {
                        Circle().fill(mac.online == true ? Color.green : Color.secondary).frame(width: 6, height: 6)
                        Text(mac.name.isEmpty ? "Mac" : mac.name).font(.caption).lineLimit(1).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 18)
                .frame(minHeight: 50)
                .contentShape(Rectangle())
            }
            .accessibilityIdentifier("page-settings")
        }
        .font(.subheadline)
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .background(Theme.sidebar.ignoresSafeArea())
    }

    @ViewBuilder private var pages: some View {
        NewChatButton { row("New chat", "square.and.pencil") }
            .accessibilityIdentifier("page-chat")
        if mac.paired {
            page(.teams, "Agent Studio", "point.3.connected.trianglepath.dotted")
            page(.documents, "Documents", "doc.richtext")
        }
        page(.models, "Models", "shippingbox")
        if mac.paired { page(.knowledge, "Knowledge", "books.vertical") }
        page(.audio, "Audio", "waveform")
        page(.translate, "Translate", "bubble.left.and.bubble.right")
        if mac.paired {
            page(.files, "Artifacts", "photo.stack")
            page(.scheduled, "Scheduled", "clock.badge")
            page(.mac, "System", "gauge.with.dots.needle.67percent")
            page(.amsi, "Amsi", "hand.raised")
        }
        if mac.paired || Local.Kind.offered.contains(.picture) {
            page(.create, "Create", "wand.and.stars")
        }
    }

    private func row(_ title: LocalizedStringKey, _ symbol: String, selected: Bool = false) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: symbolSize, weight: .regular)).frame(width: 20)
            Text(title)
            Spacer()
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 42, alignment: .leading)
        .background(Color.primary.opacity(selected ? 0.09 : 0), in: RoundedRectangle(cornerRadius: 9))
        .contentShape(Rectangle())
    }

    private func page(_ page: Workspace.Page, _ title: LocalizedStringKey, _ symbol: String) -> some View {
        Button { workspace.select(page) } label: { row(title, symbol, selected: workspace.page == page) }
            .accessibilityIdentifier("page-\(page)")
            .accessibilityAddTraits(workspace.page == page ? .isSelected : [])
    }

    private func matches(_ text: String) -> Bool { query.isEmpty || text.localizedStandardContains(query) }

    @ViewBuilder private var sessions: some View {
        let groups = projects.filter { p in chats.contains { $0.project == p.id && (matches($0.title) || matches(p.name)) } }
        let rows = chats.filter { chat in matches(chat.title) && (chat.project.isEmpty || !projects.contains { $0.id == chat.project }) }
        let saved = local.chats.filter { matches($0.title) }
        if !groups.isEmpty {
            heading("Projects")
            ForEach(groups) { project in
                DisclosureGroup(isExpanded: projectExpansion(project.id)) {
                    macRows(chats.filter { $0.project == project.id && (matches($0.title) || matches(project.name)) }, project: project.name)
                } label: {
                    Label(project.name, systemImage: "folder").lineLimit(1).padding(.leading, 10)
                }
                .tint(.secondary)
            }
        }
        let draft = mac.paired && workspace.thread == .mac(nil) && !searching
        if !rows.isEmpty || draft {
            heading("Sessions")
            if draft {
                // Return to the unfinished message after visiting another page, without resetting it.
                session(.mac(nil), title: "", busy: false)
            }
            macRows(rows, project: "")
        }
        if !saved.isEmpty {
            heading("On this device")
            ForEach(saved) { chat in
                session(.local(chat.id), title: chat.title, busy: local.running[chat.id] != nil)
                    .contextMenu { removeLocal(chat.id) }
                    .swipeActions(allowsFullSwipe: false) { removeLocal(chat.id) }
            }
        }
        if !query.isEmpty && groups.isEmpty && rows.isEmpty && saved.isEmpty {
            Text("No conversations found").foregroundStyle(.secondary).padding(.horizontal, 10)
        }
    }

    @State private var expanded: Set<String> = []

    private func projectExpansion(_ id: String) -> Binding<Bool> {
        Binding(get: { !query.isEmpty || expanded.contains(id) }, set: { open in
            if open { expanded.insert(id) } else { expanded.remove(id) }
        })
    }

    private func removeLocal(_ id: UUID) -> some View {
        Button("Delete", systemImage: "trash", role: .destructive) {
            workspace.removed(.local(id))
            local.delete(id)
        }
    }

    private func removeMac(_ id: String) -> some View {
        Button("Delete", systemImage: "trash", role: .destructive) { delete(id) }
    }

    private func heading(_ title: LocalizedStringKey) -> some View {
        Text(title).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
            .padding(.leading, 10).padding(.top, 14).accessibilityAddTraits(.isHeader)
    }

    private func macRows(_ rows: [Listed], project: String) -> some View {
        ForEach(rows) { chat in
            session(.mac(chat.id), title: chat.title, project: project, busy: chat.busy)
                .contextMenu { if mac.hands { removeMac(chat.id) } }
                .swipeActions(allowsFullSwipe: false) { if mac.hands { removeMac(chat.id) } }
        }
    }

    private func session(_ thread: Workspace.Thread, title: String, project: String = "", busy: Bool) -> some View {
        let selected = workspace.page == .chat && workspace.thread == thread
        return Button {
            if thread == workspace.thread { workspace.select(.chat) }
            else { workspace.open(thread, project: project) }
        } label: {
            HStack(spacing: 6) {
                Circle().fill(selected ? Color.accentColor : .clear).frame(width: 5, height: 5)
                Text(title.isEmpty ? String(localized: "New chat") : title).lineLimit(1)
                Spacer(minLength: 0)
                if busy { ProgressView().controlSize(.mini) }
            }
            .padding(.horizontal, 8)
            .frame(minHeight: 40)
            .background(Color.primary.opacity(selected ? 0.08 : 0), in: RoundedRectangle(cornerRadius: 9))
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func load() async {
        do {
            guard mac.paired else { return }
            let answer = try await mac.json("GET", "/mac/chats")
            guard !Task.isCancelled else { return }
            chats = (answer["chats"] as? [[String: Any]] ?? []).compactMap { row in
                guard let id = row["id"] as? String else { return nil }
                return Listed(id: id, title: row["title"] as? String ?? "", project: row["project"] as? String ?? "", busy: row["busy"] as? Bool ?? false)
            }
            projects = (answer["projects"] as? [[String: String]] ?? []).compactMap { row in row["id"].map { ChatMessage.Named(id: $0, name: row["name"] ?? "") } }
            problem = ""
        } catch {
            guard !Task.isCancelled else { return }
            problem = error is MacError ? error.localizedDescription : ""
        }
    }

    private func delete(_ id: String) {
        Task {
            do {
                try await mac.json("DELETE", "/mac/chats/\(id.plain)", signed: true)
                workspace.removed(.mac(id))
                workspace.refresh += 1
            } catch { problem = error.localizedDescription }
        }
    }
}
