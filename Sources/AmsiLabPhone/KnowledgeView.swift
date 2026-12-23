import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// A library on the Mac, as its list shows it.
private struct KnowledgeLibrary: Identifiable {
    let id: String
    var name: String
    /// The Mac's own recordings as a library: it fills itself.
    var recordings: Bool
    var sources: Int
    var ready: Int
    var state: String
    /// The chat the Mac holds open for the phone searches it: by its own choice, or through its project.
    var chosen: Bool
    var project: Bool

    init?(_ row: [String: Any]) {
        guard let id = row["id"] as? String else { return nil }
        self.id = id
        name = row["name"] as? String ?? ""
        recordings = row["recordings"] as? Bool ?? false
        sources = row["sources"] as? Int ?? 0
        ready = row["ready"] as? Int ?? 0
        state = row["state"] as? String ?? ""
        chosen = row["chosen"] as? Bool ?? false
        project = row["project"] as? Bool ?? false
    }
}

/// Knowledge: the owner's libraries on the Mac. The phone adds files and photos to them, and says which ones the
/// chat that is open on the Mac for the phone searches.
struct KnowledgeView: View {
    @Environment(Mac.self) private var mac
    @State private var rows: [KnowledgeLibrary] = []
    @State private var loaded = false
    @State private var chat = ""
    @State private var chatTitle = ""
    @State private var problem = ""
    @State private var naming = false
    @State private var name = ""
    @State private var deleting: KnowledgeLibrary?

    private var openChat: String { chatTitle.isEmpty ? String(localized: "New chat") : chatTitle }

    var body: some View {
        List {
            Section {
                if loaded, rows.isEmpty {
                    Text("No libraries yet. Make one here, then add files and photos from the phone.").foregroundStyle(.secondary)
                }
                ForEach(rows) { library in
                    NavigationLink { KnowledgeLibraryPage(library: library) } label: { row(library) }
                        // The recordings fill themselves and stay. Not a destructive button: the row stays until the owner has said yes.
                        .swipeActions {
                            if mac.hands, !library.recordings { Button { deleting = library } label: { Label("Delete", systemImage: "trash") }.tint(.red) }
                        }
                }
                Button("New library", systemImage: "plus") {
                    name = ""
                    naming = true
                }
                .disabled(!mac.hands)
                if !problem.isEmpty { Text(problem).font(.footnote).foregroundStyle(.red) }
            } header: {
                Text("Libraries")
            } footer: {
                Text(mac.hands ? "Libraries hold your own files on the Mac. A chat that searches one shows where its answer comes from."
                     : "A change here acts on the Mac: scan a new code there first.")
            }
            if !chat.isEmpty, !rows.isEmpty {
                Section {
                    ForEach(rows) { library in
                        Toggle(isOn: Binding(get: { library.chosen || library.project }, set: { on in Task { await choose(library, on) } })) {
                            Text(verbatim: library.name)
                        }
                        .disabled(library.project || !mac.hands)
                    }
                } header: {
                    Text("Search from the chat")
                } footer: {
                    Text("“\(openChat)” is the chat of the Mac that a phone opened last. It looks in these libraries with every message. A library of its project is always on.")
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle("Knowledge")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .top) { Offline() }
        .refreshable { await load() }
        .alert("New library", isPresented: $naming) {
            TextField("Name", text: $name)
            Button("Create") { Task { await create() } }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Delete “\(deleting?.name ?? "")” on the Mac?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { library in
            Button("Delete", role: .destructive) { Task { await delete(library) } }
        } message: { _ in
            Text("The search index goes, with the files a phone added. Files that were linked on the Mac stay where they are.")
        }
        // The Mac reads a new file for a while: the list follows it.
        .task {
            while !Task.isCancelled {
                await load()
                try? await Task.sleep(for: .seconds(rows.contains(where: { $0.state == "indexing" }) ? 3 : 15))
            }
        }
    }

    private func row(_ library: KnowledgeLibrary) -> some View {
        HStack {
            Image(systemName: library.recordings ? "waveform" : "books.vertical").foregroundStyle(.secondary).frame(width: 28).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: library.name).lineLimit(1)
                Text("\(library.ready) of \(library.sources) files ready").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if library.state == "indexing" { ProgressView().controlSize(.small) }
            if library.state == "problem" {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).accessibilityLabel("Some files could not be read")
            }
        }
    }

    private func load() async {
        do {
            let answer = try await mac.json("GET", "/mac/knowledge")
            rows = (answer["libraries"] as? [[String: Any]] ?? []).compactMap(KnowledgeLibrary.init)
            chat = answer["chat"] as? String ?? ""
            chatTitle = answer["chatTitle"] as? String ?? ""
            if !loaded { problem = "" }
            loaded = true
        } catch {
            // Later the list just stays as it was: the line at the top says when the Mac does not answer.
            if !loaded { problem = error.localizedDescription }
        }
    }

    private func create() async {
        let wanted = name.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try await mac.json("POST", "/mac/knowledge", ["name": wanted.isEmpty ? String(localized: "Library") : wanted], signed: true)
            problem = ""
        } catch {
            problem = error.localizedDescription
        }
        await load()
    }

    private func delete(_ library: KnowledgeLibrary) async {
        do {
            try await mac.json("DELETE", "/mac/knowledge/" + library.id.plain, signed: true)
            problem = ""
        } catch {
            problem = error.localizedDescription
        }
        await load()
    }

    /// The Mac is told which chat the phone showed, so the choice lands in that one or nowhere.
    private func choose(_ library: KnowledgeLibrary, _ on: Bool) async {
        // Shown at once; what the Mac kept follows.
        if let index = rows.firstIndex(where: { $0.id == library.id }) { rows[index].chosen = on }
        do {
            try await mac.json("POST", "/mac/knowledge/choose", ["chat": chat, "library": library.id, "on": on], signed: true)
            problem = ""
        } catch {
            problem = error.localizedDescription
        }
        await load()
    }
}

