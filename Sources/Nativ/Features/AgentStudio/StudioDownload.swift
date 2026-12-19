import CryptoKit
import Foundation
import NativServerKit

enum StudioDownload {
    typealias Fetch = @Sendable (URL) async throws -> (Data, URLResponse)

    static let definition = MLXChatToolDefinition(function: .init(
        name: "studio_download",
        description: """
        Download one public attachment up to 5 MiB into a new file in the approved folder. \
        Supply the exact HTTP(S) URL and a relative path ending in .txt, .md, .csv, .json, .pdf, .png, .jpg or .jpeg. \
        Include sha256 only if the expected digest is known. Does not overwrite or execute files.
        """,
        parameters: .object([
            "type": .string("object"),
            "properties": .object([
                "url": .object(["type": .string("string")]),
                "path": .object(["type": .string("string")]),
                "sha256": .object(["type": .string("string")])
            ]),
            "additionalProperties": .bool(false),
            "required": .array([.string("url"), .string("path")])
        ])
    ))

    private struct Input: Decodable {
        let url: String
        let path: String
        let sha256: String?
    }

    private struct Receipt: Encodable {
        let resolved_path: String
        let sha256: String
        let bytes: Int
        let reused: Bool
        let verified = true
        let ok = true
    }

    @MainActor
    static func execute(arguments: String, root: String?, markDispatch: () throws -> Void) async throws -> StudioToolReceipt {
        try await execute(arguments: arguments, root: root, fetch: {
            try await KnowledgeWebFetcher.bytes(from: $0, accept: "*/*")
        }, markDispatch: markDispatch)
    }

    @MainActor
    static func execute(arguments: String, root: String?, fetch: Fetch,
                        markDispatch: () throws -> Void) async throws -> StudioToolReceipt {
        let input = try JSONDecoder().decode(Input.self, from: Data(arguments.utf8))
        guard let normalized = WebReadURLPolicy.normalizedURL(input.url), let url = URL(string: normalized) else {
            throw StudioProblem("Kies een openbare bijlagelink zonder aanmeldgegevens.")
        }
        let expected = input.sha256?.lowercased()
        if let expected, expected.range(of: #"\A[0-9a-f]{64}\z"#, options: .regularExpression) == nil {
            throw StudioProblem("De verwachte SHA-256 moet 64 hexadecimale tekens bevatten.")
        }
        let policy = try FileWriteAccessPolicy(rootPath: root)
        let file = try destination(input.path, in: policy)
        try Task.checkCancellation()
        let existing = FileManager.default.fileExists(atPath: file.url.path)
        let payload: Data?
        let checksum: String
        if existing, let expected {
            // Recover an interrupted acknowledgement without a second network
            // call. A different file is left in place and never returned.
            payload = nil
            checksum = expected
        } else {
            let (data, response) = try await fetch(url)
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let final = http.url, WebReadURLPolicy.normalizedURL(final.absoluteString) != nil,
                  http.mimeType != "text/html", http.mimeType != "application/xhtml+xml",
                  !data.isEmpty, data.count <= KnowledgeWebFetcher.maximumBytes,
                  matches(data, extension: file.url.pathExtension.lowercased()) else {
                throw StudioProblem("De bijlage ontbreekt of komt niet overeen met het opgegeven bestandstype.")
            }
            checksum = digest(data)
            if let expected, checksum != expected {
                throw StudioProblem("De bijlage heeft een andere inhoud dan verwacht.")
            }
            payload = data
        }
        guard try destination(input.path, in: FileWriteAccessPolicy(rootPath: root)) == file else {
            throw StudioProblem("De doelmap is gewijzigd. Controleer de bestemming opnieuw.")
        }
        try Task.checkCancellation()
        try markDispatch()
        let save = Task.detached(priority: .userInitiated) {
            let writer = SafeLocalFileWriter(maximumBytes: KnowledgeWebFetcher.maximumBytes)
            let reader = SafeLocalFileReader(maximumBytes: KnowledgeWebFetcher.maximumBytes)
            var stamp: FileReadFileStamp?
            if let payload, !existing {
                do {
                    stamp = try writer.write(data: payload, to: file.url, overwrite: false)
                } catch SafeLocalFileWriterError.alreadyExists {
                    // Another writer may have completed the same request.
                }
            }
            let copy = try reader.readSynchronously(url: file.url)
            guard !copy.data.isEmpty, stamp == nil || stamp == copy.stamp,
                  Self.digest(copy.data) == checksum, payload == nil || copy.data == payload,
                  Self.matches(copy.data, extension: file.url.pathExtension.lowercased()) else {
                throw StudioProblem("De opgeslagen bijlage wijkt af. Controleer het bestand voor je verdergaat.")
            }
            let receipt = Receipt(resolved_path: file.displayPath, sha256: checksum,
                                  bytes: copy.data.count, reused: stamp == nil)
            return String(decoding: try JSONEncoder().encode(receipt), as: UTF8.self)
        }
        var result = try await withTaskCancellationHandler {
            try await StudioToolReceipt(save.value)
        } onCancel: { save.cancel() }
        result.files = [file.url]
        return result
    }

    private static func destination(_ path: String, in policy: FileWriteAccessPolicy) throws -> ResolvedFileWritePath {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty, path.utf8.count <= 1024, !path.hasPrefix("~"),
              parts.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") }),
              path.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw StudioProblem("Gebruik een relatief bestandspad in de toegestane map.")
        }
        let file = try policy.resolve(path: path, permitsBinaryDocument: true)
        let allowed = ["txt", "md", "csv", "json", "pdf", "png", "jpg", "jpeg"]
        guard file.approvalRequirement == nil, file.url == policy.rootURL.appendingPathComponent(path),
              allowed.contains(file.url.pathExtension.lowercased()) else {
            throw StudioProblem("Kies een nieuw document of beeld met een toegestane naam.")
        }
        return file
    }

    private static func matches(_ data: Data, extension ext: String) -> Bool {
        switch ext {
        case "pdf": data.starts(with: "%PDF-".utf8)
        case "png": data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10])
        case "jpg", "jpeg": data.starts(with: [255, 216, 255])
        case "json": (try? JSONSerialization.jsonObject(with: data)) != nil
        case "txt", "md", "csv": !data.contains(0) && String(data: data, encoding: .utf8) != nil
        default: false
        }
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
