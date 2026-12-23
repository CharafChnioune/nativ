import SwiftUI

/// The Mac's own chats, as Amsi Lab keeps them, newest first. Below them, the chats kept on this device.
struct ChatList: View {
    private enum Route: Hashable {
        case mac(String)
        case local(UUID)
    }

    private struct Listed: Identifiable, Equatable {
        let id: String
        let title: String
        let updated: Date
        let project: String
        let busy: Bool
    }

    @Environment(ChatStore.self) private var local
    @Environment(Local.self) private var device
    @Environment(Mac.self) private var mac
    @State private var path: [Route] = []
    @State private var chats: [Listed] = []
    @State private var projects: [ChatMessage.Named] = []
    @State private var loaded = false

    private var useMac: Bool { mac.paired && mac.online != false }
    @State private var problem = ""

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if !problem.isEmpty { Text(problem).font(.footnote).foregroundStyle(.red) }
                // Chats without a project first, then each project of the Mac that has chats.
                ForEach([ChatMessage.Named(id: "", name: "")] + projects) { project in
                    let rows = chats.filter { $0.project == project.id }
                    if !rows.isEmpty {
                        Section {
                            ForEach(rows) { chat in
                                NavigationLink(value: Route.mac(chat.id)) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(verbatim: chat.title).font(.body.weight(.medium)).lineLimit(1)
                                        HStack(spacing: 6) {
                                            if chat.busy { ProgressView().controlSize(.mini) }
                                            Text(chat.updated, format: .relative(presentation: .named)).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                }
                            }
                            .onDelete { picked in picked.map { rows[$0].id }.forEach(delete) }
                        } header: {
                            if !project.id.isEmpty { Text(verbatim: project.name) }
                        }
                    }
                }
                if !local.chats.isEmpty {
                    Section("On this device") {
                        ForEach(local.chats) { chat in
                            NavigationLink(value: Route.local(chat.id)) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(chat.title.isEmpty ? String(localized: "New chat") : chat.title).font(.body.weight(.medium)).lineLimit(1)
                                    Text(chat.updated, format: .relative(presentation: .named)).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .onDelete { rows in rows.map { local.chats[$0].id }.forEach(local.delete) }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .overlay {
                if loaded, chats.isEmpty, local.chats.isEmpty {
                    ContentUnavailableView {
                        Wordmark(size: 40)
                    } description: {
                        if useMac { Text("Ask the models on your own Mac.") }
                        else if !device.ready.contains(.chat) { Text("Download a chat model to talk on this device.") }
                    } actions: {
                        if useMac { Button("New chat") { create() }.buttonStyle(.borderedProminent) }
                        if device.ready.contains(.chat) {
                            Button("New chat on this device") { path = [.local(UUID())] }.buttonStyle(.bordered)
                        } else if !useMac {
                            NavigationLink("Models") { ModelsPage() }.buttonStyle(.borderedProminent)
                        }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) { Offline() }
            .refreshable { await load() }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) { Wordmark() }
                ToolbarItem(placement: .topBarTrailing) {
                    if !useMac {
                        if device.ready.contains(.chat) {
                            Button("New chat on this device", systemImage: "square.and.pencil") { path = [.local(UUID())] }
                        } else {
                            NavigationLink("Models") { ModelsPage() }
                        }
                    } else if device.ready.contains(.chat) {
                        // With a chat model on this device there are two places to talk.
                        Menu("New chat", systemImage: "square.and.pencil") {
                            Button("On the Mac", systemImage: "desktopcomputer") { create() }
                            Button("On this device", systemImage: "iphone") { path = [.local(UUID())] }
                        }
                    } else {
                        Button("New chat", systemImage: "square.and.pencil") { create() }
                    }
                }
            }
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .mac(let id): MacConversation(id: id)
                case .local(let id): Conversation(id: id)
                }
            }
            // Again when the user comes back from a chat, or takes another Mac into use.
            .task(id: "\(mac.host ?? "") \(path.isEmpty)") { if path.isEmpty { await load() } }
        }
    }

    private func load() async {
        do {
            guard mac.paired else { loaded = true; return }
            let answer = try await mac.json("GET", "/mac/chats")
            chats = (answer["chats"] as? [[String: Any]] ?? []).compactMap { row in
                guard let id = row["id"] as? String else { return nil }
                return Listed(id: id, title: row["title"] as? String ?? "", updated: Date(timeIntervalSince1970: row["updated"] as? Double ?? 0),
                              project: row["project"] as? String ?? "", busy: row["busy"] as? Bool ?? false)
            }
            projects = (answer["projects"] as? [[String: String]] ?? []).compactMap { row in row["id"].map { ChatMessage.Named(id: $0, name: row["name"] ?? "") } }
            problem = ""
        } catch {
            // What the Mac does not answer shows in the bar below; its own words show here.
            problem = error is MacError ? error.localizedDescription : ""
        }
        loaded = true
    }

    private func create() {
        Task {
            do {
                if let id = try await mac.json("POST", "/mac/chats")["id"] as? String, !id.isEmpty { path = [.mac(id)] }
                problem = ""
            } catch { problem = error.localizedDescription }
        }
    }

    /// Deleting acts on the Mac, so the phone signs it.
    private func delete(_ id: String) {
        Task {
            do {
                try await mac.json("DELETE", "/mac/chats/\(id.plain)", signed: true)
                problem = ""
            } catch { problem = error.localizedDescription }
            await load()
        }
    }
}

