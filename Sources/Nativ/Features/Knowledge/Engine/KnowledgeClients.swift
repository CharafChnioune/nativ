import Foundation

// What the engine needs from the model server. Tests use stand-ins; the app uses `KnowledgeServer`.

protocol KnowledgeEmbedding: Sendable {
    /// One vector per text, in the order given. The texts are embedded exactly as written.
    func embed(texts: [String], model: String) async throws -> [[Float]]
    func embed(imageAt url: URL, model: String) async throws -> [Float]
}

struct KnowledgeRerankItem: Equatable, Sendable {
    var text: String? = nil
    var image: URL? = nil
}

protocol KnowledgeReranking: Sendable {
    /// A relevance between 0 and 1 for every document, in the order given.
    func rerank(query: String, documents: [KnowledgeRerankItem], model: String) async throws -> [Double]
}

protocol KnowledgeTranscribing: Sendable {
    /// The speech in a WAV file as timed pieces of text. Times count from the start of the file.
    func transcribe(wav: Data, model: String) async throws -> [KnowledgeRecord]
}

enum KnowledgeServerError: Error, Equatable {
    /// Another job holds the computer's model capacity: wait and try again.
    case busy
    /// The server is not running or cannot be reached.
    case unreachable
    case failed(Int, String)
}

/// The local model server over HTTP.
struct KnowledgeServer: KnowledgeEmbedding, KnowledgeReranking, KnowledgeTranscribing {
    let baseURL: URL
    var apiKey: String? = nil
    /// Loading a large model for the first request can take minutes.
    var timeout: TimeInterval = 600

    func embed(texts: [String], model: String) async throws -> [[Float]] {
        guard !texts.isEmpty else { return [] }
        return try await embeddings(input: texts.map { $0 as Any }, model: model, count: texts.count)
    }

    func embed(imageAt url: URL, model: String) async throws -> [Float] {
        let item: [String: Any] = ["type": "image_url", "image_url": ["url": try Self.dataURL(forImageAt: url)]]
        return try await embeddings(input: [item], model: model, count: 1)[0]
    }

    func rerank(query: String, documents: [KnowledgeRerankItem], model: String) async throws -> [Double] {
        guard !documents.isEmpty else { return [] }
        let items: [Any] = try documents.map { document in
            guard let image = document.image else { return document.text ?? "" }
            var item: [String: Any] = ["image": try Self.dataURL(forImageAt: image)]
            item["text"] = document.text
            return item
        }
        let data = try await send(json: ["model": model, "query": query, "documents": items], to: "v1/rerank")
        let reply = try JSONDecoder().decode(RerankReply.self, from: data)
        var scores = [Double](repeating: 0, count: documents.count)
        for result in reply.results where scores.indices.contains(result.index) {
            scores[result.index] = result.relevance_score
        }
        return scores
    }

    func transcribe(wav: Data, model: String) async throws -> [KnowledgeRecord] {
        let boundary = "NativKnowledge-\(UUID().uuidString)"
        var body = Data()
        for (name, value) in [("model", model), ("response_format", "verbose_json")] {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        body.append(wav)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        let data = try await send(body, contentType: "multipart/form-data; boundary=\(boundary)", to: "v1/audio/transcriptions")
        let reply = try JSONDecoder().decode(TranscriptionReply.self, from: data)
        let segments = (reply.segments ?? []).compactMap { segment -> KnowledgeRecord? in
            let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : KnowledgeRecord(text: text, start: segment.start, end: segment.end)
        }
        if !segments.isEmpty { return segments }
        let text = (reply.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? [] : [KnowledgeRecord(text: text)]
    }

    // MARK: - Private

    private struct EmbeddingsReply: Decodable {
        struct Item: Decodable {
            let index: Int
            let embedding: String
        }
        let data: [Item]
    }

    private struct RerankReply: Decodable {
        struct Result: Decodable {
            let index: Int
            let relevance_score: Double
        }
        let results: [Result]
    }

    private struct TranscriptionReply: Decodable {
        struct Segment: Decodable {
            let start: Double?
            let end: Double?
            let text: String
        }
        let text: String?
        let segments: [Segment]?
    }

    private func embeddings(input: [Any], model: String, count: Int) async throws -> [[Float]] {
        // Base64 keeps a batch of large vectors a fraction of the size of JSON numbers.
        let data = try await send(json: ["model": model, "input": input, "encoding_format": "base64"], to: "v1/embeddings")
        let items = try JSONDecoder().decode(EmbeddingsReply.self, from: data).data.sorted { $0.index < $1.index }
        let vectors = items.map { item -> [Float] in
            guard let bytes = Data(base64Encoded: item.embedding) else { return [] }
            var vector = [Float](repeating: 0, count: bytes.count / MemoryLayout<Float>.size)
            guard !vector.isEmpty else { return [] }
            _ = vector.withUnsafeMutableBufferPointer { bytes.copyBytes(to: $0) }
            return vector
        }
        guard vectors.count == count, !vectors.contains(where: \.isEmpty) else {
            throw KnowledgeServerError.failed(200, "The server returned \(vectors.count) vectors for \(count) inputs.")
        }
        return vectors
    }

    private func send(json: [String: Any], to path: String) async throws -> Data {
        try await send(try JSONSerialization.data(withJSONObject: json), contentType: "application/json", to: path)
    }

    private func send(_ body: Data, contentType: String, to path: String) async throws -> Data {
        var request = URLRequest(url: baseURL.appendingPathComponent(path), timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        if let apiKey, !apiKey.isEmpty { request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.upload(for: request, from: body)
        } catch let error as URLError where error.code != .cancelled && error.code != .timedOut {
            throw KnowledgeServerError.unreachable
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 409 { throw KnowledgeServerError.busy }
        guard (200..<300).contains(status) else {
            throw KnowledgeServerError.failed(status, String(String(decoding: data, as: UTF8.self).prefix(300)))
        }
        return data
    }

    private static func dataURL(forImageAt url: URL) throws -> String {
        "data:image/jpeg;base64," + (try Data(contentsOf: url)).base64EncodedString()
    }
}
