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
    // What only a chat of the Mac has: the step of a tool, files, and the models a question offers.
    var tool: Tool?
    var files: [Named]?
    var choices: [Named]?
    var streaming: Bool?

    struct Tool: Codable, Equatable {
        var name: String
        /// The Mac's word for where the step stands: running, succeeded, failed, awaitingConsent, …
        var status: String
        var arguments: String
        var asks: Bool { status == "awaitingConsent" || status == "awaitingImageModelSelection" }
    }

    struct Named: Codable, Equatable, Identifiable {
        var id: String
        var name: String
        /// A file's type, as the Mac knows it.
        var type = ""
    }

    /// The message as the model reads it. An answer's thinking is not sent back.
    var wire: MLXChatMessage? {
        if let photo {
            return MLXChatMessage(role: role, content: .parts([.init(text: text), .init(imageURL: "data:image/jpeg;base64," + photo.base64EncodedString())]))
        }
        return text.isEmpty ? nil : MLXChatMessage(role: role, content: text)
    }
}

extension ChatMessage {
    /// A message of a chat of the Mac, as the door sends it (`AmsiPhone.row` on the Mac).
    init?(row: [String: Any]) {
        guard let id = (row["id"] as? String).flatMap({ UUID(uuidString: $0) }), let role = row["role"] as? String else { return nil }
        self.init(id: id, role: role, text: row["text"] as? String ?? "", thinking: row["thinking"] as? String ?? "")
        func named(_ key: String) -> [Named]? {
            (row[key] as? [[String: String]])?.compactMap { item in item["id"].map { Named(id: $0, name: item["name"] ?? $0, type: item["type"] ?? "") } }
        }
        if let tool = row["tool"] as? [String: String] { self.tool = Tool(name: tool["name"] ?? "", status: tool["status"] ?? "", arguments: tool["arguments"] ?? "") }
        files = named("files")
        choices = named("choices")
        streaming = row["streaming"] as? Bool
        if row["stopped"] as? Bool == true { failed = String(localized: "Stopped.") }
    }

    /// The name of this message's question, as the Mac names it: a yes counts for these words only.
    var question: String { Mac.digest([tool?.name ?? "", tool?.arguments ?? "", text].joined(separator: "\n")) }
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
