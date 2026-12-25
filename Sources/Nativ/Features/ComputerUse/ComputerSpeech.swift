import Foundation
import NativTranslationKit

/// One explicit microphone command. The socket identifies the turn across every suspension point.
@MainActor
final class ComputerSpeech {
    enum Event: Equatable {
        case ready, partial(String, String), finishing, final(String), error(String)
    }

    private enum Phase { case loading, recording, draining, awaitingFinal }
    private var phase = Phase.loading
    private let control: String
    private let input: AudioInputCaptureSession
    private let microphone: @MainActor () async throws -> String?
    private let connect: @MainActor (URLRequest) -> any ComputerSpeechTransport
    private var socket: (any ComputerSpeechTransport)?
    private var bridge: TranslationPCMBridge?
    private var callback: (@MainActor (Event) -> Void)?
    private var sender: Task<Void, Never>?
    private var receiver: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?

    init(control: String,
         input: AudioInputCaptureSession = .init(owner: .init(name: String(localized: "Voice chat"))),
         microphone: @escaping @MainActor () async throws -> String? = {
             guard await NativSystemPermissionController.requestMicrophone() else {
                 throw ComputerSpeechFailure(String(localized: "Allow microphone access in System Settings."))
             }
             return AudioInputDevicePreferences.shared.selectedDeviceID
         },
         connect: @escaping @MainActor (URLRequest) -> any ComputerSpeechTransport = { ComputerSpeechSocket($0) }) {
        self.control = control
        self.input = input
        self.microphone = microphone
        self.connect = connect
    }

    isolated deinit { cancel() }

    /// Returns when recording has started. Setup failures throw, later failures arrive as events.
    func start(endpoint: URL, apiKey: String?, model: String, handsFree: Bool, peer: String? = nil,
               onEvent: @escaping @MainActor (Event) -> Void) async throws {
        try Task.checkCancellation()
        cancel()
        let channel = connect(try Self.request(endpoint: endpoint, apiKey: apiKey, control: control, model: model, peer: peer))
        socket = channel
        phase = .loading
        callback = onEvent
        do {
            try await withTaskCancellationHandler {
                let hello = try await Self.next(channel)
                try checkActive(channel)
                if case .error(let message) = hello { throw ComputerSpeechFailure(message) }
                guard hello == .ready else { throw ComputerSpeechFailure.invalidResponse }

                let device = try await microphone()
                try checkActive(channel)
                let audio = try ComputerSpeechAudio(detector: handsFree ? WebRTCTranslationVoiceActivityDetector() : nil)
                let bridge = try TranslationPCMBridge(format: ComputerSpeechAudio.format, context: .init())
                self.bridge = bridge
                try await input.start(deviceUniqueID: device, tap: { buffer, _ in bridge.submit(buffer) }) { [weak self] error in
                    self?.fail(error, on: channel)
                }
                try checkActive(channel)
                phase = .recording
                timeout(after: 30, on: channel, failure: .tooLong)
                sendAudio(bridge, audio: audio, on: channel)
                receiveEvents(on: channel)
                onEvent(.ready)
            } onCancel: {
                Task { @MainActor [weak self] in
                    if self?.socket === channel { self?.cancel() }
                }
            }
        } catch {
            guard socket === channel else { throw CancellationError() }
            cancel()
            throw error
        }
    }

