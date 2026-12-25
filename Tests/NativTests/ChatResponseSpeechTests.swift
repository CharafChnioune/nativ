import Foundation
import XCTest
@testable import NativServerKit

final class NativAudioSpeechClientTests: XCTestCase {
    func testSpeechRequestUsesConfiguredServerModelAndAuthorization() throws {
        let client = NativAudioClient(
            baseURL: try XCTUnwrap(URL(string: "http://speech-runtime.local:49152")),
            apiKey: "test-token",
            timeout: 123
        )
        let text = "A response with \"quotes\", a newline\nκαι ελληνικά."
        let request = try client.makeSpeechURLRequest(text: text, model: "local-owner/tts")

        XCTAssertEqual(request.url?.absoluteString, "http://speech-runtime.local:49152/v1/audio/speech")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.timeoutInterval, 123)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-token")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "audio/wav")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["input"] as? String, text)
        XCTAssertEqual(body["model"] as? String, "local-owner/tts")
        XCTAssertEqual(body["response_format"] as? String, "wav")
        XCTAssertEqual(body["stream"] as? Bool, false)
    }

    func testSynthesisReturnsAudioData() async throws {
        let data = try await client(host: "success").synthesize(text: "Hello", model: "tts")
        XCTAssertEqual(data, Data("test-audio".utf8))
    }

    func testSynthesisSurfacesServerError() async throws {
        do {
            _ = try await client(host: "failure").synthesize(text: "Hello", model: "tts")
            XCTFail("Expected the server error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Model could not be loaded"))
        }
    }

    func testSynthesisRejectsEmptyAudio() async throws {
        do {
            _ = try await client(host: "empty").synthesize(text: "Hello", model: "tts")
            XCTFail("Expected an empty audio error")
        } catch NativAudioSpeechError.emptyAudio {
        }
    }

    func testSpeechLanguageIsSentAsLangCodeOnlyWhenGiven() throws {
        let client = NativAudioClient(baseURL: try XCTUnwrap(URL(string: "http://127.0.0.1:8181")))
        func body(_ language: String?) throws -> [String: Any] {
            let request = try client.makeSpeechURLRequest(text: "Drie, niet vier.", model: "local/chatterbox", language: language)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        }
        XCTAssertEqual(try body("nl")["lang_code"] as? String, "nl")
        XCTAssertNil(try body(nil)["lang_code"])
    }

    func testTranscriptionAlwaysAsksToTranscribeAndSendsALanguageOnlyWhenGiven() throws {
        let client = NativAudioClient(baseURL: try XCTUnwrap(URL(string: "http://127.0.0.1:8181")))
        func body(_ language: String?) throws -> String {
            let request = client.makeURLRequest(audioData: Data([0, 0]), fileName: "utterance.wav", model: "local/whisper",
                                                language: language, boundary: "test")
            return String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
        }
        XCTAssertTrue(try body("nl").contains("name=\"language\"\r\n\r\nnl\r\n"))
        XCTAssertFalse(try body(nil).contains("name=\"language\""))
        // Never Whisper's "translate" task, which would answer in English.
        for language in ["nl", nil] { XCTAssertTrue(try body(language).contains("name=\"task\"\r\n\r\ntranscribe\r\n")) }
    }

    private func client(host: String) throws -> NativAudioClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SpeechURLProtocol.self]
        return NativAudioClient(
            baseURL: try XCTUnwrap(URL(string: "http://\(host)")),
            sessionConfiguration: configuration
        )
    }
}

