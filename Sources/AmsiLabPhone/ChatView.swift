import SwiftUI

/// The conversations on this phone, newest first.
struct ChatList: View {
    @Environment(ChatStore.self) private var chats
    @State private var path: [UUID] = []

    var body: some View {
        NavigationStack(path: $path) {
            List {
                ForEach(chats.chats) { chat in
                    NavigationLink(value: chat.id) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(chat.title.isEmpty ? String(localized: "New chat") : chat.title).font(.body.weight(.medium)).lineLimit(1)
                            Text(chat.updated, format: .relative(presentation: .named)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .onDelete { rows in rows.map { chats.chats[$0].id }.forEach(chats.delete) }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .overlay {
                if chats.chats.isEmpty {
                    ContentUnavailableView {
                        Wordmark(size: 40)
                    } description: {
                        Text("Ask the models on your own Mac.")
                    } actions: {
                        Button("New chat") { path = [UUID()] }.buttonStyle(.borderedProminent)
                    }
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) { Wordmark() }
                ToolbarItem(placement: .topBarTrailing) { Button("New chat", systemImage: "square.and.pencil") { path = [UUID()] } }
            }
            .navigationDestination(for: UUID.self) { Conversation(id: $0) }
        }
    }
}

private struct Conversation: View {
    let id: UUID
    @Environment(ChatStore.self) private var chats
    @Environment(Mac.self) private var mac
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
                Offline()
                if !problem.isEmpty { Text(problem).font(.footnote).foregroundStyle(.red).padding(.horizontal) }
                Composer(text: $text, photo: $photo, placeholder: "Ask anything", busy: running, said: { wav in
                    do {
                        let heard = try await mac.hear(wav)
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
                // The model menu of the Mac's chat header. The choice is the Mac's too.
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
    }

    private func send() {
        if photo != nil, mac.chosen?.vision == false {
            problem = String(localized: "This model cannot see pictures. Choose a model with vision, or remove the photo.")
            return
        }
        problem = ""
        chats.send(text.trimmingCharacters(in: .whitespacesAndNewlines), photo: photo, in: id, to: mac)
        (text, photo) = ("", nil)
    }
}

/// One message, as the Mac app shows it: the user's in the accent colour, the model's as plain text.
private struct Bubble: View {
    let message: ChatMessage
    let waiting: Bool
    @Environment(Mac.self) private var mac
    @Environment(Player.self) private var player

    var body: some View {
        if message.role == "user" {
            VStack(alignment: .trailing, spacing: 6) {
                if let photo = message.photo, let image = UIImage(data: photo) {
                    Image(uiImage: image).resizable().scaledToFit().frame(maxWidth: 220, maxHeight: 220).clipShape(RoundedRectangle(cornerRadius: 8))
                }
                if !message.text.isEmpty {
                    Text(message.text).foregroundStyle(.white).textSelection(.enabled)
                        .padding(.horizontal, 12).padding(.vertical, 9)
                        .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 8))
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.leading, 40)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                if !message.thinking.isEmpty {
                    DisclosureGroup("Thinking") {
                        Text(message.thinking).font(.footnote).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
                if !message.text.isEmpty {
                    Text(Self.rich(message.text)).textSelection(.enabled)
                } else if waiting, message.thinking.isEmpty {
                    ProgressView()
                }
                if let failed = message.failed { Text(failed).font(.footnote).foregroundStyle(.red) }
                if !waiting, !message.text.isEmpty {
                    HStack(spacing: 18) {
                        let reading = player.reading == message.id.uuidString
                        Button(reading ? "Stop reading" : "Read aloud", systemImage: reading ? "stop.circle" : "speaker.wave.2") {
                            if reading { player.stop() } else {
                                player.read(message.id.uuidString) { part in try await mac.speak(message.text, part: part) }
                            }
                        }
                        Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = message.text }
                    }
                    .labelStyle(.iconOnly)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Bold, italics, code and links inside the lines; the lines stay as the model wrote them.
    private static func rich(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }
}
