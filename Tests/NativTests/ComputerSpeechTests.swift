import AVFoundation
import NativTranslationKit
import XCTest
#if canImport(NativAudioHarness)
@testable import NativAudioHarness
#endif

@MainActor
final class ComputerSpeechTests: XCTestCase {
    private let endpoint = URL(string: "http://127.0.0.1:8181")!

    func testControlAndBearerStayOnLoopbackAndModelIsOneEncodedQueryValue() throws {
        let request = try ComputerSpeech.request(endpoint: endpoint, apiKey: "test-key", control: "local", model: "owner/name&extra=1")
        XCTAssertEqual(request.url?.absoluteString, "ws://127.0.0.1:8181/v1/amsi/computer/speech?model=owner%2Fname%26extra%3D1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Amsi-Control"), "local")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
        XCTAssertGreaterThanOrEqual(request.timeoutInterval, 1200)
        for address in ["https://example.com", "http://localhost.example.com", "http://user@127.0.0.1", "http://0.0.0.0", "file:///tmp"] {
            XCTAssertThrowsError(try ComputerSpeech.request(endpoint: URL(string: address)!, apiKey: nil, control: "local", model: "a/b"))
        }
    }

    func testRemoteSpeechStillConnectsOnlyToLocalGateway() throws {
        let local = try ComputerSpeech.request(endpoint: endpoint, apiKey: nil, control: "session", model: "owner/name")
        let peer = try ComputerSpeech.request(endpoint: endpoint, apiKey: nil, control: "session", model: "owner/name", peer: "pro-1")
        XCTAssertEqual(local.url, peer.url)
        XCTAssertNil(local.value(forHTTPHeaderField: "X-Amsi-Computer-Peer"))
        XCTAssertEqual(peer.value(forHTTPHeaderField: "X-Amsi-Computer-Peer"), "pro-1")
        for value in ["", "http://example.org", "peer\n", "a\rInjected: x"] {
            XCTAssertThrowsError(try ComputerSpeech.request(endpoint: endpoint, apiKey: nil, control: "session", model: "x", peer: value))
        }
    }

    func testMemoryRefusalNeverOpensMicrophoneOrDisplaysPeerDetails() async throws {
        let socket = SpeechTestSocket()
        socket.emit(#"{"type":"error","code":"memory","message":"private details"}"#)
        let speech = ComputerSpeech(control: "test", microphone: {
            XCTFail("No microphone access before memory admission")
            return nil
        }, connect: { _ in socket })
        do {
            try await speech.start(endpoint: endpoint, apiKey: nil, model: "test", handsFree: false) { _ in XCTFail() }
            XCTFail("Expected model rejection")
        } catch {
            XCTAssertEqual(error.localizedDescription, String(localized: "Not enough memory on the selected Mac. Choose another Mac, a smaller speech model or free memory."))
        }
        XCTAssertEqual(socket.cancelled, true)
    }

    func testReleaseBeforeReadyNeverRequestsMicrophoneOrAcquiresLease() async throws {
        let socket = SpeechTestSocket()
        let leases = AudioSessionCoordinator()
        var prompted = false
        let speech = ComputerSpeech(control: "test", input: .init(audioSessions: leases), microphone: {
            prompted = true
            return nil
        }, connect: { _ in socket })
        let start = Task {
            try await speech.start(endpoint: endpoint, apiKey: nil, model: "test", handsFree: false) { _ in XCTFail() }
        }
        try await waitUntil { socket.waiting }
        speech.finish()
        socket.emit(#"{"type":"ready"}"#)
        do { try await start.value; XCTFail("Cancelled preparation resumed") } catch is CancellationError {}
        XCTAssertFalse(prompted)
        XCTAssertFalse(leases.hasForegroundActivity)
        XCTAssertEqual(socket.cancelled, true)
        XCTAssertTrue(socket.audio.isEmpty)
    }

    func testReleaseDuringMicrophonePermissionCannotStartRecordingAfterGrant() async throws {
        let socket = SpeechTestSocket()
        let mic = SpeechTestMic()
        let leases = AudioSessionCoordinator()
        let input = AudioInputCaptureSession(audioSessions: leases, makeCapture: { mic })
        var permission: CheckedContinuation<String?, Never>?
        let speech = ComputerSpeech(control: "test", input: input, microphone: {
            await withCheckedContinuation { permission = $0 }
        }, connect: { _ in socket })
        socket.emit(#"{"type":"ready"}"#)
        let start = Task {
            try await speech.start(endpoint: endpoint, apiKey: nil, model: "test", handsFree: false) { _ in XCTFail() }
        }
        try await waitUntil { permission != nil }
        speech.finish()
        permission?.resume(returning: "granted")
        do { try await start.value; XCTFail("Recording started after release") } catch is CancellationError {}
        let starts = await mic.starts
        XCTAssertEqual(starts, 0)
        XCTAssertFalse(leases.hasForegroundActivity)
        XCTAssertEqual(socket.cancelled, true)
    }

    func testMicrophoneConflictKeepsExistingLeaseAndClosesSpeechSocket() async throws {
        let socket = SpeechTestSocket()
        let leases = AudioSessionCoordinator()
        let other = try await leases.acquire(owner: .init(name: "Dictation"), resources: [.microphone])
        defer { leases.release(other) }
        let input = AudioInputCaptureSession(audioSessions: leases, makeCapture: { SpeechTestMic() })
        let speech = ComputerSpeech(control: "test", input: input, microphone: { nil }, connect: { _ in socket })
        socket.emit(#"{"type":"ready"}"#)
        do {
            try await speech.start(endpoint: endpoint, apiKey: nil, model: "test", handsFree: true) { _ in XCTFail() }
            XCTFail("Started over a foreground recording")
        } catch let error as AudioSessionConflict {
            XCTAssertEqual(error.ownerName, "Dictation")
        }
        XCTAssertTrue(leases.isActive(other))
        XCTAssertEqual(socket.cancelled, true)
    }

    func testHoldFlushesResamplerAndQueuedAudioBeforeFinishAndOnlyAcceptsFinalOnce() async throws {
        let socket = SpeechTestSocket()
        let mic = SpeechTestMic()
        let leases = AudioSessionCoordinator()
        let input = AudioInputCaptureSession(audioSessions: leases, makeCapture: { mic })
        let speech = ComputerSpeech(control: "test", input: input, microphone: { nil }, connect: { _ in socket })
        var events: [ComputerSpeech.Event] = []
        socket.emit(#"{"type":"ready"}"#)
        try await speech.start(endpoint: endpoint, apiKey: nil, model: "test", handsFree: false) { events.append($0) }
        XCTAssertTrue(leases.hasForegroundActivity)
        XCTAssertEqual(events, [.ready])
        socket.emit(#"{"type":"partial","text":"open","stable":""}"#)
        socket.emit(#"{"type":"partial","text":"open maps","stable":"open"}"#)
        try await mic.submit(frames: 24_000, rate: 48_000)
        speech.finish()
        speech.finish()
        try await waitUntil { socket.finishCount == 1 && events.count >= 3 }
        XCTAssertEqual(socket.audio.count, 16_000, accuracy: 2)
        XCTAssertEqual(socket.audio[8000..<8004], Data([0, 32, 0, 32]))
        XCTAssertEqual(events, [.ready, .partial("open", ""), .partial("open maps", "open")])
        socket.emit(#"{"type":"final","text":"open maps"}"#)
        try await waitUntil { socket.cancelled == false && !leases.hasForegroundActivity }
        XCTAssertEqual(events.last, .final("open maps"))
        XCTAssertEqual(events.count, 4)
        XCTAssertEqual(socket.finishCount, 1)
    }

    func testCancellationDiscardsQueuedSpeechAndSuppressesLateFinal() async throws {
        let socket = SpeechTestSocket()
        let mic = SpeechTestMic()
        let leases = AudioSessionCoordinator()
        let input = AudioInputCaptureSession(audioSessions: leases, makeCapture: { mic })
        let speech = ComputerSpeech(control: "test", input: input, microphone: { nil }, connect: { _ in socket })
        var events: [ComputerSpeech.Event] = []
        socket.emit(#"{"type":"ready"}"#)
        try await speech.start(endpoint: endpoint, apiKey: nil, model: "test", handsFree: false) { events.append($0) }
        try await mic.submit(frames: 16_000)
        socket.emit(#"{"type":"final","text":"old command"}"#)
        speech.cancel()
        try await waitUntil { !leases.hasForegroundActivity }
        XCTAssertEqual(socket.cancelled, true)
        XCTAssertEqual(socket.finishCount, 0)
        XCTAssertEqual(events, [.ready])
    }

    func testOverflowCancelsInsteadOfCommittingAnIncompleteCommand() async throws {
        let socket = SpeechTestSocket()
        let mic = SpeechTestMic()
        let leases = AudioSessionCoordinator()
        let input = AudioInputCaptureSession(audioSessions: leases, makeCapture: { mic })
        let speech = ComputerSpeech(control: "test", input: input, microphone: { nil }, connect: { _ in socket })
        var events: [ComputerSpeech.Event] = []
        socket.emit(#"{"type":"ready"}"#)
        try await speech.start(endpoint: endpoint, apiKey: nil, model: "test", handsFree: false) { events.append($0) }
        try await mic.submit(frames: 32_001)
        speech.finish()
        try await waitUntil { socket.cancelled == true && !leases.hasForegroundActivity }
        guard case .error = events.last else { return XCTFail("Expected a visible overflow failure") }
        XCTAssertEqual(socket.finishCount, 0)
    }

    func testHandsFreeWaitsForSpeechIgnoresStartupNoiseAndStopsAtFirstPauseAcrossChunks() throws {
        var audio = ComputerSpeechAudio(detector: SpeechTestDetector())
        let quiet = Data(count: 640)
        let speech = Data(repeating: 1, count: 640)
        for _ in 0..<5 { XCTAssertTrue(try audio.append(speech).isEmpty) }
        for _ in 0..<50 { XCTAssertTrue(try audio.append(quiet).isEmpty) }
        XCTAssertThrowsError(try audio.tail())
        var sent = Data()
        for _ in 0..<12 {
            sent.append(try audio.append(speech.prefix(100)))
            sent.append(try audio.append(speech.suffix(540)))
        }
        for _ in 0..<34 { sent.append(try audio.append(quiet)) }
        XCTAssertFalse(audio.ended)
        sent.append(try audio.append(quiet + speech))
        XCTAssertTrue(audio.ended)
        XCTAssertEqual(sent.count, (20 + 12 + 35) * 640)
        XCTAssertEqual(sent.suffix(640), quiet)
        XCTAssertTrue(try audio.append(speech).isEmpty)
        XCTAssertTrue(try audio.tail().isEmpty)
    }

    func testCommandsOverThirtySecondsAreRejectedEvenWithSlowCaptureAndNoSpeech() throws {
        for detector in [nil, SpeechTestDetector()] {
            var audio = ComputerSpeechAudio(detector: detector)
            for _ in 0..<30 { _ = try audio.append(Data(count: 32_000)) }
            XCTAssertThrowsError(try audio.append(Data(count: 2)))
        }
    }

    func testConversationSilenceDoesNotUseTheUtteranceBudget() throws {
        var audio = ComputerSpeechAudio(detector: SpeechTestDetector(), live: true)
        let silence = Data(count: 640)
        let speech = Data(repeating: 1, count: 640)
        for _ in 0..<32 { XCTAssertTrue(try audio.append(Data(count: 32_000)).isEmpty) }
        var utterance = Data()
        for _ in 0..<20 { utterance.append(try audio.append(speech)) }
        for _ in 0..<23 { utterance.append(try audio.append(silence)) }
        XCTAssertFalse(audio.ended)
        utterance.append(try audio.append(silence))
        XCTAssertTrue(audio.ended)
        XCTAssertEqual(utterance.count, (20 + 20 + 24) * 640)
        XCTAssertEqual(utterance.dropFirst(20 * 640).prefix(640), speech)
    }

    func testCapturedSpeechUsesTheSelectedMacAndReturnsOnlyAFinalTranscript() async throws {
        let socket = SpeechTestSocket()
        let speech = ComputerSpeech(control: "test", microphone: { XCTFail("Already captured"); return nil }, connect: {
            XCTAssertEqual($0.value(forHTTPHeaderField: "X-Amsi-Computer-Peer"), "pro")
            return socket
        })
        let pcm = Data(repeating: 5, count: 96_020)
        socket.emit(#"{"type":"ready"}"#)
        socket.emit(#"{"type":"partial","text":"Hoe"}"#)
        socket.emit(#"{"type":"final","text":"Hoe laat is het?"}"#)
        var partials = [String]()
        let result = try await speech.transcribe(pcm, endpoint: endpoint, apiKey: nil, model: "test", peer: "pro") { partials.append($0) }
        XCTAssertEqual(result, "Hoe laat is het?")
        XCTAssertEqual(partials, ["Hoe"])
        XCTAssertEqual(socket.audio, pcm)
        XCTAssertEqual(socket.finishCount, 1)
        XCTAssertEqual(socket.cancelled, false)
    }

    func testLeavingConversationCancelsOutstandingRecognition() async throws {
        let socket = SpeechTestSocket()
        let speech = ComputerSpeech(control: "test", connect: { _ in socket })
        let task = Task { try await speech.transcribe(Data(count: 16_000), endpoint: endpoint, apiKey: nil, model: "test", peer: nil) { _ in XCTFail() } }
        try await waitUntil { socket.waiting }
        task.cancel()
        do { _ = try await task.value; XCTFail() } catch is CancellationError {}
        XCTAssertTrue(socket.audio.isEmpty)
        XCTAssertEqual(socket.cancelled, true)
    }

    func testDuplexPCMPlaybackRejectsTruncation() throws {
        let wav = VoiceWakeWordAudio(samples: [-1, 0, 0.5]).wavData
        let buffer = try LiveConversationAudio.decode(wav)
        XCTAssertEqual(buffer.frameLength, 3)
        XCTAssertEqual(buffer.format.sampleRate, 16_000)
        XCTAssertEqual(buffer.floatChannelData![0][2], 0.5, accuracy: 0.001)
        XCTAssertThrowsError(try LiveConversationAudio.decode(Data(wav.dropLast())))
        XCTAssertThrowsError(try LiveConversationAudio.decode(Data()))
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            if ContinuousClock.now > deadline { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

private final class SpeechTestDetector: TranslationVoiceActivityDetecting {
    func isSpeech(_ samples: [Int16]) throws -> Bool { samples[0] != 0 }
    func reset() {}
}

private actor SpeechTestMic: AudioInputCaptureDriving {
    private var delivery: AudioInputCaptureDelivery?
    private(set) var starts = 0
    func start(deviceUniqueID: String?, delivery: AudioInputCaptureDelivery, onFailure: @escaping @Sendable (Error) -> Void) {
        starts += 1
        self.delivery = delivery
    }
    func select(deviceUniqueID: String?) {}
    func stop() { delivery = nil }
    func submit(frames: AVAudioFrameCount, rate: Double = 16_000) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        buffer.floatChannelData![0].update(repeating: 0.25, count: Int(frames))
        try XCTUnwrap(delivery).submit(buffer, at: AVAudioTime(hostTime: 0))
    }
}

@MainActor
private final class SpeechTestSocket: ComputerSpeechTransport {
    typealias Message = URLSessionWebSocketTask.Message
    var audio = Data()
    var finishCount = 0
    var cancelled: Bool?
    var waiting: Bool { reader != nil }
    private var messages: [Message] = []
    private var reader: CheckedContinuation<Message, Error>?

    func receive() async throws -> Message {
        if !messages.isEmpty { return messages.removeFirst() }
        return try await withCheckedThrowingContinuation { reader = $0 }
    }

    func emit(_ json: String) {
        if let reader {
            self.reader = nil
            reader.resume(returning: .string(json))
        } else {
            messages.append(.string(json))
        }
    }

    func send(_ message: Message) async throws {
        switch message {
        case .data(let data):
            XCTAssertEqual(finishCount, 0)
            audio.append(data)
        case .string("finish"): finishCount += 1
        default: XCTFail("Unexpected frame")
        }
    }

    func close(cancelled: Bool) {
        self.cancelled = cancelled
        reader?.resume(throwing: CancellationError())
        reader = nil
    }
}
