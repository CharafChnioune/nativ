import SwiftUI

struct ChatView: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.wideWorkspace) private var wide
    @Environment(Local.self) private var local
    @Environment(ChatStore.self) private var chats
    @Environment(Mac.self) private var mac

    var body: some View {
        Group {
            switch workspace.thread {
            case .mac(let id):
                if mac.paired { MacConversation(id: id ?? "") }
            case .local(let id):
                if local.ready.contains(.chat) || !chats.chat(id).messages.isEmpty {
                    Conversation(id: id)
                } else {
                    EmptyTranscript(model: "")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Theme.background)
                }
            }
        }
        .id(workspace.generation)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !wide || workspace.collapsed {
                ToolbarItem(placement: .principal) { Wordmark() }
            }
            ToolbarItem(placement: .topBarTrailing) {
                NewChatButton { Label("New chat", systemImage: "square.and.pencil") }
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("new-chat")
            }
        }
    }
}

private struct EmptyTranscript: View {
    @Environment(Workspace.self) private var workspace
    let model: String

    var body: some View {
        VStack(spacing: 8) {
            Theme.mark.renderingMode(.template).resizable().scaledToFit()
                .frame(width: 64, height: 64).foregroundStyle(.secondary).padding(.bottom, 8).accessibilityHidden(true)
            Text("No messages").font(.headline)
            if model.isEmpty {
                Text("Download a chat model to talk on this device.").font(.callout).foregroundStyle(.secondary)
                Button("Models") { workspace.select(.models) }.buttonStyle(.bordered).padding(.top, 6)
            } else {
                Text(verbatim: model).font(.callout).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .padding(.horizontal, 24)
        .multilineTextAlignment(.center)
    }
}

extension Mac {
    var chatDisplayName: String {
        model.split(separator: "/").last.map(String.init) ?? String(localized: "Model")
    }
}

/// A chat of the Mac. Its turns run on the Mac, with the Mac's tools; the phone reads along and answers what a tool asks.
private struct MacConversation: View {
    let id: String
    @Environment(Workspace.self) private var workspace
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
            .frame(maxWidth: 870)
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.bottom)
        .overlay {
            if messages.isEmpty && !sending && !busy && (id.isEmpty || !first) {
                EmptyTranscript(model: mac.chatDisplayName)
                    .frame(maxHeight: .infinity, alignment: .bottom).padding(.bottom, 60)
                    .allowsHitTesting(false)
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.background)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                Offline()
                if !problem.isEmpty { Text(problem).font(.footnote).foregroundStyle(.red).padding(.horizontal) }
                if !note.isEmpty { Text(note).font(.footnote).foregroundStyle(.secondary).padding(.horizontal) }
                Composer(text: $text, photo: $photo, files: $files, placeholder: "Message", busy: busy || sending, said: { wav in
                    do {
                        let heard = try await local.hear(wav, or: mac)
                        text = text.isEmpty ? heard : text + " " + heard
                        problem = ""
                    } catch { problem = error.localizedDescription }
                }, send: send, stop: {
                    guard !id.isEmpty else { return }
                    Task { _ = try? await mac.json("POST", "/mac/chats/\(id.plain)/stop") }
                })
            }
            .background(Theme.background)
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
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
            guard !id.isEmpty else { return }
            while !Task.isCancelled {
                await load()
                try? await Task.sleep(for: busy ? .milliseconds(500) : .seconds(3))
            }
        }
    }

    /// Asks for the part that can still change: from the last message of the user on.
    private func load(_ session: String? = nil) async {
        let id = session ?? self.id
        guard !id.isEmpty else { return }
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
            let wasBusy = busy
            busy = answer["busy"] as? Bool ?? false
            if wasBusy && !busy { workspace.refresh += 1 }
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
        let generation = workspace.generation
        let host = mac.host
        sending = true
        Task {
            defer { sending = false }
            do {
                guard mac.host == host else { return }
                // A blank composer has no server-side session until its first message.
                var chat = id
                if chat.isEmpty {
                    let result = try await mac.json("POST", "/mac/chats")
                    guard let created = result["id"] as? String, !created.isEmpty else { throw URLError(.badServerResponse) }
                    guard mac.host == host else { return }
                    chat = created
                    if workspace.generation == generation { workspace.thread = .mac(created) }
                }
                // Signed when the Mac knows this phone's signature: only then the model gets the Mac's tools.
                let answer = try await mac.json("POST", "/mac/chats/\(chat.plain)/send", body, signed: mac.hands)
                workspace.refresh += 1
                (text, photo, files, problem) = ("", nil, [], "")
                note = answer["tools"] as? Bool == true || mac.hands ? "" : String(localized: "Without tools: for tools, scan a new code on the Mac.")
                await load(chat)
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

/// The model menu in the composer. The choice is the Mac's too.
struct ModelMenu: View {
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
                Text(mac.chatDisplayName).lineLimit(1).truncationMode(.middle)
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
            .frame(maxWidth: 870)
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.bottom)
        .overlay {
            if chat.messages.isEmpty {
                EmptyTranscript(model: Local.Kind.chat.repo.components(separatedBy: "/").last ?? "Qwen3.5 2B")
                    .frame(maxHeight: .infinity, alignment: .bottom).padding(.bottom, 60)
                    .allowsHitTesting(false)
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.background)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                if !problem.isEmpty { Text(problem).font(.footnote).foregroundStyle(.red).padding(.horizontal) }
                Composer(text: $text, photo: $photo, placeholder: "Message", busy: running, deviceOnly: true, said: { wav in
                    do {
                        let heard = try await local.hear(wav, or: nil)
                        text = text.isEmpty ? heard : text + " " + heard
                        problem = ""
                    } catch { problem = error.localizedDescription }
                }, send: send, stop: { chats.stop(id) })
            }
            .background(Theme.background)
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
