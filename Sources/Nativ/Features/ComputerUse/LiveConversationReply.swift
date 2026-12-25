import Foundation

/// A growing assistant message can be revised, or replaced by a tool call. Speak
/// only complete prose and never repeat an already delivered prefix.
struct LiveConversationReply {
    private(set) var id: UUID?
    private(set) var delivered = ""

    mutating func take(_ message: ChatTranscriptMessage, final: Bool) -> String? {
        guard message.role == .assistant, !message.isInterrupted, !message.isCompacting,
              message.toolCalls.isEmpty, message.streamingToolCalls.isEmpty,
              !final || !message.isStreaming else { return nil }
        if message.id != id { id = message.id; delivered = "" }
        let text = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix(delivered), text.utf8.count > delivered.utf8.count,
              !text.hasPrefix("{"), !text.hasPrefix("["), !text.hasPrefix("<"),
              !text.contains("<tool_call"), !text.contains("<think>") else { return nil }
        let rest = text.dropFirst(delivered.count)
        let next: Substring
        if final {
            next = rest
        } else {
            // Hold markup until the final render. A dot inside a decimal, URL or abbreviation
            // and the punctuation at the right edge of a network chunk are not boundaries.
            guard !rest.contains(where: { "`[]<~".contains($0) }),
                  let end = rest.indices.last(where: { i in
                      guard ".!?。！？".contains(rest[i]) else { return false }
                      let after = rest.index(after: i)
                      guard after < rest.endIndex, rest[after].isWhitespace else { return false }
                      if rest[i] != "." { return true }
                      let word = rest[..<i].split(whereSeparator: \.isWhitespace).last?.lowercased() ?? ""
                      return word.count > 1 && !["dr", "mr", "mevr", "dhr", "prof", "bijv", "bv", "etc", "o.a", "e.g"].contains(word)
                  }) else { return nil }
            next = rest[...end]
        }
        let prose = ChatWorkDocument.translationText(String(next)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard prose.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
        delivered += next
        return prose
    }

    /// A second guard after acoustic echo cancellation. Never submit the assistant's
    /// words to the computer tool as a new user request.
    static func isEcho(_ heard: String, of spoken: String) -> Bool {
        func words(_ text: String) -> String {
            " " + text.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ") + " "
        }
        return !spoken.isEmpty && words(spoken).contains(words(heard))
    }
}
