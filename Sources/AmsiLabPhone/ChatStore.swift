import Foundation
import Observation

struct ChatMessage: Codable, Identifiable, Equatable {
    var id = UUID()
    var role: String
    var text: String
    var thinking = ""
    /// A JPEG the user sent along.
    var photo: Data?
    var failed: String?

    /// The message as the model reads it. An answer's thinking is not sent back.
    var wire: MLXChatMessage? {
        if let photo {
            return MLXChatMessage(role: role, content: .parts([.init(text: text), .init(imageURL: "data:image/jpeg;base64," + photo.base64EncodedString())]))
        }
        return text.isEmpty ? nil : MLXChatMessage(role: role, content: text)
    }
}

struct Chat: Codable, Identifiable, Equatable {
    var id = UUID()
    var title = ""
    var updated = Date()
    var messages: [ChatMessage] = []
}

/// The phone's own conversations: one JSON file per chat, as on the Mac. The model's turns run here, so an answer
/// keeps coming when the user looks at another page.
@MainActor
@Observable
final class ChatStore {
    /// Newest first.
    private(set) var chats: [Chat] = []
    private(set) var running: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private let folder: URL

    init(folder: URL = URL.applicationSupportDirectory.appendingPathComponent("Chats")) {
        self.folder = folder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        chats = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }
            .compactMap { try? decoder.decode(Chat.self, from: Data(contentsOf: $0)) }
            .sorted { $0.updated > $1.updated }
    }

    /// The chat with this id; a new, empty one when there is none yet.
    func chat(_ id: UUID) -> Chat { chats.first { $0.id == id } ?? Chat(id: id) }

    func delete(_ id: UUID) {
        stop(id)
        chats.removeAll { $0.id == id }
        try? FileManager.default.removeItem(at: folder.appendingPathComponent("\(id).json"))
    }

    func stop(_ id: UUID) { running[id]?.cancel() }

    /// Adds the user's message and asks the Mac's chosen model for the answer.
    func send(_ text: String, photo: Data?, in id: UUID, to mac: Mac) {
        guard running[id] == nil else { return }
        var chat = chat(id)
        chat.messages.append(ChatMessage(role: "user", text: text, photo: photo))
        if chat.title.isEmpty { chat.title = String(text.prefix(60)) }
        let history = chat.messages.compactMap(\.wire)
        let answer = ChatMessage(role: "assistant", text: "")
        chat.messages.append(answer)
        keep(chat, write: true)
        running[id] = Task {
            do {
                guard let client = mac.chat else { throw MacError(status: 401, message: String(localized: "Scan the code on the Mac again.")) }
                // The Mac asks its chosen model with its own settings; of this request it reads the messages.
                let request = MLXChatCompletionRequest(model: mac.model, messages: history, maxTokens: 0, temperature: 0, topK: 0, topP: 1, minP: 0, stream: true)
                _ = try await client.streamChat(request, onEvent: { [weak self] delta in
                    await self?.change(answer.id, in: id) {
                        $0.text += delta.content ?? ""
                        $0.thinking += delta.reasoningContent ?? ""
                    }
                })
            } catch {
                let stopped = error is CancellationError || (error as? URLError)?.code == .cancelled
                if !stopped { change(answer.id, in: id) { $0.failed = error.localizedDescription } }
            }
            running[id] = nil
            keep(self.chat(id), write: true)
        }
    }

    private func change(_ message: UUID, in id: UUID, _ edit: (inout ChatMessage) -> Void) {
        guard let chat = chats.firstIndex(where: { $0.id == id }),
              let index = chats[chat].messages.firstIndex(where: { $0.id == message }) else { return }
        edit(&chats[chat].messages[index])
    }

    /// Puts the chat first in the list; with `write` also on disk.
    private func keep(_ chat: Chat, write: Bool) {
        var chat = chat
        chat.updated = Date()
        chats.removeAll { $0.id == chat.id }
        chats.insert(chat, at: 0)
        guard write else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try? encoder.encode(chat).write(to: folder.appendingPathComponent("\(chat.id).json"), options: [.atomic, .completeFileProtection])
    }
}