private final class SpeechURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let failed = request.url?.host == "failure"
        let data = failed ? Data(#"{"detail":"Model could not be loaded"}"#.utf8)
            : request.url?.host == "empty" ? Data() : Data("test-audio".utf8)
        let response = HTTPURLResponse(
            url: request.url!, statusCode: failed ? 500 : 200,
            httpVersion: nil, headerFields: ["Content-Type": failed ? "application/json" : "audio/wav"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
final class ChatResponseSpeechTests: XCTestCase {
    private var settings: NativSettings { NativSettings(textToSpeechModelID: "local-owner/tts") }

    func testResponseIsSynthesizedAndPlaybackCompletionResetsState() async {
        let played = expectation(description: "Audio played")
        let playback = TestSpeechPlayback(onPlay: { played.fulfill() })
        var receivedText: String?
        var receivedSettings: NativSettings?
        let speech = ChatResponseSpeech(synthesize: { text, _, settings in
            receivedText = text
            receivedSettings = settings
            return Data([1, 2, 3])
        }, makePlayback: { data in
            XCTAssertEqual(data, Data([1, 2, 3]))
            return playback
        })
        let id = UUID()
        speech.toggle(messageID: id, text: "The response", settings: settings)
        XCTAssertEqual(speech.phase, .generating)
        await fulfillment(of: [played], timeout: 2)
        XCTAssertEqual(receivedText, "The response")
        XCTAssertEqual(receivedSettings?.textToSpeechModelID, "local-owner/tts")
        XCTAssertEqual(speech.messageID, id)
        XCTAssertEqual(speech.phase, .playing)
        playback.onFinish?(nil)
        XCTAssertNil(speech.messageID)
        XCTAssertEqual(speech.phase, .idle)
        XCTAssertNil(speech.errorMessage)
    }

    func testStoppingPendingSynthesisNeverStartsPlayback() async {
        let started = expectation(description: "Synthesis started")
        let returned = expectation(description: "Synthesis returned")
        let retried = expectation(description: "Retry played")
        var continuation: CheckedContinuation<Data, Never>?
        var playbackCount = 0
        var synthesisCount = 0
        let speech = ChatResponseSpeech(synthesize: { _, _, _ in
            synthesisCount += 1
            if synthesisCount > 1 { return Data([2]) }
            let data = await withCheckedContinuation { continuation = $0; started.fulfill() }
            defer { returned.fulfill() }
            return data
        }, makePlayback: { data in
            playbackCount += 1
            XCTAssertEqual(data, Data([2]))
            return TestSpeechPlayback(onPlay: { retried.fulfill() })
        })
        let id = UUID()
        speech.toggle(messageID: id, text: "Response", settings: settings)
        await fulfillment(of: [started], timeout: 2)
        speech.toggle(messageID: id, text: "Response", settings: settings)
        continuation?.resume(returning: Data([1]))
        await fulfillment(of: [returned], timeout: 2)
        XCTAssertEqual(playbackCount, 0)
        XCTAssertEqual(speech.phase, .idle)
        XCTAssertNil(speech.errorMessage)
        speech.toggle(messageID: id, text: "Response", settings: settings)
        await fulfillment(of: [retried], timeout: 2)
        XCTAssertEqual(synthesisCount, 2)
        speech.stop()
    }

    func testSelectingAnotherResponseDiscardsOlderSynthesis() async {
        let firstStarted = expectation(description: "First started")
        let firstReturned = expectation(description: "First returned")
        let secondPlayed = expectation(description: "Second played")
        var firstContinuation: CheckedContinuation<Data, Never>?
        var playedData: [Data] = []
        let playback = TestSpeechPlayback(onPlay: { secondPlayed.fulfill() })
        let speech = ChatResponseSpeech(synthesize: { text, _, _ in
            if text == "First" {
                let data = await withCheckedContinuation { firstContinuation = $0; firstStarted.fulfill() }
                defer { firstReturned.fulfill() }
                return data
            }
            return Data([2])
        }, makePlayback: { data in playedData.append(data); return playback })
        speech.toggle(messageID: UUID(), text: "First", settings: settings)
        await fulfillment(of: [firstStarted], timeout: 2)
        let secondID = UUID()
        speech.toggle(messageID: secondID, text: "Second", settings: settings)
        await fulfillment(of: [secondPlayed], timeout: 2)
        firstContinuation?.resume(returning: Data([1]))
        await fulfillment(of: [firstReturned], timeout: 2)
        XCTAssertEqual(playedData, [Data([2])])
        XCTAssertEqual(speech.messageID, secondID)
        XCTAssertEqual(speech.phase, .playing)
        speech.stop()
    }

    func testSwitchingPlaybackStopsPreviousPlayerAndIgnoresItsCompletion() async {
        let firstPlayed = expectation(description: "First played")
        let secondPlayed = expectation(description: "Second played")
        let first = TestSpeechPlayback(onPlay: { firstPlayed.fulfill() })
        let second = TestSpeechPlayback(onPlay: { secondPlayed.fulfill() })
        let speech = ChatResponseSpeech(synthesize: { text, _, _ in Data(text.utf8) },
                                        makePlayback: { $0 == Data("First".utf8) ? first : second })
        speech.toggle(messageID: UUID(), text: "First", settings: settings)
        await fulfillment(of: [firstPlayed], timeout: 2)
        let oldCompletion = first.onFinish
        let secondID = UUID()
        speech.toggle(messageID: secondID, text: "Second", settings: settings)
        await fulfillment(of: [secondPlayed], timeout: 2)
        XCTAssertEqual(first.stopCount, 1)
        oldCompletion?("Old decoding error")
        XCTAssertEqual(speech.messageID, secondID)
        XCTAssertNil(speech.errorMessage)
        speech.toggle(messageID: secondID, text: "Second", settings: settings)
        XCTAssertEqual(second.stopCount, 1)
        XCTAssertEqual(speech.phase, .idle)
    }

    func testFailureCanBeRetriedAndPlaybackErrorsResetState() async {
        let failed = expectation(description: "Synthesis failed")
        let played = expectation(description: "Retry played")
        var attempt = 0
        let playback = TestSpeechPlayback(onPlay: { played.fulfill() })
        let speech = ChatResponseSpeech(synthesize: { _, _, _ in
            attempt += 1
            if attempt == 1 {
                defer { failed.fulfill() }
                throw URLError(.cannotConnectToHost)
            }
            return Data([1])
        }, makePlayback: { _ in playback })
        let id = UUID()
        speech.toggle(messageID: id, text: "Response", settings: settings)
        await fulfillment(of: [failed], timeout: 2)
        XCTAssertEqual(speech.phase, .idle)
        XCTAssertNotNil(speech.errorMessage)
        speech.toggle(messageID: id, text: "Response", settings: settings)
        await fulfillment(of: [played], timeout: 2)
        XCTAssertNil(speech.errorMessage)
        playback.onFinish?("Audio decoding failed")
        XCTAssertEqual(speech.errorMessage, "Audio decoding failed")
        XCTAssertEqual(speech.phase, .idle)
    }

    func testPlaybackRefusalSurfacesError() async {
        let attempted = expectation(description: "Playback attempted")
        let playback = TestSpeechPlayback(onPlay: { attempted.fulfill() }, canPlay: false)
        let speech = ChatResponseSpeech(synthesize: { _, _, _ in Data([1]) }, makePlayback: { _ in playback })
        speech.toggle(messageID: UUID(), text: "Response", settings: settings)
        await fulfillment(of: [attempted], timeout: 2)
        XCTAssertEqual(speech.phase, .idle)
        XCTAssertNotNil(speech.errorMessage)
        XCTAssertEqual(playback.stopCount, 1)
    }

    func testInvalidAudioSurfacesNativePlayerError() async {
        let synthesized = expectation(description: "Invalid audio returned")
        let speech = ChatResponseSpeech(synthesize: { _, _, _ in
            defer { synthesized.fulfill() }
            return Data("not audio".utf8)
        })
        speech.toggle(messageID: UUID(), text: "Response", settings: settings)
        await fulfillment(of: [synthesized], timeout: 2)
        XCTAssertEqual(speech.phase, .idle)
        XCTAssertNil(speech.messageID)
        XCTAssertNotNil(speech.errorMessage)
    }

    func testMissingModelAndEmptyResponseDoNotGenerateAudio() {
        let speech = ChatResponseSpeech(synthesize: { _, _, _ in
            XCTFail("Should not request synthesis")
            return Data()
        })
        speech.toggle(messageID: UUID(), text: "Response", settings: NativSettings())
        XCTAssertTrue(speech.errorMessage?.contains("text-to-speech model") == true)
        speech.toggle(messageID: UUID(), text: " \n ", settings: settings)
        XCTAssertNil(speech.errorMessage)
        XCTAssertEqual(speech.phase, .idle)
    }

    func testReplayAfterCompletionAndStopReusesAudio() async {
        var synthesisCount = 0
        let playback = TestSpeechPlayback()
        let speech = ChatResponseSpeech(synthesize: { _, _, _ in
            synthesisCount += 1
            return Data([1, 2, 3])
        }, makePlayback: { data in
            XCTAssertEqual(data, Data([1, 2, 3]))
            return playback
        })
        let id = UUID()
        await playResponse(speech, playback: playback, id: id)
        playback.onFinish?(nil)
        await playResponse(speech, playback: playback, id: id)
        speech.stop()
        await playResponse(speech, playback: playback, id: id)
        XCTAssertEqual(synthesisCount, 1)
        speech.stop()
    }

    func testReplayExpiresFiveMinutesAfterGenerationWithoutExtendingOnCacheHit() async {
        var time = ContinuousClock.now
        var synthesisCount = 0
        let playback = TestSpeechPlayback()
        let speech = ChatResponseSpeech(synthesize: { _, _, _ in
            synthesisCount += 1
            return Data([1])
        }, makePlayback: { _ in playback }, now: { time })
        let id = UUID()
        await playResponse(speech, playback: playback, id: id)
        time = time.advanced(by: .seconds(299))
        await playResponse(speech, playback: playback, id: id)
        XCTAssertEqual(synthesisCount, 1)
        time = time.advanced(by: .seconds(1))
        await playResponse(speech, playback: playback, id: id)
        XCTAssertEqual(synthesisCount, 2)
        speech.stop()
    }

    func testExpiredAudioIsReleasedWithoutAnotherPlaybackRequest() async {
        let released = expectation(description: "Expired audio buffer released")
        let playback = TestSpeechPlayback()
        let speech = ChatResponseSpeech(synthesize: { _, _, _ in
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: 1024, alignment: 1)
            buffer.initializeMemory(as: UInt8.self, repeating: 0, count: 1024)
            return Data(bytesNoCopy: buffer, count: 1024, deallocator: .custom { buffer, _ in
                buffer.deallocate()
                released.fulfill()
            })
        }, makePlayback: { _ in playback }, cacheLifetime: .milliseconds(100))
        await playResponse(speech, playback: playback, id: UUID())
        speech.stop()
        await fulfillment(of: [released], timeout: 2)
        // Keep the controller alive throughout expiry, as it is while the transcript is visible.
        XCTAssertEqual(speech.phase, .idle)
    }

    func testCacheSeparatesResponseTextModelServerAndCredentials() async {
        var synthesisCount = 0
        let playback = TestSpeechPlayback()
        let speech = ChatResponseSpeech(synthesize: { _, _, _ in
            synthesisCount += 1
            return Data([1])
        }, makePlayback: { _ in playback })
        let id = UUID()
        var otherModel = settings
        otherModel.textToSpeechModelID = "local-owner/other-tts"
        var otherServer = settings
        otherServer.serverPort += 1
        var otherCredentials = settings
        otherCredentials.serverAPIKey = "another-token"
        let requests: [(UUID, String, NativSettings)] = [
            (id, "Response", settings),
            (UUID(), "Response", settings),
            (id, "Edited response", settings),
            (id, "Response", otherModel),
            (id, "Response", otherServer),
            (id, "Response", otherCredentials),
        ]
        for (index, request) in requests.enumerated() {
            await playResponse(speech, playback: playback, id: request.0, text: request.1, settings: request.2)
            XCTAssertEqual(synthesisCount, index + 1)
        }
        await playResponse(speech, playback: playback, id: id)
        XCTAssertEqual(synthesisCount, requests.count)
        speech.stop()
    }

    func testCacheEvictsLeastRecentlyPlayedAudioToStayWithinByteLimit() async {
        var synthesisCount = 0
        let playback = TestSpeechPlayback()
        let speech = ChatResponseSpeech(synthesize: { _, _, _ in
            synthesisCount += 1
            return Data([1, 2])
        }, makePlayback: { _ in playback }, cacheByteLimit: 4)
        let first = UUID(), second = UUID(), third = UUID()
        for id in [first, second, first, third, first] {
            await playResponse(speech, playback: playback, id: id)
        }
        XCTAssertEqual(synthesisCount, 3)
        await playResponse(speech, playback: playback, id: second)
        XCTAssertEqual(synthesisCount, 4)
        speech.stop()
    }

    func testOversizedAudioPlaysWithoutBeingCached() async {
        var synthesisCount = 0
        let playback = TestSpeechPlayback()
        let speech = ChatResponseSpeech(synthesize: { _, _, _ in
            synthesisCount += 1
            return Data([1, 2, 3])
        }, makePlayback: { _ in playback }, cacheByteLimit: 2)
        let id = UUID()
        await playResponse(speech, playback: playback, id: id)
        await playResponse(speech, playback: playback, id: id)
        XCTAssertEqual(synthesisCount, 2)
        speech.stop()
    }

    func testPlaybackErrorEvictsCachedAudio() async {
        var synthesisCount = 0
        let playback = TestSpeechPlayback()
        let speech = ChatResponseSpeech(synthesize: { _, _, _ in
            synthesisCount += 1
            return Data([1])
        }, makePlayback: { _ in playback })
        let id = UUID()
        await playResponse(speech, playback: playback, id: id)
        await playResponse(speech, playback: playback, id: id)
        XCTAssertEqual(synthesisCount, 1)
        playback.onFinish?("Audio decoding failed")
        await playResponse(speech, playback: playback, id: id)
        XCTAssertEqual(synthesisCount, 2)
        XCTAssertNil(speech.errorMessage)
        speech.stop()
    }

    func testAutomaticSpeechDownloadsTheDefaultVoiceAndReplaysWithoutPreparingServerAgain() async {
        let playback = TestSpeechPlayback()
        var steps: [String] = []
        var speech: ChatResponseSpeech!
        let preparation = ChatSpeechPreparation(
            resolveModel: { settings in
                XCTAssertNil(settings.textToSpeechModelID)
                steps.append("resolve")
                return .init(id: ChatSpeechPreparation.defaultModelID, isInstalled: false)
            },
            downloadModel: { selected, settings in
                XCTAssertEqual(selected.id, "mlx-community/chatterbox-fp16")
                XCTAssertEqual(settings.textToSpeechModelID, selected.id)
                XCTAssertEqual(speech.phase, .downloading)
                speech.updateDownloadProgress(0.5)
                XCTAssertEqual(speech.statusText, "Downloading voice… 50%")
                steps.append("download")
            },
            prepareServer: { _ in
                XCTAssertEqual(speech.phase, .startingServer)
                steps.append("server")
            }
        )
        speech = ChatResponseSpeech(synthesize: { _, _, settings in
            XCTAssertEqual(settings.textToSpeechModelID, "mlx-community/chatterbox-fp16")
            steps.append("synthesize")
            return Data([1])
        }, makePlayback: { _ in steps.append("play"); return playback })
        let id = UUID()
        await playResponse(speech, playback: playback, id: id, settings: NativSettings(), preparation: preparation)
        XCTAssertEqual(steps, ["resolve", "download", "server", "synthesize", "play"])
        steps.removeAll()
        // Cached playback does not need a server or even a model still present on disk.
        await playResponse(speech, playback: playback, id: id, settings: NativSettings(), preparation: preparation)
        XCTAssertEqual(steps, ["resolve", "play"])
        speech.stop()
        XCTAssertNil(speech.preparingModelID)
        XCTAssertNil(speech.downloadProgress)
    }

    func testAutomaticSpeechUsesInstalledModelWithoutDownloadingFallback() async {
        let playback = TestSpeechPlayback()
        let preparation = ChatSpeechPreparation(
            resolveModel: { _ in .init(id: "local-owner/installed-tts", isInstalled: true) },
            downloadModel: { _, _ in XCTFail("Installed voices should not download") },
            prepareServer: { _ in }
        )
        let speech = ChatResponseSpeech(synthesize: { _, _, settings in
            XCTAssertEqual(settings.textToSpeechModelID, "local-owner/installed-tts")
            return Data([1])
        }, makePlayback: { _ in playback })
        await playResponse(speech, playback: playback, id: UUID(), settings: NativSettings(), preparation: preparation)
        speech.stop()
    }

    func testCancellingDownloadPreventsServerStartupAndPlayback() async {
        let started = expectation(description: "Download started")
        let returned = expectation(description: "Download returned after cancellation")
        var continuation: CheckedContinuation<Void, Never>?
        let preparation = ChatSpeechPreparation(
            resolveModel: { _ in .init(id: ChatSpeechPreparation.defaultModelID, isInstalled: false) },
            downloadModel: { _, _ in
                await withCheckedContinuation { continuation = $0; started.fulfill() }
                returned.fulfill()
            },
            prepareServer: { _ in XCTFail("Cancelled requests must not start a server") }
        )
        let speech = ChatResponseSpeech(synthesize: { _, _, _ in
            XCTFail("Cancelled download must not generate speech")
            return Data()
        })
        let id = UUID()
        speech.toggle(messageID: id, text: "Response", settings: NativSettings(), preparation: preparation)
        await fulfillment(of: [started], timeout: 2)
        XCTAssertEqual(speech.phase, .downloading)
        speech.toggle(messageID: id, text: "Response", settings: NativSettings(), preparation: preparation)
        continuation?.resume()
        await fulfillment(of: [returned], timeout: 2)
        XCTAssertEqual(speech.phase, .idle)
        XCTAssertNil(speech.errorMessage)
    }

    func testPreparationFailureCanBeRetried() async {
        for failingStage in ["download", "server"] {
            let failed = expectation(description: "Preparation failed at \(failingStage)")
            var shouldFail = true
            let playback = TestSpeechPlayback()
            let preparation = ChatSpeechPreparation(
                resolveModel: { _ in .init(id: ChatSpeechPreparation.defaultModelID, isInstalled: false) },
                downloadModel: { _, _ in
                    if shouldFail && failingStage == "download" {
                        defer { failed.fulfill() }
                        throw URLError(.notConnectedToInternet)
                    }
                },
                prepareServer: { _ in
                    if shouldFail {
                        XCTAssertEqual(failingStage, "server", "Failed downloads must not start a server")
                        defer { failed.fulfill() }
                        throw URLError(.cannotConnectToHost)
                    }
                }
            )
            let speech = ChatResponseSpeech(synthesize: { _, _, _ in
                XCTAssertFalse(shouldFail)
                return Data([1])
            }, makePlayback: { _ in playback })
            let id = UUID()
            speech.toggle(messageID: id, text: "Response", settings: NativSettings(), preparation: preparation)
            await fulfillment(of: [failed], timeout: 2)
            XCTAssertEqual(speech.phase, .idle)
            XCTAssertNotNil(speech.errorMessage)
            shouldFail = false
            await playResponse(speech, playback: playback, id: id, settings: NativSettings(), preparation: preparation)
            XCTAssertNil(speech.errorMessage)
            speech.stop()
        }
    }

    func testAutomaticSpeechDownloadsFallbackWhenCacheDoesNotExist() async {
        let cache = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("hub", isDirectory: true)
        let settings = NativSettings(modelSearchPath: cache.path)
        let playback = TestSpeechPlayback()
        var didDownload = false
        let preparation = ChatSpeechPreparation(
            resolveModel: ChatSpeechPreparation.resolveModel(for:),
            downloadModel: { selected, _ in
                XCTAssertEqual(selected, .init(id: ChatSpeechPreparation.defaultModelID, isInstalled: false))
                didDownload = true
            },
            prepareServer: { _ in }
        )
        let speech = ChatResponseSpeech(synthesize: { _, _, settings in
            XCTAssertTrue(didDownload)
            XCTAssertEqual(settings.textToSpeechModelID, ChatSpeechPreparation.defaultModelID)
            return Data([1])
        }, makePlayback: { _ in playback })

        await playResponse(speech, playback: playback, id: UUID(), settings: settings, preparation: preparation)

        XCTAssertTrue(didDownload)
        XCTAssertNil(speech.errorMessage)
        speech.stop()
    }

    func testAutomaticModelResolutionRejectsCachePathThatIsAFile() async throws {
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: cache)
        defer { try? FileManager.default.removeItem(at: cache) }

        do {
            _ = try await ChatSpeechPreparation.resolveModel(for: NativSettings(modelSearchPath: cache.path))
            XCTFail("Invalid cache paths must not be treated as an empty model library")
        } catch LocalModelDiscoveryError.notDirectory(let path) {
            XCTAssertEqual(path, cache.path)
        }
    }

    func testAutomaticModelSelectionPrefersInstalledChoiceOtherwiseTheDefaultVoice() {
        func local(_ id: String, capabilities: Set<LocalModelCapability>) -> LocalModel {
            LocalModel(
                repoID: id, snapshotURL: nil, modifiedAt: nil, sizeBytes: nil,
                parameterCount: nil, quantizationBits: nil, quantizationGroupSize: nil,
                contextSize: nil, provider: nil, capabilities: capabilities, drafterKind: nil, hiddenSize: nil
            )
        }
        let first = local("a/voice", capabilities: [.textToSpeech])
        let preferred = local("z/voice", capabilities: [.textToSpeech])
        let language = local("a/chat", capabilities: [.text])
        let chatterbox = local("mlx-community/chatterbox-fp16", capabilities: [.textToSpeech])
        XCTAssertEqual(
            ChatSpeechPreparation.selectModel(preferredModelID: preferred.repoID, installedModels: [first, preferred, language]),
            .init(id: preferred.repoID, isInstalled: true)
        )
        XCTAssertEqual(ChatSpeechPreparation.selectModel(preferredModelID: "removed/voice", installedModels: [chatterbox]),
                       .init(id: "removed/voice", isInstalled: false))
        for preference: String? in [nil, "a/chat"] {
            XCTAssertEqual(
                ChatSpeechPreparation.selectModel(preferredModelID: preference, installedModels: [preferred, language, first]),
                .init(id: "mlx-community/chatterbox-fp16", isInstalled: false)
            )
            XCTAssertEqual(
                ChatSpeechPreparation.selectModel(preferredModelID: preference, installedModels: [first, chatterbox, language]),
                .init(id: "mlx-community/chatterbox-fp16", isInstalled: true)
            )
        }
    }

    func testAmsisVoiceIsPhononForDutchAndEnglishWhenInstalledElseTheReadAloudVoice() {
        func voice(_ id: String) -> LocalModel {
            LocalModel(
                repoID: id, snapshotURL: nil, modifiedAt: nil, sizeBytes: nil,
                parameterCount: nil, quantizationBits: nil, quantizationGroupSize: nil,
                contextSize: nil, provider: nil, capabilities: [.textToSpeech], drafterKind: nil, hiddenSize: nil
            )
        }
        let readAloud = ChatSpeechPreparation.Model(id: ChatSpeechPreparation.defaultModelID, isInstalled: true)
        let dutch = "Morgen gaan we met de trein naar Amsterdam en daarna naar huis."
        let english = "Tomorrow we take the train to Amsterdam and then go home."
        let french = "Demain nous prenons le train pour Amsterdam et ensuite nous rentrons."
        let both = [voice("gradium/phonon-40m-nl"), voice("gradium/phonon-40m-en"), voice(readAloud.id)]
        XCTAssertEqual(ChatSpeechPreparation.conversationModel(for: dutch, readAloud: readAloud, installedModels: both),
                       .init(id: "gradium/phonon-40m-nl", isInstalled: true))
        XCTAssertEqual(ChatSpeechPreparation.conversationModel(for: english, readAloud: readAloud, installedModels: both),
                       .init(id: "gradium/phonon-40m-en", isInstalled: true))
        XCTAssertEqual(ChatSpeechPreparation.conversationModel(for: "15.", readAloud: readAloud,
                                                              installedModels: both, utterance: dutch).id, "gradium/phonon-40m-nl")
        // No Phonon voice for the language, or the model is not on this Mac: the read-aloud voice speaks.
        XCTAssertEqual(ChatSpeechPreparation.conversationModel(for: french, readAloud: readAloud, installedModels: both), readAloud)
        XCTAssertEqual(ChatSpeechPreparation.conversationModel(for: dutch, readAloud: readAloud, installedModels: [voice(readAloud.id)]), readAloud)
    }

    private func playResponse(
        _ speech: ChatResponseSpeech, playback: TestSpeechPlayback, id: UUID,
        text: String = "Response", settings: NativSettings? = nil,
        preparation: ChatSpeechPreparation? = nil
    ) async {
        let played = expectation(description: "Response played")
        playback.onPlay = { played.fulfill() }
        speech.stop()
        speech.toggle(messageID: id, text: text, settings: settings ?? self.settings, preparation: preparation)
        await fulfillment(of: [played], timeout: 2)
        XCTAssertEqual(speech.phase, .playing)
    }

    func testChatterboxGetsTheLanguageOfTheText() {
        XCTAssertEqual(ChatResponseSpeech.language(of: "Morgen gaan we met de trein naar Amsterdam en daarna naar huis.", model: "mlx-community/chatterbox-fp16"), "nl")
        XCTAssertEqual(ChatResponseSpeech.language(of: "Tomorrow we take the train to Amsterdam and then go home.", model: "mlx-community/chatterbox-fp16"), "en")
        XCTAssertEqual(ChatResponseSpeech.language(of: "I morgen tar vi toget til Oslo, og etterpå skal vi spise middag hjemme hos bestemor.", model: "mlx-community/chatterbox-fp16"), "no")
        XCTAssertEqual(ChatResponseSpeech.language(of: "明天我们坐火车去北京，然后回家吃晚饭。", model: "mlx-community/chatterbox-fp16"), "zh")
        XCTAssertNil(ChatResponseSpeech.language(of: "Morgen gaan we naar Amsterdam.", model: "mlx-community/Kokoro-82M-bf16"))
    }

    private let sentence = "Morgen gaan we samen naar de markt toe. "
    /// Twenty different sentences of 38 characters: identical pieces would share one cached clip.
    private var longText: String { (1...20).map { String(format: "Morgen gaan we naar de markt, dag %02d. ", $0) }.joined() }

    func testLongTextIsCutAtSentencesIntoGrowingPieces() {
        let text = String(repeating: sentence, count: 20)
        let pieces = ChatResponseSpeech.chunks(of: text, language: "nl")
        XCTAssertEqual(pieces.map { $0.filter { $0 == "." }.count }, [2, 4, 7, 7])
        XCTAssertEqual(pieces.joined(separator: " "), text.trimmingCharacters(in: .whitespaces))
        let japanese = ChatResponseSpeech.chunks(of: String(repeating: "今日は晴れです。", count: 30), language: "ja")
        XCTAssertEqual(japanese.map { $0.filter { $0 == "。" }.count }, [3, 6, 12, 9])
        XCTAssertEqual(ChatResponseSpeech.chunks(of: "* * *", language: "en"), [])
        XCTAssertEqual(ChatResponseSpeech.chunks(of: "2026.", language: "nl"), ["2026."])
    }

    func testLongResponsePlaysPiecesInOrderWhileTheNextIsSynthesized() async {
        var synthesized: [String] = []
        var played: [Data] = []
        var waiting: CheckedContinuation<Void, Never>?
        let secondStarted = expectation(description: "Second piece requested while the first plays")
        let playback = TestSpeechPlayback()
        let speech = ChatResponseSpeech(synthesize: { text, language, _ in
            XCTAssertEqual(language, "nl")
            synthesized.append(text)
            if synthesized.count == 2 {
                secondStarted.fulfill()
                await withCheckedContinuation { waiting = $0 }
            }
            return Data(text.utf8)
        }, makePlayback: { data in played.append(data); return playback })
        var chatterbox = settings
        chatterbox.textToSpeechModelID = "mlx-community/chatterbox-fp16"
        speech.toggle(messageID: UUID(), text: longText, settings: chatterbox)
        await fulfillment(of: [secondStarted], timeout: 2)
        XCTAssertEqual(played.count, 1)
        XCTAssertEqual(speech.phase, .playing)
        playback.onFinish?(nil)
        XCTAssertEqual(speech.phase, .generating, "The first piece ended before the second was ready")
        XCTAssertNotNil(speech.messageID)
        for piece in 2...4 {
            let started = expectation(description: "Piece \(piece) played")
            playback.onPlay = { started.fulfill() }
            if piece == 2 { waiting?.resume() } else { playback.onFinish?(nil) }
            await fulfillment(of: [started], timeout: 2)
        }
        playback.onFinish?(nil)
        XCTAssertEqual(synthesized.count, 4)
        XCTAssertEqual(played.map { String(decoding: $0, as: UTF8.self) }, synthesized)
        XCTAssertNil(speech.messageID)
        XCTAssertEqual(speech.phase, .idle)
    }

    func testStoppingMidwayPlaysNoFurtherPiecesAndReplayUsesTheCache() async {
        let allSynthesized = expectation(description: "All pieces synthesized")
        var synthesized = 0
        var plays = 0
        let playback = TestSpeechPlayback()
        let speech = ChatResponseSpeech(synthesize: { text, _, _ in
            synthesized += 1
            if synthesized == 4 { allSynthesized.fulfill() }
            return Data(text.utf8)
        }, makePlayback: { _ in plays += 1; return playback })
        let id = UUID()
        let text = longText
        speech.toggle(messageID: id, text: text, settings: settings)
        await fulfillment(of: [allSynthesized], timeout: 2)
        let finishFirst = playback.onFinish
        speech.toggle(messageID: id, text: text, settings: settings)
        finishFirst?(nil)
        XCTAssertEqual(plays, 1)
        XCTAssertEqual(playback.stopCount, 1)
        XCTAssertEqual(speech.phase, .idle)
        XCTAssertNil(speech.messageID)
        await playResponse(speech, playback: playback, id: id, text: text)
        XCTAssertEqual(synthesized, 4)
        speech.stop()
    }

    func testStreamingSpeechWaitsAcrossSentenceGapsAndStopsAtTheEnd() async {
        let stream = AsyncStream<String>.makeStream()
        var chunks = [String]()
        let playback = TestSpeechPlayback()
        let first = expectation(description: "First sentence audible before end")
        let second = expectation(description: "Next sentence audible")
        let speech = ChatResponseSpeech(synthesize: { text, _, _ in
            chunks.append(text)
            return Data([1])
        }, makePlayback: { _ in playback })
        let id = UUID()
        playback.onPlay = { first.fulfill() }
        speech.toggle(messageID: id, text: "Ik luister.", settings: settings, remainingSentences: stream.stream)
        await fulfillment(of: [first], timeout: 2)
        playback.onFinish?(nil)
        XCTAssertEqual(speech.messageID, id)
        playback.onPlay = { second.fulfill() }
        stream.continuation.yield("Ga verder.")
        stream.continuation.finish()
        await fulfillment(of: [second], timeout: 2)
        playback.onFinish?(nil)
        XCTAssertEqual(speech.phase, .idle)
        XCTAssertEqual(chunks, ["Ik luister.", "Ga verder."])
    }

    func testInterruptionDiscardsBufferedAndFutureSentences() async {
        let stream = AsyncStream<String>.makeStream()
        let playing = expectation(description: "First sentence")
        let playback = TestSpeechPlayback { playing.fulfill() }
        let speech = ChatResponseSpeech(synthesize: { text, _, _ in
            XCTAssertEqual(text, "Begin.")
            return Data([1])
        }, makePlayback: { _ in playback })
        speech.toggle(messageID: UUID(), text: "Begin.", settings: settings, remainingSentences: stream.stream)
        await fulfillment(of: [playing], timeout: 2)
        stream.continuation.yield("Tweede zin.")
        speech.stop()
        stream.continuation.yield("Derde zin.")
        stream.continuation.finish()
        await Task.yield()
        XCTAssertEqual(playback.stopCount, 1)
        XCTAssertNil(speech.messageID)
    }

    func testMarkdownIsReadAsProseWithoutCode() async {
        var received: [String] = []
        let playback = TestSpeechPlayback()
        let speech = ChatResponseSpeech(synthesize: { text, _, _ in
            received.append(text)
            return Data([1])
        }, makePlayback: { _ in playback })
        let markdown = "## Boodschappen\n\n- **Brood** en `melk`\n\n```swift\nlet x = 1\n```\n\nZie [de lijst](https://example.com)."
        await playResponse(speech, playback: playback, id: UUID(), text: markdown)
        XCTAssertEqual(received.count, 1)
        XCTAssertTrue(received[0].contains("Brood en melk"), received[0])
        XCTAssertFalse(received[0].contains { "#*`[]()".contains($0) }, received[0])
        XCTAssertFalse(received[0].contains("let x") || received[0].contains("example.com"), received[0])
        speech.stop()
    }
}

@MainActor
private final class TestSpeechPlayback: ChatSpeechPlayback {
    var onFinish: ((String?) -> Void)?
    var onPlay: () -> Void
    private let canPlay: Bool
    private(set) var stopCount = 0

    init(onPlay: @escaping () -> Void = {}, canPlay: Bool = true) {
        self.onPlay = onPlay
        self.canPlay = canPlay
    }

    func play() -> Bool { onPlay(); return canPlay }
    func stop() { stopCount += 1 }
}
