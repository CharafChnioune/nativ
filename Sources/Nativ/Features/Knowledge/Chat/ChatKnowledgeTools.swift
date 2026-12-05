import Foundation
import NativServerKit

/// The two tools a model gets when its chat has files to search: one to search them, one to read a part in full.
/// They are offered per request, never listed among the tools a user can switch on or off.
enum ChatKnowledgeTools {
    static let searchName = "knowledge_search"
    static let readName = "knowledge_read"

    static let definitions = [
        MLXChatToolDefinition(function: MLXChatFunctionDefinition(
            name: searchName,
            description: """
                Search the files attached to this chat and the libraries connected to it, by meaning and by exact words. \
                Returns passages with a label such as B7 to cite. Search in the language of the question; one clear \
                question or a few key terms work best.
                """,
            parameters: .object([
                "type": .string("object"),
                "additionalProperties": .bool(false),
                "properties": .object([
                    "query": .object(["type": .string("string"), "minLength": .number(1), "maxLength": .number(400)]),
                    "source": .object([
                        "type": .string("string"),
                        "description": .string("Optional file name, or part of one, to search only that file."),
                    ]),
                    "kind": .object([
                        "type": .string("string"), "enum": .array([.string("text"), .string("picture")]),
                        "description": .string("Optional: only passages of text, or only pictures (photos, scanned pages, video frames)."),
                    ]),
                    "limit": .object(["type": .string("integer"), "minimum": .number(1), "maximum": .number(12), "default": .number(6)]),
                ]),
                "required": .array([.string("query")]),
            ])
        )),
        MLXChatToolDefinition(function: MLXChatFunctionDefinition(
            name: readName,
            description: """
                Read a part of one searchable file in full, in reading order: for the text around a passage, or a \
                whole page, slide or stretch of a recording. Without a location it starts at the beginning.
                """,
            parameters: .object([
                "type": .string("object"),
                "additionalProperties": .bool(false),
                "properties": .object([
                    "source": .object(["type": .string("string"), "description": .string("The file name, as shown with a passage.")]),
                    "location": .object([
                        "type": .string("string"),
                        "description": .string("Where to read, as shown with a passage: \"p. 12\", \"p. 12-14\", \"slide 3\", \"lines 100-180\", \"00:12:00-00:15:00\", or a section name."),
                    ]),
                ]),
                "required": .array([.string("source")]),
            ])
        )),
    ]

    enum Failure: LocalizedError {
        case invalidArguments(String)
        case noKnowledge
        case sourceNotFound(String, available: [String])
        case locationNotFound(String, available: String)

        var code: String {
            switch self {
            case .invalidArguments: "invalid_arguments"
            case .noKnowledge: "no_knowledge"
            case .sourceNotFound: "source_not_found"
            case .locationNotFound: "location_not_found"
            }
        }

        var errorDescription: String? {
            switch self {
            case .invalidArguments(let message): message
            case .noKnowledge: "This chat has no searchable files."
            case .sourceNotFound(let name, let available):
                "No searchable file matches \"\(name)\". Available: " + (available.isEmpty ? "none" : available.prefix(20).joined(separator: ", ")) + "."
            case .locationNotFound(let location, let available):
                "\"\(location)\" is not a place in this file. It runs from \(available)."
            }
        }
    }

