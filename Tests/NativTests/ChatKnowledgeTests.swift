import Foundation
@testable import NativServerKit
import XCTest

@MainActor
final class ChatKnowledgeTests: XCTestCase {
    private var root: URL!
    private var store: KnowledgeStore!
    private var knowledge: ChatKnowledge!
    private var builder: ChatDocumentContextBuilder!
    private let session = UUID()
    private let request = UUID()

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("chat-knowledge-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try KnowledgeStore(root: root.appendingPathComponent("index"))
        let indexer = KnowledgeIndexer(store: store)
        await indexer.configure(embedder: nil, transcriber: nil, models: KnowledgeModelSelection())
        let cache = ChatDocumentExtractionCache()
        let files = root!
        self.store = store
        builder = ChatDocumentContextBuilder(extractionCache: cache)
        knowledge = ChatKnowledge(
            extractionCache: cache,
            engine: { ChatKnowledge.Engine(store: store, indexer: indexer, retriever: KnowledgeRetriever(store: store)) },
            fileURL: { attachment in
                // The app keeps its own copy of an attachment; a test writes that copy here.
                let url = files.appendingPathComponent(attachment.id.uuidString + "-" + attachment.filename)
                try? attachment.imageData?.write(to: url)
                return url
            })
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func document(_ filename: String, _ text: String) -> ChatImageAttachment {
        ChatImageAttachment(filename: filename, mimeType: "text/plain", base64Data: Data(text.utf8).base64EncodedString())
    }

    private func user(_ content: String, _ attachments: [ChatImageAttachment] = []) -> ChatTranscriptMessage {
        ChatTranscriptMessage(role: .user, content: content, imageAttachments: attachments)
    }

    /// 400 numbered lines, about 32,000 characters: more than is pasted into a request as a whole.
    private var manual: String {
        (1...400).map { line in
            line == 250
                ? "De code van de kluis in de kelder is zeskant-41 en wijzigt elk kwartaal."
                : "Regel \(line) van de handleiding beschrijft een onderdeel van de installatie in detail."
        }.joined(separator: "\n")
    }

    private func prepare(_ messages: [ChatTranscriptMessage], libraries: [UUID] = []) async {
        await knowledge.prepareTurn(request: request, session: session, messages: messages, libraries: libraries, offersTools: true)
    }

    func testAChatWithOnlySmallDocumentsGoesExactlyAsBefore() async throws {
        let messages = [user("Vat dit samen.", [document("notitie.txt", "Een korte notitie over de planning van volgende week.")])]
        await prepare(messages)

        let before = try await builder.contexts(for: messages)
        let now = try await knowledge.contexts(for: messages, request: request, builder: builder)
        XCTAssertEqual(now.contexts, before.contexts)
        XCTAssertEqual(now.omittedDocuments, before.omittedDocuments)
        XCTAssertTrue(now.contexts.values.contains { $0.contains("planning van volgende week") })
        let collections = try await store.collections()
        XCTAssertTrue(collections.isEmpty, "nothing is indexed for a chat that fits in its request")
        XCTAssertNil(knowledge.toolScope(for: request))
        let tools = knowledge.tools(for: request, adding: [], advertised: true)
        XCTAssertTrue(tools.isEmpty)
        XCTAssertTrue(knowledge.sources(for: request, citedIn: "Zie [B1].").isEmpty)
    }

    func testALargeDocumentIsSearchedInsteadOfPasted() async throws {
        let big = document("handleiding.txt", manual)
        let small = document("notitie.txt", "Een korte notitie over de planning.")
        let first = user("Hier zijn de bestanden.", [big, small])
        let question = user("Wat is de code van de kluis in de kelder?")
        await prepare([first, question])

        let result = try await knowledge.contexts(for: [first, question], request: request, builder: builder)
        let pasted = try XCTUnwrap(result.contexts[first.id])
        XCTAssertTrue(pasted.contains("korte notitie over de planning"), "the small file is pasted as always")
        XCTAssertFalse(pasted.contains("handleiding.txt"), "the large file is no longer cut down to its first excerpts")
        let found = try XCTUnwrap(result.contexts[question.id])
        XCTAssertTrue(found.contains("searched instead of shown whole: \"handleiding.txt\""))
        XCTAssertTrue(found.contains("[B1] handleiding.txt · lines "))
        XCTAssertTrue(found.contains("zeskant-41"), "the passage from deep inside the file is in front of the model")
        XCTAssertTrue(found.contains("Regel 249 ") && found.contains("Regel 251 "), "with the lines around it")
        XCTAssertTrue(found.contains("knowledge_search"))
        XCTAssertLessThan(found.count, ChatKnowledge.passageBudget + 1_000)
        XCTAssertTrue(result.omittedDocuments.isEmpty)

        // A smaller context leaves less room, and the passages shrink with it.
        let tight = try await knowledge.contexts(for: [first, question], request: request, maximumCharactersPerRequest: 3_000, builder: builder)
        XCTAssertLessThan(try XCTUnwrap(tight.contexts[question.id]).count, 2_000)

        let collection = try await store.collection(session)
        XCTAssertEqual(collection?.kind, .chat, "the chat's collection carries the chat's own ID")
        let sources = try await store.sources(in: session)
        XCTAssertEqual(sources.map(\.title), ["handleiding.txt"])
        XCTAssertEqual(sources.first?.key, big.id.uuidString)

        // The request keeps its meaning from one message to the next: nothing found is written into earlier messages.
        let messages = ChatViewModel.completionMessages(systemPrompt: "", transcript: [first, question][...], includesImages: false)
        XCTAssertFalse(messages.contains { ($0.textContent ?? "").contains("zeskant-41") })
    }

    func testTheModelCanSearchAndReadOnItsOwn() async throws {
        let first = user("Lees dit.", [document("handleiding.txt", manual)])
        await prepare([first, user("Wat staat er over de installatie?")])
        let names = knowledge.tools(for: request, adding: [], advertised: true).map(\.function.name)
        XCTAssertEqual(names, ["knowledge_read", "knowledge_search"])
        XCTAssertTrue(knowledge.tools(for: request, adding: [], advertised: false).isEmpty, "not once the tool rounds are used up")

        var context = ChatToolExecutionContext(
            imageGenerationModelID: nil, baseURL: URL(string: "http://127.0.0.1:1")!, apiKey: nil, imageReferences: [],
            modelSearchPath: "", additionalModelSearchPaths: [])
        context.knowledge = knowledge.toolScope(for: request)
        func run(_ name: String, _ arguments: String) async throws -> [String: Any] {
            let call = MLXChatToolCall(id: "1", function: MLXChatFunctionCall(name: name, arguments: arguments))
            let outcome = try await ChatToolDispatcher.execute(call: call, context: context)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(outcome.content.utf8)) as? [String: Any])
        }

