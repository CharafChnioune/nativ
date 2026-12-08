import AVFoundation
import Foundation
import NativTranslationKit
import XCTest

@MainActor
final class LiveTranslationIntegrationTests: XCTestCase {
    func testNativeOwnedCaptureAndEndpointingProduceACompletedCoreTurn() async throws {
        let format = TranslationPCMFormat(sampleRate: 16000, channels: 1, encoding: .signedInt16LittleEndian)
        let backend = IntegrationTranslationBackend()
        let session = TranslationSession(backend: backend)
        _ = try await session.prepare(configuration: .init(languagePair: .init(source: "nl", target: "en"), provider: .lfm3OmniDirect))
        let stream = try await session.start()
        let consumer = Task { for try await _ in stream { } }
        let snapshot = await session.snapshot()
        let bridge = try TranslationPCMBridge(format: format, context: .init(sessionID: snapshot.sessionID, generation: snapshot.generation))
        let segmenter = TranslationSpeechSegmenter(detector: IntegrationVoiceDetector())
        let audioFormat = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
        let borrowed = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: audioFormat, frameCapacity: 320))
        borrowed.frameLength = 320
        for _ in 0..<21 {
            borrowed.floatChannelData![0].update(repeating: 0.25, count: 320)
            bridge.submit(borrowed)
            borrowed.floatChannelData![0].update(repeating: -0.5, count: 320)
            let owned = try XCTUnwrap(bridge.take())
            XCTAssertEqual(owned.bytes.prefix(2), Data([0, 32]))
            for event in try await segmenter.consume(owned) {
                switch event {
                case .audio(let frame): try await session.accept(frame: frame)
                case .commit(let turnID, _): try await session.commit(turnID: turnID)
                }
            }
            bridge.didConsume(owned)
        }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        while await session.snapshot().transcript.turns.isEmpty, clock.now < deadline { await Task.yield() }
        let completed = await session.snapshot()
        XCTAssertEqual(completed.transcript.turns.count, 1)
        XCTAssertEqual(completed.transcript.turns.first?.translatedText, "The appointment is at half past three.")
        XCTAssertNil(completed.transcript.turns.first?.sourceText, "A provider without source transcription must not manufacture it")
        let frameCount = await backend.receivedFrames
        XCTAssertEqual(frameCount, 21)
        await session.stop()
        _ = try await consumer.value
    }

    func testDefaultsAreTheFixedVoiceRouteWithAVoicePerSpeaker() throws {
        let suite = "nativ.translation.integration." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = LiveTranslationSettings(defaults: defaults)
        XCTAssertEqual(settings.value.provider, .lfm3OmniTwoPass, "on MLX the fast route does not hold a man's voice in English")
        XCTAssertEqual(settings.value.source, .microphone)
        XCTAssertEqual(settings.value.output, .speechAndCaptions)
        XCTAssertNil(settings.value.model, "The bundled model is used until another one is chosen")
        settings.value.sourceVoice = .male
        let chosen = TranslationModelManifest.Model(repository: "someone/LFM3-Omni-2B-abliterated-MLX", revision: String(repeating: "a", count: 40),
            artifacts: ["8bit": [.init(filename: "8bit/config.json", size: 1, digest: String(repeating: "b", count: 40)),
                                 .init(filename: "8bit/model.safetensors", size: 1, digest: String(repeating: "c", count: 64))]])
        settings.value.model = chosen
        let reloaded = LiveTranslationSettings(defaults: defaults)
        XCTAssertEqual(reloaded.value.sourceVoice, .male)
        XCTAssertEqual(reloaded.value.targetVoice, .female)
        XCTAssertEqual(reloaded.value.model, chosen)
        XCTAssertEqual(reloaded.configuration.speakingVoice, .male)
        XCTAssertEqual(defaults.persistentDomain(forName: suite)?.count, 1, "Only explicit preferences should persist")
    }

    func testOlderCascadePreferencesBecomeOmniAndKeepTheRest() throws {
        let data = Data(#"{"sourceLanguage":"fr","targetLanguage":"de","provider":"localCascade","speechProvider":"apple","appleVoiceID":"chosen","cascadeMemoryStrategy":"resident","directionMode":"automatic","headphones":true,"experimentalAccepted":true,"inputDeviceID":"usb-mic"}"#.utf8)
        let value = try JSONDecoder().decode(LiveTranslationSettings.Value.self, from: data)
        XCTAssertEqual(value.provider, .lfm3OmniTwoPass)
        XCTAssertEqual(value.sourceLanguage, "fr")
        XCTAssertEqual(value.targetLanguage, "de")
        XCTAssertTrue(value.headphones)
        XCTAssertEqual(value.inputDeviceID, "usb-mic")
        XCTAssertEqual(value.sourceVoice, .female)
        XCTAssertNil(value.model)
        XCTAssertEqual(try JSONDecoder().decode(LiveTranslationSettings.Value.self, from: JSONEncoder().encode(value)), value)
        let fast = try JSONDecoder().decode(LiveTranslationSettings.Value.self, from: Data(#"{"provider":"lfm3OmniDirect"}"#.utf8))
        XCTAssertEqual(fast.provider, .lfm3OmniDirect, "a chosen route is kept")
    }

    /// The app ran GGUF builds before it ran MLX ones: such a choice becomes the bundled MLX model, and the
    /// route saved with it becomes the one measured best on MLX.
    func testASavedGGUFModelAndPrecisionBecomeTheBundledMLXModel() throws {
        let hash = String(repeating: "b", count: 64)
        let saved = #"{"targetLanguage":"es","sourceVoice":"male","provider":"lfm3OmniDirect","quantization":"Q8_0","model":{"repository":"someone/LFM3-Omni-2B-abliterated-GGUF","revision":"\#(String(repeating: "a", count: 40))","artifacts":{"Q8_0":{"filename":"m.gguf","size":1,"sha256":"\#(hash)"},"projector":{"filename":"p.gguf","size":1,"sha256":"\#(hash)"}}}}"#
        let value = try JSONDecoder().decode(LiveTranslationSettings.Value.self, from: Data(saved.utf8))
        XCTAssertNil(value.model)
        XCTAssertEqual(value.quantization, "8bit")
        XCTAssertEqual(value.provider, .lfm3OmniTwoPass)
        XCTAssertEqual(value.targetLanguage, "es")
        XCTAssertEqual(value.sourceVoice, .male, "the other choices are kept")
        let kept = try JSONDecoder().decode(LiveTranslationSettings.Value.self, from: Data(#"{"quantization":"4bit","provider":"lfm3OmniDirect"}"#.utf8))
        XCTAssertEqual(kept.quantization, "4bit")
        XCTAssertEqual(kept.provider, .lfm3OmniDirect, "a route chosen on MLX is kept")
    }

    func testSwappingSpeakersSwapsLanguagesAndVoicesTogether() {
        var value = LiveTranslationSettings.Value()
        value.sourceVoice = .male
        value.swapSpeakers()
        XCTAssertEqual([value.sourceLanguage, value.targetLanguage], ["en", "nl"])
        XCTAssertEqual([value.sourceVoice, value.targetVoice], [.female, .male])
    }

    func testDirectionAndVoiceChangesInvalidateRetainedTurnButPresentationDoesNot() {
        let initial = LiveTranslationSettings.Value()
        var changed = initial
        changed.overlay.toggle()
        XCTAssertFalse(changed.requiresFreshSession(comparedTo: initial))
        changed.sourceLanguage = "de"
        XCTAssertTrue(changed.requiresFreshSession(comparedTo: initial))
        changed = initial
        changed.sourceVoice = .male
        XCTAssertTrue(changed.requiresFreshSession(comparedTo: initial))
        changed = initial
        changed.outputDeviceID = 123
        XCTAssertTrue(changed.requiresFreshSession(comparedTo: initial))
    }

    func testOnlyASpeakerChangeContinuesAndOnlyAFileChangeStopsADownload() {
        let initial = LiveTranslationSettings.Value()
        var changed = initial
        XCTAssertFalse(changed.changesOnlySpeakers(comparedTo: initial), "Nothing changed")
        changed.swapSpeakers()
        XCTAssertTrue(changed.changesOnlySpeakers(comparedTo: initial))
        XCTAssertFalse(changed.changesDownload(comparedTo: initial))
        changed.headphones.toggle()
        XCTAssertFalse(changed.changesOnlySpeakers(comparedTo: initial), "A changed audio route still pauses")
        changed = initial
        changed.quantization = "4bit"
        XCTAssertTrue(changed.changesDownload(comparedTo: initial))
        XCTAssertFalse(changed.changesOnlySpeakers(comparedTo: initial))
    }
}

private final class IntegrationVoiceDetector: TranslationVoiceActivityDetecting, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    func isSpeech(_ samples: [Int16]) throws -> Bool { lock.withLock { calls += 1; return calls == 1 } }
    func reset() { lock.withLock { calls = 0 } }
}
private actor IntegrationTranslationBackend: TranslationBackend {
    private var continuation: AsyncThrowingStream<TranslationEvent, Error>.Continuation?
    private var sessionID = TranslationSessionID()
    private var generation = TranslationGeneration()
    private(set) var receivedFrames = 0
    func prepare(configuration: TranslationConfiguration) async throws -> TranslationCapabilities {
        .init(inputLanguages: ["nl"], outputLanguages: ["en"], supportsAudioOutput: true,
              inputFormat: .init(sampleRate: 16000, channels: 1, encoding: .signedInt16LittleEndian))
    }
    func start(sessionID: TranslationSessionID, generation: TranslationGeneration) async throws -> AsyncThrowingStream<TranslationEvent, Error> {
        self.sessionID = sessionID; self.generation = generation
        let pair = AsyncThrowingStream<TranslationEvent, Error>.makeStream(bufferingPolicy: .bufferingOldest(8))
        continuation = pair.continuation
        return pair.stream
    }
    func send(frame: OwnedPCMFrame) async throws { receivedFrames += 1 }
    func commit(turnID: TranslationTurnID) async throws {
        continuation?.yield(.init(sessionID: sessionID, turnID: turnID, generation: generation,
                                  payload: .translationText(.init(text: "The appointment is at half past three.", stability: .final))))
        continuation?.yield(.init(sessionID: sessionID, turnID: turnID, generation: generation, payload: .turnCompleted))
    }
    func cancel(turnID: TranslationTurnID) async { }
    func stop() async { continuation?.finish(); continuation = nil }
}