    /// A live call detects the end of the utterance on the Mac. Open the recognition
    /// channel only for that clip, leaving the server's audio queue free for Phonon.
    func transcribe(_ pcm: Data, endpoint: URL, apiKey: String?, model: String, peer: String?,
                    partial: @escaping @MainActor (String) -> Void) async throws -> String {
        guard !pcm.isEmpty, pcm.count <= 30 * 32_000, pcm.count.isMultiple(of: 2) else {
            throw ComputerSpeechFailure.invalidResponse
        }
        try Task.checkCancellation()
        cancel()
        let channel = connect(try Self.request(endpoint: endpoint, apiKey: apiKey, control: control, model: model, peer: peer))
        socket = channel
        var succeeded = false
        timeout(after: 90, on: channel, failure: .init(String(localized: "Speech recognition timed out.")))
        defer { if socket === channel { close(cancelled: !succeeded) } }
        return try await withTaskCancellationHandler {
            let ready = try await Self.next(channel)
            try checkActive(channel)
            if case .error(let message) = ready { throw ComputerSpeechFailure(message) }
            guard ready == .ready else { throw ComputerSpeechFailure.invalidResponse }
            for start in stride(from: 0, to: pcm.count, by: 32_000) {
                try checkActive(channel)
                try await channel.send(.data(pcm.subdata(in: start..<min(start + 32_000, pcm.count))))
            }
            try checkActive(channel)
            try await channel.send(.string("finish"))
            while true {
                let event = try await Self.next(channel)
                try checkActive(channel)
                switch event {
                case .partial(let text, _): partial(text)
                case .final(let text): succeeded = true; return text
                case .error(let message): throw ComputerSpeechFailure(message)
                default: throw ComputerSpeechFailure.invalidResponse
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                if self?.socket === channel { self?.cancel() }
            }
        }
    }

    private func checkActive(_ channel: any ComputerSpeechTransport) throws {
        try Task.checkCancellation()
        guard socket === channel else { throw CancellationError() }
    }

    func finish() {
        guard let socket else { return }
        if phase == .loading { cancel(); return }
        guard phase == .recording else { return }
        phase = .draining
        input.stop() // Stops delivery synchronously. The lease lasts through physical teardown.
        bridge?.endInput()
        timeout(after: 60, on: socket, failure: .init(String(localized: "Speech recognition timed out.")))
    }

    func cancel() { close(cancelled: true) }

    private func close(cancelled: Bool) {
        guard let socket else { return }
        self.socket = nil
        callback = nil
        input.stop()
        bridge?.finish()
        bridge = nil
        sender?.cancel()
        receiver?.cancel()
        watchdog?.cancel()
        sender = nil
        receiver = nil
        watchdog = nil
        socket.close(cancelled: cancelled)
    }

    private func fail(_ error: Error, on channel: any ComputerSpeechTransport) {
        guard socket === channel else { return }
        let callback = callback
        cancel()
        callback?(.error(error.localizedDescription))
    }

    private func timeout(after seconds: Int, on channel: any ComputerSpeechTransport, failure: ComputerSpeechFailure) {
        watchdog?.cancel()
        watchdog = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            self?.fail(failure, on: channel)
        }
    }

    private func sendAudio(_ bridge: TranslationPCMBridge, audio: ComputerSpeechAudio, on channel: any ComputerSpeechTransport) {
        sender = Task { [weak self] in
            var audio = audio
            do {
                for await _ in bridge.signals {
                    while let frame = try bridge.take() {
                        defer { bridge.didConsume(frame) }
                        try Task.checkCancellation()
                        let chunk = try audio.append(frame.bytes)
                        if audio.ended, self?.socket === channel, self?.phase == .recording {
                            self?.finish()
                            self?.callback?(.finishing)
                        }
                        if !chunk.isEmpty { try await channel.send(.data(chunk)) }
                    }
                }
                try Task.checkCancellation()
                let tail = try audio.tail()
                if !tail.isEmpty { try await channel.send(.data(tail)) }
                guard self?.socket === channel, self?.phase == .draining else { return }
                self?.phase = .awaitingFinal
                try await channel.send(.string("finish"))
            } catch {
                self?.fail(error, on: channel)
            }
        }
    }

    private func receiveEvents(on channel: any ComputerSpeechTransport) {
        receiver = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    let event = try await Self.next(channel)
                    guard let self, self.socket === channel else { return }
                    switch event {
                    case .partial:
                        self.callback?(event)
                    case .final where self.phase == .awaitingFinal:
                        let callback = self.callback
                        self.close(cancelled: false)
                        callback?(event)
                        return
                    case .error(let message):
                        throw ComputerSpeechFailure(message)
                    default:
                        throw ComputerSpeechFailure.invalidResponse
                    }
                }
            } catch {
                self?.fail(error, on: channel)
            }
        }
    }

    private static func next(_ channel: any ComputerSpeechTransport) async throws -> Event {
        struct Message: Decodable { let type: String; let text, stable, message, code: String? }
        guard case .string(let json) = try await channel.receive(),
              let event = try? JSONDecoder().decode(Message.self, from: Data(json.utf8)) else {
            throw ComputerSpeechFailure.invalidResponse
        }
        switch event.type {
        case "ready": return .ready
        case "partial": if let text = event.text { return .partial(text, event.stable ?? "") }
        case "final": if let text = event.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .final(text) }
        case "error":
            if event.code == "memory" {
                return .error(String(localized: "Not enough memory on the selected Mac. Choose another Mac, a smaller speech model or free memory."))
            }
            if let message = event.message { return .error(Bundle.main.localizedString(forKey: message, value: message, table: nil)) }
        default: break
        }
        throw ComputerSpeechFailure.invalidResponse
    }

    static func request(endpoint: URL, apiKey: String?, control: String, model: String, peer: String? = nil) throws -> URLRequest {
        guard var url = URLComponents(url: endpoint, resolvingAgainstBaseURL: false),
              ["http", "https"].contains(url.scheme), ["127.0.0.1", "localhost", "[::1]"].contains(url.host),
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              !control.isEmpty, !model.isEmpty,
              let encoded = model.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(.init(charactersIn: "-._"))) else {
            throw ComputerSpeechFailure(String(localized: "Computer Use requires the local Amsi Lab server."))
        }
        url.scheme = url.scheme == "https" ? "wss" : "ws"
        if url.host == "localhost" { url.host = "127.0.0.1" }
        url.path = "/v1/amsi/computer/speech"
        url.percentEncodedQuery = "model=" + encoded
        guard let address = url.url else { throw URLError(.badURL) }
        var request = URLRequest(url: address, timeoutInterval: 30 * 60)
        request.setValue(control, forHTTPHeaderField: "X-Amsi-Control")
        if let apiKey, !apiKey.isEmpty { request.setValue("Bearer " + apiKey, forHTTPHeaderField: "Authorization") }
        if let peer {
            guard peer.range(of: #"^[a-zA-Z0-9_-]{1,128}$"#, options: .regularExpression) != nil,
                  !peer.contains(where: { $0.isNewline }) else { throw URLError(.badURL) }
            request.setValue(peer, forHTTPHeaderField: "X-Amsi-Computer-Peer")
        }
        return request
    }
}

