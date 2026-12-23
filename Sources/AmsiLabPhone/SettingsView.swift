import SwiftUI

struct SettingsView: View {
    @Environment(Mac.self) private var mac
    @State private var leaving = false
    @State private var adding = false

    var body: some View {
        Form {
            if mac.paired {
                Section("Mac") {
                    if mac.known.count > 1 {
                        Picker("In use", selection: Binding(get: { mac.host ?? "" }, set: { host in Task { await mac.use(host) } })) {
                            ForEach(mac.known) { Text(verbatim: $0.name.isEmpty ? $0.host : $0.name).tag($0.host) }
                        }
                    } else {
                        LabeledContent("Name", value: mac.name.isEmpty ? "—" : mac.name)
                    }
                    LabeledContent("Status") {
                        Text(mac.online == true ? "Connected" : mac.online == false ? "Not reachable" : "Connecting…")
                            .foregroundStyle(mac.online == false ? .red : .secondary)
                    }
                    LabeledContent("Amsi and tools") { Text(mac.hands ? "Ready" : "Needs a fresh code").foregroundStyle(.secondary) }
                    Button("Check again") { Task { await mac.hello() } }
                    Button("Connect another Mac") { adding = true }
                }
            } else {
                Button("Connect a Mac", systemImage: "qrcode.viewfinder") { adding = true }
            }
            Section {
                NavigationLink("Models") { ModelsPage() }
            } footer: {
                Text("Download models for this device or choose the models on your Mac.")
            }
            if mac.paired {
                Section {
                    Button("Disconnect", role: .destructive) { leaving = true }
                } footer: {
                    Text("The Mac forgets this phone. The Mac's chats stay on the Mac.")
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Disconnect this phone from the Mac?", isPresented: $leaving, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive) { Task { await mac.unpair() } }
        }
        .sheet(isPresented: $adding) { PairView(done: { adding = false }) }
    }
}

/// The models on the Mac by what they are for: choose one for each, or have the Mac download another.
struct ModelsPage: View {
    private struct Kind: Identifiable, Equatable {
        let id: String
        let name: String
        var chosen: String
        let models: [ChatMessage.Named]
    }

    private struct Download: Identifiable, Equatable {
        let id: String
        let progress: Double?
        let error: String?
    }

    @Environment(Mac.self) private var mac
    @Environment(Local.self) private var local
    @State private var kinds: [Kind] = []
    @State private var downloads: [Download] = []
    @State private var wanted = ""
    @State private var problem = ""

    var body: some View {
        Form {
            if !problem.isEmpty { Text(problem).font(.footnote).foregroundStyle(.red) }
            if Local.possible {
                Section {
                    ForEach(Local.Kind.offered) { kind in
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: kind.title)
                                Text(verbatim: "\(kind.repo) · \(ByteCountFormatter.string(fromByteCount: Int64(kind.size.disk) * 1_000_000, countStyle: .file))")
                                    .font(.caption).foregroundStyle(.secondary)
                                if let problem = local.problems[kind] { Text(problem).font(.caption).foregroundStyle(.red) }
                                if let done = local.fetching[kind] {
                                    if done < 0 { ProgressView().controlSize(.small) } else { ProgressView(value: done) }
                                }
                            }
                            Spacer()
                            if local.ready.contains(kind) {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel("On this device")
                            } else if local.fetching[kind] == nil {
                                Button("Fetch") { Task { await local.fetch(kind, from: mac) } }
                                    .buttonStyle(.bordered)
                                    .disabled(kind == .dutch && !mac.paired)
                            }
                        }
                        .swipeActions {
                            if local.ready.contains(kind) { Button("Remove", role: .destructive) { Task { await local.remove(kind) } } }
                        }
                    }
                } header: {
                    Text("On this device")
                } footer: {
                    Text("These run on this device itself, also without the Mac. The Dutch voice comes from your own Mac, where you accepted its licence. Swipe a model to remove it.")
                }
            }
            ForEach(kinds) { kind in
                Section {
                    if kind.models.isEmpty {
                        Text("None installed on the Mac").foregroundStyle(.secondary)
                    } else {
                        Picker(kind.name, selection: Binding(get: { kind.chosen }, set: { id in choose(kind.id, id) })) {
                            // The Mac's choice can be a model that is gone: it stays visible as it is.
                            if !kind.models.contains(where: { $0.id == kind.chosen }) { Text(kind.chosen.isEmpty ? "—" : kind.chosen).tag(kind.chosen) }
                            ForEach(kind.models) { Text(verbatim: $0.type.isEmpty ? $0.name : "\($0.name) · \($0.type)").tag($0.id) }
                        }
                        .pickerStyle(.navigationLink)
                    }
                }
            }
            if mac.paired {
                Section {
                    TextField("owner/name", text: $wanted).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("Download on the Mac") { download() }.disabled(!wanted.contains("/") || !mac.hands)
                    ForEach(downloads) { download in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: download.id).font(.footnote)
                            if let error = download.error { Text(error).font(.caption).foregroundStyle(.red) }
                            else { ProgressView(value: download.progress ?? 0) }
                        }
                    }
                } header: {
                    Text("Another model")
                } footer: {
                    Text(mac.hands ? "Give a model of Hugging Face by its name. The Mac downloads it into its own models folder."
                         : "A download acts on the Mac: scan a new code there first.")
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle("Models")
        .refreshable { await load() }
        // While the Mac downloads, the bars move.
        .task {
            while mac.paired && !Task.isCancelled {
                await load()
                try? await Task.sleep(for: downloads.contains { $0.error == nil } ? .seconds(2) : .seconds(15))
            }
        }
    }

    private func load() async {
        guard mac.paired else { return }
        do {
            let answer = try await mac.json("GET", "/mac/models")
            let sizes = ByteCountFormatter()
            kinds = (answer["kinds"] as? [[String: Any]] ?? []).compactMap { kind in
                guard let id = kind["kind"] as? String else { return nil }
                let models = (kind["models"] as? [[String: Any]] ?? []).compactMap { model -> ChatMessage.Named? in
                    guard let id = model["id"] as? String else { return nil }
                    let bytes = (model["bytes"] as? NSNumber)?.int64Value ?? 0
                    return ChatMessage.Named(id: id, name: model["name"] as? String ?? id, type: bytes > 0 ? sizes.string(fromByteCount: bytes) : "")
                }
                return Kind(id: id, name: kind["name"] as? String ?? id, chosen: kind["chosen"] as? String ?? "", models: models)
            }
            downloads = (answer["downloads"] as? [[String: Any]] ?? []).compactMap { row in
                (row["id"] as? String).map { Download(id: $0, progress: row["progress"] as? Double, error: row["error"] as? String) }
            }
            problem = ""
        } catch { problem = error.localizedDescription }
    }

    private func choose(_ kind: String, _ id: String) {
        Task {
            do { try await mac.json("POST", "/mac/models/choose", ["kind": kind, "id": id]) }
            catch { problem = error.localizedDescription }
            await load()
            // The chat pages show the Mac's chat model.
            await mac.hello()
        }
    }

    private func download() {
        let repo = wanted.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            do {
                try await mac.json("POST", "/mac/models/download", ["id": repo], signed: true)
                (wanted, problem) = ("", "")
            } catch { problem = error.localizedDescription }
            await load()
        }
    }
}
