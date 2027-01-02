import Foundation
@testable import NativServerKit
import XCTest

private final class ChatMediaProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let body: String
        switch url.lastPathComponent {
        case "info":
            body = #"{"store_id":"store","contract_version":1,"modality":"video","limits":{}}"#
        case "generations":
            body = #"{"items":[\#(Self.job("succeeded"))],"next_cursor":null}"#
        case "models", "sessions":
            body = #"{"items":[],"next_cursor":null}"#
        case _ where request.httpMethod == "PUT" && url.path.contains("/references/"):
            body = #"{"revision":1}"#
        case "unload-idle":
            guard request.httpMethod == "POST", request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture" else {
                client?.urlProtocol(self, didFailWithError: URLError(.userAuthenticationRequired))
                return
            }
            body = #"{"loaded_models":[],"unloaded":true}"#
        case "server-state":
            body = #"{"active_count":0}"#
        case "job":
            body = Self.job("succeeded")
        case "asset", "wrong", "gone":
            let jobID = url.lastPathComponent == "wrong" ? "another" : "job"
            body = #"{"asset_id":"\#(url.lastPathComponent)","job_id":"\#(jobID)","store_id":"store","modality":"video","filename":"fixture.mp4","mime_type":"video/mp4","byte_size":10,"sha256":"fixture","created_at":1,"trashed":\#(url.lastPathComponent == "gone"),"metadata":{"duration":4.05,"width":1280,"height":704},"revision":1}"#
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
    static func job(_ state: String, asset: String = "asset") -> String {
        #"{"job_id":"job","store_id":"store","session_id":"session","modality":"video","state":"\#(state)","stage":"test","created_at":1,"updated_at":2,"request":{},"profile":{},"revision":1,"asset_id":"\#(asset)"}"#
    }
}

private actor MediaTrace {
    var events = [String]()
    func record(_ event: String) { events.append(event) }
}

@MainActor
final class GenerationChatTests: XCTestCase {
    private let image = #"{"prompt":"A boat","composition":"Low angle","lighting":"Day","style":"Ink","width":1216,"height":832}"#
    private let video = #"{"prompt":"A boat.","motion":"It drifts.","camera":"Pan.","lighting":"Dawn.","soundscape":"Water.","orientation":"landscape"}"#
    private let song = #"{"title":"Test","prompt":"Fixture","arrangement":"Section","production":"Mix","bpm":104,"duration_seconds":180,"instrumental":false,"lyrics":"Testzin"}"#

    func testIntentIsAnExplicitCreationRequest() {
        XCTAssertEqual(GenerationChatPlan.intent("Genereer een nummer over de zee"), .music)
        XCTAssertEqual(GenerationChatPlan.intent("Kan je voor mij een Nederlandstalig liedje maken?"), .music)
        XCTAssertEqual(GenerationChatPlan.intent("Hey Amsi, maak een Nederlandstalig nummer over de stad"), .music)
        XCTAssertEqual(GenerationChatPlan.intent("Genereer een afbeelding van een boot"), .image)
        XCTAssertEqual(GenerationChatPlan.intent("Please create a short video of a boat"), .video)
        XCTAssertEqual(GenerationChatPlan.intent("Maak een filmpje van een boot"), .video)
        for text in ["Hoe genereer ik een video?", "Maak een telefoonnummer", "Genereer een nummer tussen 1 en 10",
                     "Maak een nummer van mijn factuur", "Schrijf een prompt voor een foto", "Wat is het nummer?"] {
            XCTAssertNil(GenerationChatPlan.intent(text), text)
        }
    }

    private func request(_ user: String, model: String = "fixture") -> MLXChatCompletionRequest {
        MLXChatCompletionRequest(model: model, messages: [MLXChatMessage(role: "user", content: user)],
            maxTokens: 200, temperature: 0.1, topK: 10, topP: 0.9, minP: 0)
    }