private struct ComputerSpeechFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
    static let tooLong = Self(String(localized: "The command exceeded 30 seconds. Repeat it as a shorter command."))
    static let invalidResponse = Self(String(localized: "The speech server returned an invalid response."))
}

/// In hands-free mode keep 200 ms of pre-roll plus a 400 ms speech onset window.
/// End at the first 700 ms pause, including when a buffer contains the start of a second command.
struct ComputerSpeechAudio {
    static let format = TranslationPCMFormat(sampleRate: 16_000, channels: 1, encoding: .signedInt16LittleEndian)
    let detector: (any TranslationVoiceActivityDetecting)?
    private var byteCount = 0
    private var pending = Data()
    private var preRoll = Data()
    private var onset: [Bool] = []
    private var speaking = false
    private var quiet = 0
    private(set) var ended = false

    private let live: Bool
    init(detector: (any TranslationVoiceActivityDetecting)?, live: Bool = false) {
        self.detector = detector
        self.live = live
    }

    mutating func append(_ bytes: Data) throws -> Data {
        guard !ended else { return Data() }
        guard bytes.count.isMultiple(of: 2) else { throw VoiceAudioRecorderError.couldNotConvert }
        if !live || speaking { byteCount += bytes.count }
        guard byteCount <= 30 * 16_000 * 2 else { throw ComputerSpeechFailure.tooLong }
        guard let detector else { return bytes }

        pending.append(bytes)
        var output = Data()
        let window = 320 * 2
        while pending.count >= window {
            let frame = pending.prefix(window)
            pending.removeFirst(window)
            let samples = frame.withUnsafeBytes { raw in
                stride(from: 0, to: window, by: 2).map { Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0, as: Int16.self)) }
            }
            let speech = try detector.isSpeech(samples)
            if !speaking {
                preRoll.append(frame)
                if preRoll.count > 30 * window { preRoll.removeFirst(window) }
                onset.append(speech)
                if onset.count > 20 { onset.removeFirst() }
                // A fresh libfvad can mark the first five windows of room noise as speech.
                guard onset.count(where: { $0 }) >= 10 else { continue }
                speaking = true
                if live { byteCount = preRoll.count + pending.count }
                output.append(preRoll)
                preRoll.removeAll()
            } else {
                output.append(frame)
                quiet = speech ? 0 : quiet + 1
                if quiet == (live ? 24 : 35) { ended = true; break }
            }
        }
        return output
    }

    func tail() throws -> Data {
        guard byteCount > 0, detector == nil || speaking else {
            throw ComputerSpeechFailure(String(localized: "No speech detected. Repeat the command."))
        }
        return ended ? Data() : pending
    }
}

@MainActor
protocol ComputerSpeechTransport: AnyObject, Sendable {
    func receive() async throws -> URLSessionWebSocketTask.Message
    func send(_ message: URLSessionWebSocketTask.Message) async throws
    func close(cancelled: Bool)
}

@MainActor
private final class ComputerSpeechSocket: ComputerSpeechTransport {
    private let session: URLSession
    private let task: URLSessionWebSocketTask

    init(_ request: URLRequest) {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = request.timeoutInterval
        config.timeoutIntervalForResource = request.timeoutInterval + 120
        session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        task = session.webSocketTask(with: request)
        task.maximumMessageSize = 64 * 1024
        task.resume()
    }

    func receive() async throws -> URLSessionWebSocketTask.Message { try await task.receive() }
    func send(_ message: URLSessionWebSocketTask.Message) async throws { try await task.send(message) }

    func close(cancelled: Bool) {
        if cancelled, task.response != nil {
            task.send(.string("cancel")) { [session] _ in session.invalidateAndCancel() }
            // Also stop a socket whose peer has stopped reading.
            Task { [session] in
                try? await Task.sleep(for: .seconds(1))
                session.invalidateAndCancel()
            }
        } else {
            task.cancel(with: cancelled ? .goingAway : .normalClosure, reason: nil)
            session.invalidateAndCancel()
        }
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }
}
