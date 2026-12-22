import Foundation
import NativServerKit

/// The owner's work sources (Chrome readers, each with a local helper) arrive as one zip file.
/// They are installed outside the app's own data folder, so an app update neither copies nor removes them.
enum WorkSourcePack {
    static let folders = ["afis", "normtijden", "planon", "topdesk"]
    static let installerName = "installeer.sh"
    /// The pack's tool servers that the Extensions screen lists under Work sources. Normtijden has its own group.
    static let serverNames = ["AFIS", "TOPdesk", "Planon"]
    private static let installing = NSLock()
    static let extensionsAddress = "chrome://extensions"

    struct Problem: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static var installed: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/nl.amsilab.werkbronnen", isDirectory: true)
    }

    static func isInstalled(at root: URL = installed) -> Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent(installerName).path)
    }

    /// The sources hold work data: a tool of theirs runs only when its result goes to the app's own
    /// model server at a loopback address. Goes by the server's name, as the tool name carries nothing else.
    /// shortcut: that server may still hand the model work to a Mac the owner paired (AmsiNetwork);
    /// refuse on that route too when work data may not leave this Mac at all.
    static func mayRun(_ toolName: String, modelServer: URL) -> Bool {
        let name = toolName.lowercased()
        guard ["planon", "topdesk", "afis", "normtijden"].contains(where: { name.hasPrefix("mcp__" + $0) }) else {
            return true
        }
        return ["localhost", "127.0.0.1", "::1", "[::1]"].contains(modelServer.host ?? "")
    }

    /// The folders Chrome must load, one per source.
    static func extensionFolders(in root: URL = installed) -> [URL] {
        folders.map { root.appendingPathComponent($0, isDirectory: true) }
    }

    static func normtijdenHelper(in root: URL = installed) -> URL {
        root.appendingPathComponent("normtijden/helper/\(NormtijdenMCP.helperFilename)")
    }

    /// Unpacks `zip` beside `root`, swaps it in and runs the pack's own installer there: the starters
    /// it writes for Chrome hold full paths, so it must run in the final place. The previous version
    /// comes back when anything fails.
    @discardableResult
    static func install(zip: URL, to root: URL = installed, searchPath: String?) throws -> String {
        guard installing.try() else {
            throw Problem(message: String(localized: "The work sources are already being installed."))
        }
        defer { installing.unlock() }
        let files = FileManager.default
        let staging = root.appendingPathExtension("new")
        let previous = root.appendingPathExtension("previous")
        // A finished install removes `previous`. When it is still there the app stopped halfway:
        // it holds the last good version, and `root` holds one whose installer never finished.
        if files.fileExists(atPath: previous.path) {
            try? files.removeItem(at: root)
            try files.moveItem(at: previous, to: root)
        }
        try? files.removeItem(at: staging)
        try files.createDirectory(at: root.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? files.removeItem(at: staging) }

        // unzip drops ".." from the names in an archive, so nothing lands outside `staging`.
        try run("/usr/bin/unzip", ["-q", "-o", zip.path, "-d", staging.path], searchPath: nil)
        let expected = [installerName] + folders.map { $0 + "/manifest.json" }
        guard expected.allSatisfy({ files.fileExists(atPath: staging.appendingPathComponent($0).path) }) else {
            throw Problem(message: String(localized: "This file is not a work sources pack."))
        }

        let hadPrevious = files.fileExists(atPath: root.path)
        if hadPrevious { try files.moveItem(at: root, to: previous) }
        do {
            try files.moveItem(at: staging, to: root)
            let report = try run(
                "/bin/sh", [root.appendingPathComponent(installerName).path] + (hadPrevious ? [previous.path] : []),
                searchPath: searchPath)
            try? files.removeItem(at: previous)
            return report
        } catch {
            try? files.removeItem(at: root)
            if hadPrevious { try? files.moveItem(at: previous, to: root) }
            throw error
        }
    }

    /// Points the tool servers at the installed pack. A server that already exists keeps its identity,
    /// its name and its on/off state, so what a chat or an agent was allowed stays valid.
    /// Returns what the owner still has to settle for Normtijden, if anything.
    @discardableResult
    static func configure(_ servers: inout [MCPServerConfig], root: URL = installed) throws -> String? {
        for name in ["AFIS", "TOPdesk"] {
            let folder = root.appendingPathComponent(name.lowercased(), isDirectory: true)
            put(try ChromeReaderConfiguration.make(name: name, folder: folder), in: &servers)
        }
        put(try PlanonClient(folder: root.appendingPathComponent("planon", isDirectory: true)).configuration(), in: &servers)
        // Normtijden also needs a quotations folder, and only its owner can release one:
        // a connection that exists moves to the pack, a new one is made in its own settings.
        guard let current = NormtijdenMCP.configuredServer(in: servers) else { return nil }
        let setup = NormtijdenMCP.setup(of: current)
        do {
            try NormtijdenMCP.save(
                helper: normtijdenHelper(in: root).path, folder: setup.folder, python: setup.python,
                isEnabled: current.isEnabled, in: &servers)
            return nil
        } catch {
            // Its quotations folder or Python is gone: that must not undo the other three sources.
            return String(localized: "Normtijden kept its old settings: \(error.localizedDescription)")
        }
    }

    private static func put(_ config: MCPServerConfig, in servers: inout [MCPServerConfig]) {
        var config = config
        if let index = servers.firstIndex(where: { $0.name.caseInsensitiveCompare(config.name) == .orderedSame }) {
            config.id = servers[index].id
            config.name = servers[index].name
            config.isEnabled = servers[index].isEnabled
            servers[index] = config
        } else {
            servers.append(config)
        }
    }

    private static func run(_ tool: String, _ arguments: [String], searchPath: String?) throws -> String {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = output
        if let searchPath, !searchPath.isEmpty {
            process.environment = ProcessInfo.processInfo.environment.merging(["PATH": searchPath]) { $1 }
        }
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            // The last lines say what is missing (Node, Python, an older installation).
            throw Problem(message: text.isEmpty
                ? String(localized: "The work sources could not be installed.")
                : String(text.suffix(600)))
        }
        return text
    }
}