    /// Runs the call when it is one of these tools. `nil` leaves the call to the other tools.
    static func execute(_ call: MLXChatToolCall, context: ChatToolExecutionContext) async throws -> ChatToolExecutionOutcome? {
        guard let name = call.function?.name, name == searchName || name == readName else { return nil }
        guard let scope = context.knowledge, !scope.collections.isEmpty else { throw Failure.noKnowledge }
        let arguments = (try? JSONSerialization.jsonObject(with: Data((call.function?.arguments ?? "{}").utf8))) as? [String: Any] ?? [:]
        let payload = name == searchName
            ? try await search(arguments, scope: scope, maximumBytes: context.browsingMaximumResultBytes)
            : try await read(arguments, scope: scope, maximumBytes: context.browsingMaximumResultBytes)
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .withoutEscapingSlashes])
        return ChatToolExecutionOutcome(content: String(decoding: data, as: UTF8.self), attachments: [])
    }

    static func failurePayload(toolName: String?, error: Error) -> String? {
        guard toolName == searchName || toolName == readName else { return nil }
        let payload: [String: Any] = [
            "ok": false, "error": error.localizedDescription, "error_code": (error as? Failure)?.code ?? "knowledge_unavailable",
        ]
        return (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) }
    }

    // MARK: - Search

    private static func search(_ arguments: [String: Any], scope: ChatKnowledgeToolScope, maximumBytes: Int) async throws -> [String: Any] {
        let query = (arguments["query"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, query.count <= 400 else { throw Failure.invalidArguments("query must be 1 to 400 characters.") }
        var search = KnowledgeQuery(text: query, collections: scope.collections, limit: min(12, max(1, arguments["limit"] as? Int ?? 6)))
        switch arguments["kind"] as? String {
        case nil: break
        case "text": search.modalities = [.text]
        case "picture": search.modalities = [.image]
        default: throw Failure.invalidArguments("kind must be \"text\" or \"picture\".")
        }
        if let name = arguments["source"] as? String, !name.isEmpty {
            search.sourceKeys = Set(try await sources(matching: name, in: scope).map(\.source.key))
        }
        let results = await scope.retriever.search(search)
        let labels = await scope.label(results.hits)
        // Every passage gets an equal share of what the model's context allows for one tool result.
        let share = max(300, (maximumBytes - 400) / max(1, results.hits.count) - 200)
        var payload: [String: Any] = ["ok": true]
        payload["results"] = zip(labels, results.hits).map { label, hit -> [String: Any] in
            var entry: [String: Any] = ["label": label, "source": hit.title, "location": hit.location.label, "kind": hit.modality == .image ? "picture" : "text"]
            entry["text"] = ChatKnowledge.text(of: hit, limit: share)
            entry["speakers"] = hit.speaker
            return entry
        }
        var notes: [String] = []
        if results.hits.isEmpty { notes.append("Nothing matched. Try other words, or the language the files are written in.") }
        if results.notes.contains(.indexing) { notes.append("Some files are still being indexed, so results can be incomplete.") }
        if results.notes.contains(.lexicalOnly) { notes.append("Only exact words were searched: no embedding model is available right now.") }
        if !notes.isEmpty { payload["notes"] = notes }
        return payload
    }

    // MARK: - Read

    private static func read(_ arguments: [String: Any], scope: ChatKnowledgeToolScope, maximumBytes: Int) async throws -> [String: Any] {
        guard let name = (arguments["source"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
            throw Failure.invalidArguments("source is required: the file name shown with a passage.")
        }
        let match = try await sources(matching: name, in: scope)[0]
        guard let id = try await scope.store.sourceID(of: match.source.key, in: match.collection) else {
            throw Failure.sourceNotFound(name, available: [])
        }
        let chunks = try await scope.store.chunks(ofSource: id, in: match.collection)
        guard let first = chunks.first, let last = chunks.last else {
            throw Failure.locationNotFound(arguments["location"] as? String ?? "the beginning", available: "nowhere: it has no text, only pictures")
        }
        var selected = chunks[...]
        if let location = (arguments["location"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !location.isEmpty {
            let wanted = Place(location)
            guard let start = chunks.firstIndex(where: { wanted.contains($0.location) }) else {
                throw Failure.locationNotFound(location, available: "\(first.location.label) to \(last.location.label)")
            }
            // From the first passage of the place onward: the limit below decides how far the read goes.
            selected = chunks[start...].prefix { wanted.contains($0.location) || !wanted.isBounded }
        }
        var text = ""
        var end = selected.startIndex
        for chunk in selected {
            let piece = chunk.ref.id == selected.first?.ref.id ? chunk.text : String(chunk.text.dropFirst(chunk.overlap))
            guard text.isEmpty || text.utf8.count + piece.utf8.count < maximumBytes - 400 else { break }
            text += (text.isEmpty ? "" : "\n") + piece
            end = chunks.index(after: end)
        }
        var payload: [String: Any] = ["ok": true, "source": match.source.title, "text": String(text.prefix(max(1_000, maximumBytes - 400)))]
        let from = selected[selected.startIndex].location.label, to = chunks[end - 1].location.label
        payload["location"] = from == to ? from : "\(from) to \(to)"
        // Set only when the answer was cut short, so the model knows where to pick up.
        if end < selected.endIndex { payload["continues_at"] = chunks[end].location.label }
        return payload
    }

    /// A place in a file as a model writes it. Numbers are pages, slides, lines or seconds; anything else is a name.
    struct Place {
        private var range: ClosedRange<Double>?
        private var unit = ""
        private var name = ""
        /// `false` for a section name: a name says where to start, not where to stop.
        var isBounded: Bool { range != nil }

        init(_ text: String) {
            let lowered = text.lowercased()
            if let match = lowered.wholeMatch(of: /(\d+):(\d{2})(?::(\d{2}))?(?:\s*[-–]\s*(\d+):(\d{2})(?::(\d{2}))?)?/) {
                let seconds = { (a: Substring, b: Substring, c: Substring?) in
                    c.map { Double(a)! * 3600 + Double(b)! * 60 + Double($0)! } ?? Double(a)! * 60 + Double(b)!
                }
                let start = seconds(match.1, match.2, match.3)
                let end = match.4.flatMap { a in match.5.map { seconds(a, $0, match.6 ?? nil) } }
                (range, unit) = (start...max(start, end ?? start + 60), "time")
            } else if let match = lowered.wholeMatch(of: /(p\.?|pages?|pagina'?s?|blz\.?|slides?|dia'?s?|lines?|regels?)\s*(\d+)(?:\s*[-–]\s*(\d+))?/),
                      let first = Double(match.2) {
                unit = match.1.hasPrefix("p") || match.1.hasPrefix("b") ? "page" : (match.1.hasPrefix("l") || match.1.hasPrefix("r") ? "lines" : "slide")
                range = first...max(first, match.3.flatMap { Double($0) } ?? first)
            } else {
                name = lowered
            }
        }

        func contains(_ location: KnowledgeLocation) -> Bool {
            switch (location, unit) {
            case (.page(let number), "page"), (.slide(let number), "slide"): range?.contains(Double(number)) == true
            case (.lines(let first, let last), "lines"): range.map { Double(first) <= $0.upperBound && Double(last) >= $0.lowerBound } == true
            case (.time(let start, let end), "time"): range.map { start <= $0.upperBound && end >= $0.lowerBound } == true
            case (.named(let section), ""): section.lowercased().contains(name)
            default: false
            }
        }
    }

    /// The searchable files whose name fits what the model wrote: the exact name first, then names that contain it.
    private static func sources(matching name: String, in scope: ChatKnowledgeToolScope) async throws -> [(source: KnowledgeSource, collection: UUID)] {
        var all: [(source: KnowledgeSource, collection: UUID)] = []
        for collection in scope.collections {
            all += ((try? await scope.store.sources(in: collection)) ?? []).map { ($0, collection) }
        }
        let wanted = name.lowercased()
        let exact = all.filter { $0.source.title.lowercased() == wanted }
        let found = exact.isEmpty ? all.filter { $0.source.title.lowercased().contains(wanted) } : exact
        guard !found.isEmpty else { throw Failure.sourceNotFound(name, available: all.map(\.source.title)) }
        return found
    }
}