/// A chat of the Mac. Its turns run on the Mac, with the Mac's tools; the phone reads along and answers what a tool asks.
private struct MacConversation: View {
    let id: String
    @Environment(Mac.self) private var mac
    @Environment(Local.self) private var local
    @State private var messages: [ChatMessage] = []
    @State private var work: [ChatMessage.Named] = []
    @State private var busy = false
    @State private var sending = false
    @State private var text = ""
    @State private var photo: Data?
    @State private var files: [PickedFile] = []
    @State private var problem = ""
    @State private var note = ""
    @State private var opened: URL?
    /// True until the Mac has answered once: the first look asks the Mac's engine to go to this chat.
    @State private var first = true

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                ForEach(messages) { message in
                    Bubble(message: message, waiting: message.streaming == true, chat: id) { ok, model in answer(message, ok, model) }
                }
                if sending { ProgressView().frame(maxWidth: .infinity, alignment: .trailing) }
            }
            .padding()
        }
        .defaultScrollAnchor(.bottom)
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.background)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                Offline()
                if !problem.isEmpty { Text(problem).font(.footnote).foregroundStyle(.red).padding(.horizontal) }
                if !note.isEmpty { Text(note).font(.footnote).foregroundStyle(.secondary).padding(.horizontal) }
                Composer(text: $text, photo: $photo, files: $files, placeholder: "Ask anything", busy: busy || sending, said: { wav in
                    do {
                        let heard = try await local.hear(wav, or: mac)
                        text = text.isEmpty ? heard : text + " " + heard
                        problem = ""
                    } catch { problem = error.localizedDescription }
                }, send: send, stop: { Task { _ = try? await mac.json("POST", "/mac/chats/\(id.plain)/stop") } })
            }
            .background(.bar)
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) { ModelMenu() }
            if !work.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    // What the model wrote in this chat's work area on the Mac.
                    Menu("Documents", systemImage: "doc.text") {
                        ForEach(work) { item in Button(item.name) { Task { await open(item) } } }
                    }
                }
            }
        }
        .quickLookPreview($opened)
        // The Mac goes on whether or not the phone looks: twice a second while it answers, else now and then.
        .task(id: id) {
            while !Task.isCancelled {
                await load()
                try? await Task.sleep(for: busy ? .milliseconds(500) : .seconds(3))
            }
        }
    }

    /// Asks for the part that can still change: from the last message of the user on.
    private func load() async {
        let from = messages.lastIndex { $0.role == "user" } ?? 0
        func rows(_ answer: [String: Any]) -> [ChatMessage] { (answer["messages"] as? [[String: Any]] ?? []).compactMap(ChatMessage.init(row:)) }
        do {
            var answer = try await mac.json("GET", "/mac/chats/\(id.plain)?from=\(from)\(first ? "&open=1" : "")")
            first = false
            var next = Array(messages.prefix(from)) + rows(answer)
            // The Mac names the messages before `from`. Another name: the chat changed there, so all of it comes again.
            if from > 0, answer["before"] as? String != Mac.digest(messages.prefix(from).map(\.id.uuidString).joined(separator: ",")) {
                answer = try await mac.json("GET", "/mac/chats/\(id.plain)")
                next = rows(answer)
            }
            if next != messages { messages = next }
            busy = answer["busy"] as? Bool ?? false
            let items = (answer["work"] as? [[String: String]] ?? []).compactMap { item in item["id"].map { ChatMessage.Named(id: $0, name: item["title"] ?? "", type: item["kind"] ?? "") } }
            if items != work { work = items }
        } catch let error as MacError where error.status == 404 {
            problem = String(localized: "This chat is no longer on the Mac.")
        } catch {}
    }

    private func send() {
        guard !sending else { return }
        var sent = files.map { ["name": $0.name, "data": $0.data.base64EncodedString()] }
        if let photo { sent.append(["name": "photo.jpg", "data": photo.base64EncodedString()]) }
        let body: [String: Any] = ["text": text.trimmingCharacters(in: .whitespacesAndNewlines), "files": sent]
        sending = true
        Task {
            defer { sending = false }
            do {
                // Signed when the Mac knows this phone's signature: only then the model gets the Mac's tools.
                let answer = try await mac.json("POST", "/mac/chats/\(id.plain)/send", body, signed: mac.hands)
                (text, photo, files, problem) = ("", nil, [], "")
                note = answer["tools"] as? Bool == true || mac.hands ? "" : String(localized: "Without tools: for tools, scan a new code on the Mac.")
                await load()
            } catch { problem = error.localizedDescription }
        }
    }

    private func answer(_ message: ChatMessage, _ ok: Bool, _ model: String?) {
        Task {
            do {
                var body: [String: Any] = ["message": message.id.uuidString, "ok": ok, "shown": message.question]
                if let model { body["model"] = model }
                try await mac.json("POST", "/mac/chats/\(id.plain)/answer", body, signed: true)
                problem = ""
            } catch { problem = error.localizedDescription }
            await load()
        }
    }

    private func open(_ item: ChatMessage.Named) async {
        do {
            let name = item.name.isEmpty ? "document" : item.name
            opened = try await mac.download("/mac/chats/\(id.plain)/work/\(item.id.plain)",
                                            named: name.contains(".") ? name : name + (item.type == "website" ? ".html" : ".txt"))
        } catch { problem = error.localizedDescription }
    }
}