    func testInvalidFlashPlanRetriesOnceAndNeverExposesTools() async throws {
        let definition = try XCTUnwrap(ChatGenerationToolRegistry.definitions(available: [.music])
            .first { $0.function.name == GenerationChatPlan.music.rawValue })
        let trace = MediaTrace()
        let valid = song
        let user = "Genereer een nummer over de zee"
        let result = try await GenerationChatPlan.music.plan(request: request(user), definition: definition, user: user,
            profile: profile("ace_music_mlx"), imageModelID: nil) { input in
            XCTAssertNil(input.tools)
            XCTAssertTrue(input.messages.first?.textContent?.contains("ACE Music V1 Flash") == true)
            XCTAssertEqual(input.messages.last?.textContent, user)
            let structured = input.responseFormat != nil
            await trace.record(structured ? "schema" : "retry")
            return MLXChatCompletion(model: "fixture", content: structured ? "{}" : valid,
                reasoningContent: nil, toolCalls: [], finishReason: "stop", usage: nil, requestElapsedSeconds: nil)
        }
        let events = await trace.events
        XCTAssertEqual(events, ["schema", "retry"])
        XCTAssertEqual(result.1.function?.name, "generate_music")
        XCTAssertEqual(result.1.function?.arguments, song)
    }

    /// Opt in with an installed model on the Mac. Only the text planner runs.
    func testLocalModelProducesAnImageBrief() async throws {
        guard let model = ProcessInfo.processInfo.environment["NATIV_MEDIA_PLANNER_TEST_MODEL"] else {
            throw XCTSkip("Requires an explicitly selected local chat model")
        }
        let environment = ProcessInfo.processInfo.environment
        let client = NativChatClient(baseURL: URL(string: environment["NATIV_MEDIA_PLANNER_TEST_URL"] ?? "http://127.0.0.1:8181")!,
                                     apiKey: environment["NATIV_INFERENCE_TEST_KEY"])
        let definition = try XCTUnwrap(ChatImageToolRegistry.definitions(canEdit: false).first)
        let user = "Genereer een liggende afbeelding van een rode zeilboot tijdens zonsopkomst."
        let (_, call) = try await GenerationChatPlan.image.plan(request: request(user, model: model),
            definition: definition, user: user, profile: nil, imageModelID: "Qwen-Image-2.1") {
                try await client.completeChat($0)
            }
        let brief = try ChatImageToolRequest(call: call, hasImageReference: false)
        XCTAssertGreaterThan(try XCTUnwrap(brief.width), try XCTUnwrap(brief.height))
        XCTAssertGreaterThan(brief.prompt.count, 60)
    }

    private func profile(_ provider: String, id: String = "local", remote: Bool = false,
                         video: Bool = false, silent: Bool = false) throws -> GenerationProfile {
        let body = """
        {"id":"\(id)","modality":"\(video ? "video" : "music")","provider":"\(provider)",
         "deployment":"\(remote ? "hosted" : "local")","profile_revision":"1","display_name":"Fixture",
         "model":"fixture","qualification":"experimental","readiness":"ready",
         "capabilities":{"vocals":\(provider != "stable_audio_mlx"),"lyrics":true,
         "duration":{"minimum":1,"maximum":120},"operations":["text_to_video"],"presets":{
         "portrait":{"width":704,"height":1280},"draft":{"width":768,"height":448},
         "wrong":{"width":2048,"height":1536,"operation":"image_to_video"},"hd":{"width":1280,"height":704}}},
         "defaults":{"audio_mode":"\(silent ? "silent" : "native_generated")","steps":15}}
        """
        return try JSONDecoder().decode(GenerationProfile.self, from: Data(body.utf8))
    }

