import Foundation
import NativServerKit

/// Only interactive chat waits here. Studio has its own durable job observer.
struct GenerationChatRun: Sendable {
    let local: GenerationConnection?
    var allowsProviderPicker = true
    let submitted: @MainActor @Sendable (String) -> Void

    /// A separate cleanup task still runs when the user stops the enclosing chat task.
    static func swapping<T: Sendable>(
        release: @escaping @Sendable () async throws -> Void,
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        try await release()
        let value: T
        do {
            try Task.checkCancellation()
            value = try await operation()
        } catch {
            await Task { try? await release() }.value
            throw error
        }
        try await Task { try await release() }.value
        try Task.checkCancellation()
        return value
    }

    /// The embedded server retires only idle groups on their owning threads. Never manage a remote server.
    func releaseModels(session: URLSession = .shared) async throws {
        guard let local else { return }
        guard ["127.0.0.1", "localhost", "::1", "[::1]"].contains(local.baseURL.host) else {
            throw GenerationAPIError(code: "not_local", message: "Modelbeheer is alleen beschikbaar op de lokale Mac.")
        }
        struct Memory: Decodable {
            struct Model: Decodable { let kind: String }
            let loaded_models: [Model]
        }
        var request = URLRequest(url: local.baseURL.appendingPathComponent("v1/amsi/unload-idle"))
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(local.apiKey)", forHTTPHeaderField: "Authorization")
        for _ in 0..<40 {
            try Task.checkCancellation()
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode
            if status == 200 {
                let snapshot = try JSONDecoder().decode(Memory.self, from: data)
                if !snapshot.loaded_models.contains(where: { ["text_generation", "image_generation", "image_edit"].contains($0.kind) }) {
                    return
                }
            } else if status != 409 {
                throw GenerationAPIError(code: "swap_unavailable", message: "Amsi kon de modelwissel niet bevestigen.")
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw GenerationAPIError(code: "compute_busy", message: "Het vorige model is nog in gebruik. Probeer het later opnieuw.")
    }

    func wait(for initial: GenerationJob, reference: GenerationChatJobReference,
              client: NativGenerationClient, localWorker: Bool) async throws -> String {
        guard initial.storeID == reference.storeID, initial.jobID == reference.jobID,
              initial.sessionID == reference.sessionID, initial.modality == reference.modality else {
            throw GenerationJournalError.identityMismatch
        }
        await submitted(String(decoding: try JSONEncoder().encode(reference), as: UTF8.self))
        var finished = initial.state.isTerminal
        do {
            let asset = try await Self.output(initial, reference: reference, client: client)
            finished = true
            if localWorker { try await Self.waitUntilIdle(client) }
            var result: [String: String] = [
                "store_id": reference.storeID, "job_id": reference.jobID, "session_id": reference.sessionID,
                "modality": reference.modality.rawValue, "state": "succeeded", "asset_id": asset.assetID,
                "filename": asset.filename, "format": asset.mimeType
            ]
            if let title = initial.request["title"]?.stringValue { result["title"] = title }
            if let model = initial.profile["display_name"]?.stringValue { result["model"] = model }
            // Report measured output only. A requested duration can be an upper bound.
            if let duration = asset.metadata["duration_seconds"]?.numberValue ?? asset.metadata["duration"]?.numberValue,
               duration.isFinite, duration > 0 {
                result["duration_seconds"] = String((duration * 10).rounded() / 10)
            }
            for name in ["width", "height", "sample_rate", "channels"] {
                if let value = asset.metadata[name]?.integerValue, value > 0 { result[name] = String(value) }
            }
            if asset.modality == .video {
                result["audio"] = asset.metadata["audio"]?.objectValue == nil ? "silent" : "native"
            }
            return String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
        } catch {
            let cancelled = Task.isCancelled || error is CancellationError
            let shouldCancel = cancelled && !finished
            await Task {
                if shouldCancel { _ = try? await client.cancel(jobID: reference.jobID) }
                if localWorker && !finished { try? await Self.waitUntilIdle(client) }
            }.value
            if cancelled { throw CancellationError() }
            throw error
        }
    }

    // Publication precedes shutdown of the isolated MLX worker and release of its lease.
    private static func waitUntilIdle(_ client: NativGenerationClient) async throws {
        for _ in 0..<80 {
            if try await client.serverState()["active_count"]?.integerValue == 0 { return }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw GenerationAPIError(code: "compute_busy", message: "De mediaserver is nog bezig. Controleer de taak in de mediabibliotheek.")
    }

    static func output(_ initial: GenerationJob, reference: GenerationChatJobReference,
                       client: NativGenerationClient) async throws -> GenerationAsset {
        var job = initial
        var retries = 0
        while true {
            try Task.checkCancellation()
            guard job.storeID == reference.storeID, job.jobID == reference.jobID,
                  job.sessionID == reference.sessionID, job.modality == reference.modality else {
                throw GenerationJournalError.identityMismatch
            }
            if job.state == .succeeded, let id = job.assetID {
                let asset = try await client.asset(id: id)
                guard asset.storeID == job.storeID, asset.assetID == id, asset.jobID == job.jobID,
                      asset.modality == job.modality, !asset.trashed, asset.byteSize > 0 else {
                    throw GenerationJournalError.identityMismatch
                }
                return asset
            }
            if job.state.isTerminal || [.recoveryHold, .retrievalPending, .submissionUnknown].contains(job.state) {
                throw job.error ?? GenerationAPIError(code: job.state.rawValue,
                    message: "Geen bevestigd bestand. Controleer de taak in de mediabibliotheek. Start geen tweede generatie.")
            }
            try await Task.sleep(for: .seconds(1))
            do {
                job = try await client.job(id: reference.jobID)
                retries = 0
            } catch {
                try Task.checkCancellation()
                guard retries < 3, error is URLError || (error as? GenerationAPIError)?.retryable == true else { throw error }
                retries += 1
            }
        }
    }
}