/// The model menu of the Mac's chat header. The choice is the Mac's too.
private struct ModelMenu: View {
    @Environment(Mac.self) private var mac

    var body: some View {
        Menu {
            Picker("Model", selection: Binding(get: { mac.model }, set: { id in
                if let model = mac.models.first(where: { $0.id == id }) { Task { await mac.choose(model) } }
            })) {
                ForEach(mac.models) { Text($0.name).tag($0.id) }
            }
        } label: {
            HStack(spacing: 4) {
                Text(mac.model.split(separator: "/").last.map(String.init) ?? String(localized: "Model")).font(.subheadline.weight(.semibold)).lineLimit(1)
                Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
            }
            .foregroundStyle(.primary)
        }
    }
}

/// A chat with the model on this device. It needs no Mac.
private struct Conversation: View {
    let id: UUID
    @Environment(ChatStore.self) private var chats
    @Environment(Local.self) private var local
    @State private var text = ""
    @State private var photo: Data?
    @State private var problem = ""

    var body: some View {
        let chat = chats.chat(id), running = chats.running[id] != nil
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                ForEach(chat.messages) { message in
                    Bubble(message: message, waiting: running && message.id == chat.messages.last?.id)
                }
            }
            .padding()
        }
        .defaultScrollAnchor(.bottom)
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.background)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                if !problem.isEmpty { Text(problem).font(.footnote).foregroundStyle(.red).padding(.horizontal) }
                Composer(text: $text, photo: $photo, placeholder: "Ask anything", busy: running, said: { wav in
                    do {
                        let heard = try await local.hear(wav, or: nil)
                        text = text.isEmpty ? heard : text + " " + heard
                        problem = ""
                    } catch { problem = error.localizedDescription }
                }, send: send, stop: { chats.stop(id) })
            }
            .background(.bar)
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Label("On this device", systemImage: "iphone").labelStyle(.titleAndIcon).font(.subheadline.weight(.semibold))
            }
        }
    }

    private func send() {
        guard local.ready.contains(.chat) else {
            problem = String(localized: "The chat model is no longer on this device. Fetch it again in Settings, under Models.")
            return
        }
        problem = ""
        chats.send(text.trimmingCharacters(in: .whitespacesAndNewlines), photo: photo, in: id, with: local)
        (text, photo) = ("", nil)
    }
}