    func testPlannerRejectsExtraFieldsAndIncompleteOrInconsistentBriefs() throws {
        for (plan, json) in [(GenerationChatPlan.music, song), (.image, image), (.video, video)] {
            XCTAssertNotNil(plan.validatedCall(json))
            XCTAssertNil(plan.validatedCall(String(json.dropLast()) + #","allow_remote":true}"#))
            XCTAssertNil(plan.validatedCall(String(json.dropLast()) + #","model":"other"}"#))
            XCTAssertNil(plan.validatedCall(#"{"prompt":"test"}"#))
            XCTAssertNil(plan.validatedCall("{"))
        }
        XCTAssertNil(GenerationChatPlan.music.validatedCall(song.replacingOccurrences(of: "false", with: "true")))
        XCTAssertNil(GenerationChatPlan.music.validatedCall(song.replacingOccurrences(of: "Testzin", with: "")))
        XCTAssertNil(GenerationChatPlan.music.validatedCall(song.replacingOccurrences(of: "104", with: "301")))
        XCTAssertNil(GenerationChatPlan.video.validatedCall(video.replacingOccurrences(of: "landscape", with: "diagonal")))
        XCTAssertNil(GenerationChatPlan.image.validatedCall(image.replacingOccurrences(of: "1216", with: "1217")))
    }

    func testImageIncludesAllDesignFieldsAndRespectsMemoryTier() throws {
        let call = try XCTUnwrap(GenerationChatPlan.image.validatedCall(image))
        let request = try ChatImageToolRequest(call: call, hasImageReference: false)
        XCTAssertEqual(request.prompt, "A boat\nLow angle\nDay\nInk")
        XCTAssertEqual(request.width, 1216)
        let plan = GenerationChatPlan.image
        XCTAssertTrue(plan.direction(provider: nil, modelID: "Qwen-Image-2.1", memory: 128 << 30).contains("2048"))
        XCTAssertFalse(plan.direction(provider: nil, modelID: "Qwen-Image-2.1", memory: 16 << 30).contains("2048"))
        for enabled in [false, true] {
            let client = NativImageClient(chatHandoff: enabled)
            let header = try client.makeURLRequest(["prompt": "A boat"], path: "v1/images/generations")
                .value(forHTTPHeaderField: "X-Amsi-Chat-Image")
            XCTAssertEqual(header, enabled ? "1" : nil)
        }
    }

    func testSongRespectsProviderControlsAndFlashBudget() throws {
        let call = try XCTUnwrap(GenerationChatPlan.music.validatedCall(song))
        let args = try ChatGenerationToolArguments.decode(call, modality: .music)
        let flash = try profile("ace_music_mlx")
        let values = try args.request(for: flash)
        XCTAssertEqual(values["lyrics"]?.stringValue, "Testzin")
        XCTAssertEqual(values["instrumental"]?.boolValue, false)
        XCTAssertEqual(values["duration_seconds"]?.integerValue, 120)
        XCTAssertEqual(values["steps"]?.integerValue, 15)
        XCTAssertEqual(values["allow_remote"]?.boolValue, false)
        XCTAssertNil(values["bpm"])
        XCTAssertTrue(values["prompt"]?.stringValue?.contains("104 BPM") == true)
        XCTAssertFalse(args.supports(try profile("stable_audio_mlx")))
        let long = song.replacingOccurrences(of: "Testzin", with: String(repeating: "x", count: 4080))
        let longCall = try XCTUnwrap(GenerationChatPlan.music.validatedCall(long))
        XCTAssertThrowsError(try ChatGenerationToolArguments.decode(longCall, modality: .music).request(for: flash))
        let instrumental = song.replacingOccurrences(of: "false", with: "true").replacingOccurrences(of: "Testzin", with: "")
        let inst = try XCTUnwrap(GenerationChatPlan.music.validatedCall(instrumental))
        let stable = try ChatGenerationToolArguments.decode(inst, modality: .music).request(for: profile("stable_audio_mlx"))
        XCTAssertNil(stable["lyrics"])
        XCTAssertEqual(stable["instrumental"]?.boolValue, true)
    }

    func testAutomaticChoiceNeverEnablesRemoteAndPrefersSelectedLocalModel() throws {
        let remote = try profile("cloud", id: "hosted", remote: true)
        let flash = try profile("ace_music_mlx", id: "ace-music-v1-flash-local")
        let step = try profile("acestep_mlx", id: "acestep-v15-xl-turbo-local")
        XCTAssertNil(ChatGenerationToolExecutor.localProfile([remote], modality: .music, preferred: "hosted"))
        let profiles = [remote, step, flash]
        XCTAssertEqual(ChatGenerationToolExecutor.localProfile(profiles, modality: .music, preferred: nil)?.id, flash.id)
        XCTAssertEqual(ChatGenerationToolExecutor.localProfile(profiles, modality: .music, preferred: step.id)?.id, step.id)
    }

    func testVideoUsesBestCompatiblePresetAndModelSpecificSound() throws {
        let call = try XCTUnwrap(GenerationChatPlan.video.validatedCall(video))
        let args = try ChatGenerationToolArguments.decode(call, modality: .video)
        let ltx = try args.request(for: profile("ltx25_mlx", video: true))
        XCTAssertEqual(ltx["output_preset"]?.stringValue, "hd")
        XCTAssertTrue(ltx["prompt"]?.stringValue?.hasSuffix("Water.") == true)
        let wan = try args.request(for: profile("wan_mlx", video: true, silent: true))
        XCTAssertFalse(wan["prompt"]?.stringValue?.contains("Water.") == true)
        let h3 = try args.request(for: profile("minimax_h3_mlx", video: true))
        XCTAssertTrue(h3["prompt"]?.stringValue?.contains("overall_soundscape: Water.") == true)
    }

    func testSwapOrdersReleaseOnSuccessErrorAndCancellation() async throws {
        for outcome in ["success", "failure", "cancel"] {
            let trace = MediaTrace()
            do {
                try await GenerationChatRun.swapping(release: { await trace.record("release") }) {
                    await trace.record("generate")
                    if outcome == "failure" { throw URLError(.badServerResponse) }
                    if outcome == "cancel" { throw CancellationError() }
                }
                XCTAssertEqual(outcome, "success")
            } catch is CancellationError { XCTAssertEqual(outcome, "cancel") }
              catch { XCTAssertEqual(outcome, "failure") }
            let events = await trace.events
            XCTAssertEqual(events, ["release", "generate", "release"])
        }
    }

    func testBusyChatDoesNotStartWorker() async {
        do {
            try await GenerationChatRun.swapping(release: { throw URLError(.timedOut) }) {
                XCTFail("Should not run a media model beside an active chat model")
            }
            XCTFail("Expected failure")
        } catch { XCTAssertEqual((error as? URLError)?.code, .timedOut) }
    }

    func testCleanupUsesOnlyAuthenticatedLoopback() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ChatMediaProtocol.self]
        let session = URLSession(configuration: configuration)
        func run(_ host: String) -> GenerationChatRun {
            GenerationChatRun(local: .init(baseURL: URL(string: "http://\(host):8181")!, apiKey: "fixture")) { _ in }
        }
        try await run("127.0.0.1").releaseModels(session: session)
        do {
            try await run("remote.invalid").releaseModels(session: session)
            XCTFail("Should not be able to unload remote models")
        } catch { XCTAssertEqual((error as? GenerationAPIError)?.code, "not_local") }
    }

    func testFailureKeepsSubmittedJobCard() throws {
        let failed = reference.includingFailure(#"{"ok":false,"error":"Generation interrupted"}"#)
        XCTAssertEqual(GenerationChatJobReference.parse(failed), reference)
        XCTAssertTrue(failed.contains("Generation interrupted"))
        XCTAssertFalse(failed.contains("succeeded"))
    }

    func testAttachmentIsLinkedExactlyOnceAfterPresentationEnds() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ChatSessionStore(chatDirectory: directory.appendingPathComponent("chats"))
        let message = ChatTranscriptMessage(role: .tool, content: String(decoding: try JSONEncoder().encode(reference), as: UTF8.self),
                                            toolCallID: "test", toolName: "generate_video", toolStatus: .succeeded)
        let session = ChatSession(id: UUID(), title: "Test", createdAt: .now, updatedAt: .now, messages: [message])
        XCTAssertTrue(store.saveSession(session))
        let activity = InferenceActivityCoordinator()
        let operation = UUID()
        XCTAssertTrue(activity.begin(resource: .chat(session.id), windowID: UUID(), operationID: operation))
        let outbox = GenerationReferenceOutbox(url: directory.appendingPathComponent("outbox.json"))
        let bridge = GenerationChatReferenceBridge(store: store, activity: activity, changes: PersistedDataChangeHub(), outbox: outbox)
        let client = client()
        let library = GenerationLibraryObserver(modality: .video, journal: .init(url: directory.appendingPathComponent("intents.json")),
                                                outbox: outbox, makeClient: { _, _ in client })
        library.connect(client.connection)
        defer { library.connect(nil) }
        for _ in 0..<200 where library.assets["asset"] == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(library.assets["asset"])
        try await bridge.reconcile(library: library, client: client)
        XCTAssertEqual(store.loadSessions().first?.messages.first?.generationAssets.count, 0)
        activity.end(resource: .chat(session.id), operationID: operation)
        try await bridge.reconcile(library: library, client: client)
        try await bridge.reconcile(library: library, client: client)
        let linked = store.loadSessions().first?.messages.first?.generationAssets
        XCTAssertEqual(linked?.map(\.assetID), ["asset"])
    }

    private let reference = GenerationChatJobReference(storeID: "store", jobID: "job", sessionID: "session", modality: .video)
    private func client() -> NativGenerationClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ChatMediaProtocol.self]
        return NativGenerationClient(modality: .video,
            connection: .init(baseURL: URL(string: "https://fixture.invalid")!, apiKey: "fixture", storeID: "store"),
            session: URLSession(configuration: configuration))
    }

    func testSubmittedCardPrecedesVerifiedReceipt() async throws {
        let job = try JSONDecoder().decode(GenerationJob.self, from: Data(ChatMediaProtocol.job("running").utf8))
        var submitted: String?
        let run = GenerationChatRun(local: nil) { submitted = $0 }
        let result = try await run.wait(for: job, reference: reference, client: client(), localWorker: true)
        XCTAssertEqual(GenerationChatJobReference.parse(submitted ?? ""), reference)
        XCTAssertFalse(submitted?.contains("succeeded") == true)
        XCTAssertEqual(GenerationChatJobReference.parse(result), reference)
        XCTAssertTrue(result.contains("fixture.mp4"))
        XCTAssertTrue(result.contains("succeeded"))
        let receipt = try JSONDecoder().decode([String: String].self, from: Data(result.utf8))
        XCTAssertEqual(receipt["duration_seconds"], "4.1")
        XCTAssertEqual(receipt["width"], "1280")
        XCTAssertEqual(receipt["audio"], "silent")
    }

    func testNoSuccessForUncertainFailedOrMismatchedAssets() async throws {
        for (state, asset) in [("failed", "asset"), ("retrieval_pending", "asset"), ("submission_unknown", "asset"),
                               ("succeeded", "gone"), ("succeeded", "wrong"), ("cancelled", "asset")] {
            let job = try JSONDecoder().decode(GenerationJob.self, from: Data(ChatMediaProtocol.job(state, asset: asset).utf8))
            do {
                _ = try await GenerationChatRun.output(job, reference: reference, client: client())
                XCTFail("Expected no output for \(state), \(asset)")
            } catch {}
        }
    }
}