/// One library: what is in it, and a file or a photo from the phone added to it.
private struct KnowledgeLibraryPage: View {
    let library: KnowledgeLibrary
    @Environment(Mac.self) private var mac
    @State private var sources: [[String: String]] = []
    @State private var count = 0
    @State private var title = ""
    @State private var loaded = false
    @State private var problem = ""
    @State private var browsing = false
    @State private var picking = false
    @State private var picked: PhotosPickerItem?
    @State private var sending = false
    @State private var refused = ""

    /// One request to the Mac holds 32 MB, and base64 makes a file a third larger.
    private static let limit = 20_000_000
    private static let symbols = ["image": "photo", "video": "film", "audio": "waveform", "records": "waveform", "web": "globe"]
    private var path: String { "/mac/knowledge/" + library.id.plain }

    var body: some View {
        List {
            if !library.recordings {
                Section {
                    Button("Add a file", systemImage: "doc.badge.plus") { browsing = true }.disabled(!mac.hands || sending)
                    Button("Add a photo", systemImage: "photo.badge.plus") { picking = true }.disabled(!mac.hands || sending)
                    if sending {
                        HStack {
                            ProgressView()
                            Text("Sending to the Mac…").foregroundStyle(.secondary)
                        }
                    }
                } footer: {
                    Text(mac.hands ? "The Mac keeps the file, reads it and makes it searchable. A file holds 20 MB at most."
                         : "A change here acts on the Mac: scan a new code there first.")
                }
            }
            Section {
                if !problem.isEmpty { Text(problem).font(.footnote).foregroundStyle(.red) }
                if loaded, sources.isEmpty { Text("No files yet.").foregroundStyle(.secondary) }
                ForEach(sources.indices, id: \.self) { index in source(sources[index]) }
            } header: {
                Text("Files")
            } footer: {
                if count > sources.count { Text("The newest \(sources.count) of \(count) are shown.") }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle(title.isEmpty ? library.name : title)
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .top) { Offline() }
        .refreshable { await load() }
        .fileImporter(isPresented: $browsing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            Task { await addFiles(urls) }
        }
        .photosPicker(isPresented: $picking, selection: $picked, matching: .images)
        .onChange(of: picked) {
            guard let picked else { return }
            Task {
                await addPhoto(picked)
                self.picked = nil
            }
        }
        .alert("“\(refused)” does not fit. A file for a library holds 20 MB at most.", isPresented: Binding(get: { !refused.isEmpty }, set: { if !$0 { refused = "" } })) {
            Button("OK") {}
        }
        // The Mac reads a new file for a while: the list follows it.
        .task {
            while !Task.isCancelled {
                await load()
                try? await Task.sleep(for: .seconds(sources.contains(where: { $0["state"] == "waiting" }) ? 3 : 15))
            }
        }
    }

    /// A file of the library, with its state in the Mac's own words.
    private func source(_ source: [String: String]) -> some View {
        HStack {
            Image(systemName: Self.symbols[source["kind"] ?? ""] ?? "doc.text").foregroundStyle(.secondary).frame(width: 28).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: source["name"] ?? "").lineLimit(1)
                Text(verbatim: source["detail"] ?? "").font(.caption).foregroundStyle(source["state"] == "problem" ? Color.orange : Color.secondary)
            }
        }
    }

    private func load() async {
        do {
            let answer = try await mac.json("GET", path)
            sources = answer["sources"] as? [[String: String]] ?? []
            count = answer["count"] as? Int ?? sources.count
            title = answer["name"] as? String ?? ""
            if !loaded { problem = "" }
            loaded = true
        } catch {
            if !loaded { problem = error.localizedDescription }
        }
    }

    /// File by file: each is read when its turn comes, so ten large files do not stand in memory together.
    private func addFiles(_ urls: [URL]) async {
        sending = true
        defer { sending = false }
        problem = ""
        for url in urls {
            let allowed = url.startAccessingSecurityScopedResource()
            defer { if allowed { url.stopAccessingSecurityScopedResource() } }
            // The size first: reading a film of gigabytes to find it too large would stall the app.
            guard ((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) <= Self.limit else {
                refused = url.lastPathComponent
                continue
            }
            guard let data = try? Data(contentsOf: url), !data.isEmpty else {
                problem = String(localized: "“\(url.lastPathComponent)” could not be read.")
                continue
            }
            guard data.count <= Self.limit else {
                refused = url.lastPathComponent
                continue
            }
            await send(url.lastPathComponent, data)
        }
    }

    /// The photo as the phone holds it, not made smaller: the Mac reads the text in it.
    // shortcut: the picker gives no size, so a photo is read before it is weighed; a transfer as a file when photos of 100 MB stall the app.
    private func addPhoto(_ photo: PhotosPickerItem) async {
        sending = true
        defer { sending = false }
        problem = ""
        guard let data = try? await photo.loadTransferable(type: Data.self), !data.isEmpty else {
            problem = String(localized: "The photo could not be read.")
            return
        }
        // A photo from the picker has no name. Dots in the time: the Mac keeps the name as a file's.
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let name = String(localized: "Photo") + " " + stamp.string(from: Date()) + "." + (photo.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg")
        guard data.count <= Self.limit else {
            refused = name
            return
        }
        await send(name, data)
    }

    /// One file, signed. The Mac keeps it with the library and reads it in its own time.
    private func send(_ name: String, _ data: Data) async {
        do {
            try await mac.json("POST", path + "/add", ["name": name, "data": data.base64EncodedString()], signed: true)
        } catch {
            problem = error.localizedDescription
        }
        await load()
    }
}