        let search = try await run("knowledge_search", #"{"query": "code kluis kelder", "limit": 3}"#)
        let results = try XCTUnwrap(search["results"] as? [[String: Any]])
        let hit = try XCTUnwrap(results.first { ($0["text"] as? String)?.contains("zeskant-41") == true })
        XCTAssertEqual(hit["source"] as? String, "handleiding.txt")
        let label = try XCTUnwrap(hit["label"] as? String)
        XCTAssertTrue(label.hasPrefix("B"))

        let read = try await run("knowledge_read", #"{"source": "handleiding", "location": "lines 249-251"}"#)
        let text = try XCTUnwrap(read["text"] as? String)
        XCTAssertTrue(text.contains("Regel 249 ") && text.contains("zeskant-41") && text.contains("Regel 251 "))
        XCTAssertNil(read["continues_at"], "the whole place fitted")
        let start = try await run("knowledge_read", #"{"source": "handleiding.txt"}"#)
        XCTAssertTrue((start["text"] as? String)?.hasPrefix("Regel 1 ") == true)
        XCTAssertNotNil(start["continues_at"], "a long file says where to read on")

        for (arguments, code) in [
            (#"{"query": ""}"#, "invalid_arguments"), (#"{"query": "x", "source": "bestaat-niet.pdf"}"#, "source_not_found"),
        ] {
            do {
                _ = try await run("knowledge_search", arguments)
                XCTFail("expected \(code)")
            } catch {
                let payload = ChatToolDispatcher.failurePayload(toolName: "knowledge_search", error: error)
                XCTAssertTrue(payload.contains("\"error_code\":\"\(code)\""), payload)
            }
        }
        do {
            _ = try await run("knowledge_read", #"{"source": "handleiding.txt", "location": "p. 900"}"#)
            XCTFail("expected location_not_found")
        } catch {
            XCTAssertTrue(ChatToolDispatcher.failurePayload(toolName: "knowledge_read", error: error).contains("location_not_found"))
        }

        // The answer names the passage the tool found, and that is what is kept with the answer.
        let sources = knowledge.sources(for: request, citedIn: "De code is zeskant-41 [\(label)].")
        XCTAssertEqual(sources.map(\.label), [label])
        XCTAssertEqual(sources.first?.title, "handleiding.txt")
        XCTAssertEqual(sources.first?.isCited, true)
        XCTAssertTrue(sources.first?.excerpt.contains("zeskant-41") == true)
        let unnamed = knowledge.sources(for: request, citedIn: "Geen idee.")
        XCTAssertFalse(unnamed.isEmpty, "an answer that names nothing still shows what was found for the question")
        XCTAssertTrue(unnamed.allSatisfy { !$0.isCited })

        knowledge.finish(request)
        XCTAssertNil(knowledge.toolScope(for: request))
    }

    func testLabelsGoOnAfterEarlierAnswersAndARemovedAttachmentLeavesTheIndex() async throws {
        let big = document("handleiding.txt", manual)
        let first = user("Wat is de code van de kluis?", [big])
        var answer = ChatTranscriptMessage(role: .assistant, content: "De code is zeskant-41 [B4].")
        answer.knowledgeSources = [ChatKnowledgeSource(
            label: "B4", title: "handleiding.txt", location: "lines 240-255", kind: .document, path: nil, excerpt: "", imagePath: nil, isCited: true)]
        let followUp = user("En wanneer wijzigt de code van de kluis?")
        await prepare([first, answer, followUp])
        let block = try await knowledge.contexts(for: [first, answer, followUp], request: request, builder: builder).contexts[followUp.id]
        XCTAssertTrue(try XCTUnwrap(block).contains("[B5] handleiding.txt"), "a label is never used for two different passages in one chat")
        XCTAssertFalse(try XCTUnwrap(block).contains("[B1]"))

        // The saved answer keeps its sources when the chat is stored and loaded again.
        let restored = try JSONDecoder().decode(ChatTranscriptMessage.self, from: JSONEncoder().encode(answer))
        XCTAssertEqual(restored.knowledgeSources, answer.knowledgeSources)
        let plain = try JSONEncoder().encode(user("Hallo"))
        XCTAssertFalse(String(decoding: plain, as: UTF8.self).contains("knowledgeSources"), "messages without sources are stored as before")

        // The message with the file is deleted: the next turn takes the file out of the index.
        knowledge.finish(request)
        await prepare([user("Een nieuwe vraag zonder bijlage.")])
        let left = try await store.sources(in: session)
        XCTAssertTrue(left.isEmpty)
        XCTAssertNil(knowledge.toolScope(for: request), "with nothing left to search the chat goes as before")
    }

    func testAConnectedLibraryIsSearchedAlongWithTheChat() async throws {
        let library = try await store.createCollection(kind: .library, name: "Werk").id
        try await store.upsertSource(KnowledgeSourceInput(key: "beleid", title: "Beleid.md", content: .text("")), kind: .document, stamp: "1", in: library)
        try await store.replaceChunks(of: "beleid", with: [
            KnowledgeChunkDraft(location: .lines(1, 3), header: "Beleid.md › lines 1-3", text: "Thuiswerken mag drie dagen per week."),
        ], characters: 36, in: library)
        let question = user("Hoeveel dagen mag ik thuiswerken?")
        await prepare([question], libraries: [library, UUID()])

        let found = try await knowledge.contexts(for: [question], request: request, builder: builder)
        let block = try XCTUnwrap(found.contexts[question.id])
        XCTAssertTrue(block.contains("Libraries connected to this chat: \"Werk\"."))
        XCTAssertTrue(block.contains("[B1] Beleid.md · lines 1-3\nThuiswerken mag drie dagen per week."))
        XCTAssertEqual(knowledge.toolScope(for: request)?.collections, [library], "a library that no longer exists is left out")
    }

    func testThePlaceAModelAsksForIsUnderstoodInDutchAndEnglish() {
        typealias Place = ChatKnowledgeTools.Place
        XCTAssertTrue(Place("p. 12").contains(.page(12)))
        XCTAssertTrue(Place("pagina 12-14").contains(.page(14)))
        XCTAssertFalse(Place("blz. 12-14").contains(.page(15)))
        XCTAssertFalse(Place("p. 12").contains(.slide(12)))
        XCTAssertTrue(Place("Slide 3").contains(.slide(3)))
        XCTAssertTrue(Place("dia 3").contains(.slide(3)))
        XCTAssertTrue(Place("regels 100-180").contains(.lines(170, 200)))
        XCTAssertFalse(Place("lines 100-180").contains(.lines(181, 200)))
        XCTAssertTrue(Place("00:12:00-00:15:00").contains(.time(start: 890, end: 950)))
        XCTAssertTrue(Place("12:30").contains(.time(start: 740, end: 760)), "a single moment covers the minute after it")
        XCTAssertFalse(Place("1:00:00").contains(.time(start: 60, end: 90)))
        XCTAssertTrue(Place("sheet omzet").contains(.named("Sheet Omzet 2026")))
        XCTAssertFalse(Place("p. 12").isBounded == false)
        XCTAssertFalse(Place("Inleiding").isBounded)
    }

    func testOnlyUsableSpeechAndTheBestFittingModelsAreChosen() {
        typealias Installed = KnowledgeModelCatalog.Installed
        let vision = "/Users/me/Models/Qwen3-VL-Embedding-2B-8bit"
        var selection = KnowledgeModelCatalog.select(from: [
            Installed(id: "nativ-community/Mistral-Multimodal-Embed-1B-bf16", embeds: true),
            Installed(id: "microsoft/harrier-oss-v1-0.6b", embeds: true), Installed(id: vision, embeds: true),
            Installed(id: "mlx-community/Qwen3-Reranker-4B", reranks: true), Installed(id: "mlx-community/Qwen3-VL-Reranker-2B-8bit", reranks: true),
            Installed(id: "mlx-community/distil-whisper-large-v3", transcribes: true), Installed(id: "mlx-community/whisper-large-v3-turbo", transcribes: true),
            Installed(id: "mlx-community/Qwen4-35B", embeds: false),
        ], preferred: "nativ-community/Mistral-Multimodal-Embed-1B-bf16")
        XCTAssertEqual(selection.embedding, vision, "text requests need a text-capable model")
        XCTAssertEqual(selection.visualEmbedding, "nativ-community/Mistral-Multimodal-Embed-1B-bf16")
        XCTAssertEqual(selection.reranker, "mlx-community/Qwen3-VL-Reranker-2B-8bit")
        XCTAssertEqual(selection.speech, "mlx-community/whisper-large-v3-turbo", "an English-only speech model is not used for Dutch files")

        selection = KnowledgeModelCatalog.select(from: [
            Installed(id: "nativ-community/Mistral-Multimodal-Embed-1B-bf16", embeds: true), Installed(id: "microsoft/harrier-oss-v1-0.6b", embeds: true),
            Installed(id: "mlx-community/distil-whisper-large-v3", transcribes: true),
        ], preferred: nil)
        XCTAssertEqual(selection.embedding, "microsoft/harrier-oss-v1-0.6b")
        XCTAssertEqual(selection.visualEmbedding, "nativ-community/Mistral-Multimodal-Embed-1B-bf16", "a text-only model gets a second model for pictures")
        XCTAssertNil(selection.speech)
        XCTAssertNil(selection.reranker)

        selection = KnowledgeModelCatalog.select(from: [Installed(id: "nativ-community/Mistral-Multimodal-Embed-1B-bf16", embeds: true)], preferred: nil)
        XCTAssertEqual(selection.embedding, "nativ-community/Mistral-Multimodal-Embed-1B-bf16")
        XCTAssertNil(selection.textEmbedder, "pictures by meaning, text by words")
        XCTAssertEqual(KnowledgeModelCatalog.select(from: [], preferred: "x"), KnowledgeModelSelection())
    }
}
