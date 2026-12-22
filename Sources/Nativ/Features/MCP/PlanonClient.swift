import Foundation

enum ChromeReaderConfiguration {
    static func make(name: String, folder: URL) throws -> MCPServerConfig {
        let fs = FileManager.default
        let script = folder.appendingPathComponent("helper/mcp.mjs")
        guard ["AFIS","TOPdesk"].contains(name), folder.isFileURL,
              folder.lastPathComponent.lowercased() == name.lowercased(),
              fs.fileExists(atPath: folder.appendingPathComponent("manifest.json").path),
              fs.fileExists(atPath: folder.appendingPathComponent("helper/tools.mjs").path),
              fs.fileExists(atPath: script.path),
              let node = ["/opt/homebrew/bin/node","/usr/local/bin/node"].first(where: { fs.isExecutableFile(atPath: $0) })
        else { throw PlanonClient.Problem("Controleer de extensiemap en de lokale Node-installatie.") }
        return MCPServerConfig(name: name, command: node, arguments: [script.path], isEnabled: true)
    }
}
import NativServerKit

/// Only the helper explicitly selected in Extensions is run. MCP cannot choose a path or write files.
struct PlanonClient: Sendable {
    struct Problem: LocalizedError, Sendable {
        let message: String
        var errorDescription: String? { message }
        init(_ text: String) { message = text }
    }

    struct Property: Codable, Identifiable, Sendable {
        let code, name: String
        var kind: String?
        var id: String { code }
    }
    struct Job: Decodable, Identifiable, Sendable {
        let task, code, label, status: String
        let done, total: Int
        var id: String { task }
    }
    struct Status: Decodable, Sendable {
        let revision: Int
        let connected: Bool
        let properties, candidates: [Property]
        let jobs: [Job]
        let available: [String]
        let note: String
        var session: String?
    }
    struct Cell: Decodable, Sendable {
        let text: String

        init(from decoder: Decoder) throws {
            let item = try decoder.singleValueContainer()
            if item.decodeNil() { text = "Onbekend" }
            else if let s = try? item.decode(String.self) { text = s }
            else { text = try item.decode(Decimal.self).description }
        }
    }
    struct Report: Decodable, Sendable {
        let version, code, name, checked, state: String
        let summary: [String]
        let tables: [String: [[Cell]]]
        let headers: [String: [String]]
        let revision: Int
    }
    struct Evidence: Decodable, Sendable {
        let version, system, question: String
        let evidence: [String: String]
    }
    struct Answer: Decodable, Sendable { let version: String; let lines: [String] }
    struct Choice: Codable, Sendable { let selectie: [Int] }

    static func parseChoice(_ text: String) throws -> String {
        let body = text.components(separatedBy: "</think>").last ?? text
        guard let start = body.firstIndex(of: "{"), let end = body.lastIndex(of: "}"), start < end,
              let choice = try? JSONDecoder().decode(Choice.self, from: Data(body[start...end].utf8)),
              choice.selectie.count <= 8, choice.selectie.allSatisfy({ $0 > 0 }) else {
            throw Problem("Het model gaf geen controleerbare selectie. Probeer een gerichtere vraag.")
        }
        return String(decoding: try JSONEncoder().encode(choice.selectie), as: UTF8.self)
    }

    struct File: Decodable, Sendable { let version: String; let data: Data }
    struct OK: Decodable, Sendable {}
    private struct Reply<T: Decodable>: Decodable {
        let ok: Bool
        let error: String?
        let data: T?
    }
    private struct Request: Encodable {
        let op: String
        let args: [String: String]
    }

    let python, bridge: URL
    var mcp: URL { bridge.deletingLastPathComponent().appendingPathComponent("mcp.py") }

    init(folder: URL) throws {
        let files = FileManager.default
        let root = folder.standardizedFileURL
        python = root.appendingPathComponent(".venv/bin/python3")
        bridge = root.appendingPathComponent("helper/bridge.py")
        let marker = root.appendingPathComponent("helper/extension_id")
        guard root.isFileURL, files.isExecutableFile(atPath: python.path),
              files.isReadableFile(atPath: bridge.path), files.isReadableFile(atPath: mcp.path),
              (try? String(contentsOf: marker, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))
                == "bbpnjmafohnckmfgfhjgdcifdikldglf" else {
            throw Problem("Kies de geïnstalleerde map planon met de extensie en de lokale helper.")
        }
    }

    init(server: MCPServerConfig) throws {
        guard server.name == "Planon", server.isEnabled, let path = server.arguments.first else {
            throw Problem("Schakel eerst de Planon-koppeling in.")
        }
        try self.init(folder: URL(fileURLWithPath: path).deletingLastPathComponent().deletingLastPathComponent())
        guard server.arguments == [mcp.path], server.command == python.path else {
            throw Problem("De Planon-koppeling is veranderd. Kies de map opnieuw.")
        }
    }

    func configuration(id: UUID = UUID()) -> MCPServerConfig {
        MCPServerConfig(id: id, name: "Planon", command: python.path, arguments: [mcp.path], isEnabled: true)
    }

    func request<T: Decodable & Sendable>(
        _ operation: String, _ arguments: [String: String] = [:], as: T.Type
    ) async throws -> T {
        let input = try JSONEncoder().encode(Request(op: operation, args: arguments))
        return try await Task.detached(priority: .utility) {
            let child = Process()
            let output = Pipe(), source = Pipe()
            child.executableURL = python
            child.arguments = ["-E", "-s", bridge.path, "app"]
            child.standardInput = source
            child.standardOutput = output
            child.standardError = FileHandle.nullDevice
            try child.run()
            try source.fileHandleForWriting.write(contentsOf: input)
            try source.fileHandleForWriting.close()
            let bytes = try output.fileHandleForReading.readToEnd() ?? Data()
            child.waitUntilExit()
            guard child.terminationStatus == 0,
                  let response = try? JSONDecoder().decode(Reply<T>.self, from: bytes) else {
                throw Problem("Geen geldig antwoord van de lokale Planon-dienst.")
            }
            guard response.ok, let data = response.data else {
                throw Problem(response.error ?? "Geen toegang tot deze selectie.")
            }
            return data
        }.value
    }
}
