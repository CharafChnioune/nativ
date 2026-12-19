import Foundation
import Synchronization

enum StudioToolFailure: LocalizedError, Equatable {
    case unavailable, interrupted, expired, failed, disabled, changed, storage, invalid(String)

    var errorDescription: String? {
        switch self {
        case .unavailable: "De afgeschermde toolservice is niet beschikbaar. Controleer de installatie."
        case .interrupted: "De toolservice is gestopt. Controleer de tijd en het geheugengebruik."
        case .expired: "De tool gaf niet op tijd antwoord."
        case .failed: "De afgeschermde functie leverde geen geldig resultaat op."
        case .disabled: "Deze tool of een onderdeel ervan is geblokkeerd."
        case .changed: "De toolversie is gewijzigd of ontbreekt. Controleer de bibliotheek."
        case .storage: "De toolbibliotheek kon niet veilig worden opgeslagen."
        case let .invalid(reason): reason
        }
    }
}

/// XPC replies, interruption, cancellation and timeout may race. Resume once
/// and tear down the connection even when cancellation won before registration.
private final class StudioToolReply: Sendable {
    private struct State: Sendable {
        var continuation: CheckedContinuation<Data, Error>?
        var finished = false
    }

    private let state = Mutex(State())
    private let service: String

    init(service: String) {
        self.service = service
    }

    func finish(_ result: Result<Data, Error>) {
        let pending = state.withLock { state -> CheckedContinuation<Data, Error>? in
            guard !state.finished else { return nil }
            state.finished = true
            defer { state.continuation = nil }
            return state.continuation
        }
        pending?.resume(with: result)
    }

    func submit(_ data: Data) async throws -> Data {
        let connection = NSXPCConnection(serviceName: service)
        connection.remoteObjectInterface = NSXPCInterface(with: StudioToolProtocol.self)
        connection.interruptionHandler = { [weak self] in self?.finish(.failure(StudioToolFailure.interrupted)) }
        connection.invalidationHandler = { [weak self] in self?.finish(.failure(StudioToolFailure.unavailable)) }
        connection.resume()
        defer { connection.invalidate() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let registered = state.withLock { state in
                    guard !state.finished else { return false }
                    state.continuation = continuation
                    return true
                }
                guard registered else {
                    continuation.resume(throwing: Task.isCancelled ? CancellationError() : StudioToolFailure.unavailable)
                    return
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(4)) { [weak self] in
                    self?.finish(.failure(StudioToolFailure.expired))
                }
                let proxy = connection.remoteObjectProxyWithErrorHandler { [weak self] _ in
                    self?.finish(.failure(StudioToolFailure.unavailable))
                }
                guard let service = proxy as? StudioToolProtocol else {
                    finish(.failure(StudioToolFailure.unavailable))
                    return
                }
                service.evaluate(data) { [weak self] result in
                    guard let result, result.count <= StudioToolRequest.outputLimit else {
                        self?.finish(.failure(StudioToolFailure.failed))
                        return
                    }
                    self?.finish(.success(result))
                }
            }
        } onCancel: { self.finish(.failure(CancellationError())) }
    }
}

actor StudioToolClient {
    static let shared = StudioToolClient()
    private var running = false

    func evaluate(_ request: StudioToolRequest) async throws -> Data {
        guard let id = Bundle.main.bundleIdentifier,
              request.input.utf8.count <= StudioToolRequest.inputLimit,
              request.source.utf8.count <= StudioToolRequest.sourceLimit else {
            throw StudioToolFailure.unavailable
        }
        while running { try await Task.sleep(for: .milliseconds(20)) }
        try Task.checkCancellation()
        running = true
        defer { running = false }
        let reply = StudioToolReply(service: id + ".StudioToolRunner")
        let data = try await reply.submit(JSONEncoder().encode(request))
        try Task.checkCancellation()
        return data
    }
}
