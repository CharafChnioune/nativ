import Foundation
import NativServerKit

struct MCPCatalogEntry: Decodable, Equatable, Identifiable, Sendable {
    struct LegacyLaunchConfiguration: Decodable, Equatable, Sendable {
        let command: String
        let arguments: [String]

        private enum CodingKeys: String, CodingKey {
            case command
            case arguments = "args"
        }

        init(command: String, arguments: [String] = []) {
            self.command = command
            self.arguments = arguments
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            command = try container.decode(String.self, forKey: .command)
            arguments = try container.decodeIfPresent([String].self, forKey: .arguments) ?? []
        }
    }

    let id: String
    let name: String
    let summary: String
    let command: String
    let arguments: [String]
    let symbol: String
    let tintName: String
    let requiredEnvironment: [String]
    let excludedEnvironment: [String]
    let legacyLaunchConfigurations: [LegacyLaunchConfiguration]
    /// The server takes its allowed root folder as a trailing argument that Nativ
    /// supplies per call, so the root is never stored in `arguments`.
    let requiresFolder: Bool
    let sourceURL: String?

    var logoAssetName: String { "MCPLogo-\(name)" }

    private enum CodingKeys: String, CodingKey {
        case id, name, summary, command, symbol, sourceURL, requiresFolder
        case arguments = "args"
        case tintName = "tint"
        case requiredEnvironment = "requiredEnv"
        case excludedEnvironment = "excludedEnv"
        case legacyLaunchConfigurations
    }

    init(
        id: String,
        name: String,
        summary: String,
        command: String,
        arguments: [String] = [],
        symbol: String = "server.rack",
        tintName: String = "accent",
        requiredEnvironment: [String] = [],
        excludedEnvironment: [String] = [],
        legacyLaunchConfigurations: [LegacyLaunchConfiguration] = [],
        requiresFolder: Bool = false,
        sourceURL: String? = nil
    ) {
        self.id = id
        self.name = name
        self.summary = summary
        self.command = command
        self.arguments = arguments
        self.symbol = symbol
        self.tintName = tintName
        self.requiredEnvironment = requiredEnvironment
        self.excludedEnvironment = excludedEnvironment
        self.legacyLaunchConfigurations = legacyLaunchConfigurations
        self.requiresFolder = requiresFolder
        self.sourceURL = sourceURL
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        summary = try container.decode(String.self, forKey: .summary)
        command = try container.decode(String.self, forKey: .command)
        arguments = try container.decodeIfPresent([String].self, forKey: .arguments) ?? []
        symbol = try container.decodeIfPresent(String.self, forKey: .symbol) ?? "server.rack"
        tintName = try container.decodeIfPresent(String.self, forKey: .tintName) ?? "accent"
        requiredEnvironment = try container.decodeIfPresent(
            [String].self,
            forKey: .requiredEnvironment
        ) ?? []
        excludedEnvironment = try container.decodeIfPresent(
            [String].self,
            forKey: .excludedEnvironment
        ) ?? []
        legacyLaunchConfigurations = try container.decodeIfPresent(
            [LegacyLaunchConfiguration].self,
            forKey: .legacyLaunchConfigurations
        ) ?? []
        requiresFolder = try container.decodeIfPresent(Bool.self, forKey: .requiresFolder) ?? false
        sourceURL = try container.decodeIfPresent(String.self, forKey: .sourceURL)
    }

    func makeConfiguration(isEnabled: Bool = true) -> MCPServerConfig {
        MCPServerConfig(
            catalogID: id,
            name: name,
            command: command,
            arguments: arguments,
            isEnabled: isEnabled
        )
    }
}

enum MCPServerCatalogError: Error, Equatable {
    case duplicateIdentifier(String)
    case duplicateLaunchConfiguration(String)
}

/// Immutable index of the MCP servers supplied with Nativ.
///
/// Catalog identifiers are the durable identity. Launch configuration matching
/// exists only to adopt settings created before `MCPServerConfig.catalogID` was
/// introduced.
struct MCPServerCatalog: Sendable {
    static let bundled: MCPServerCatalog = {
        let resourceBundles = [Bundle.main, Bundle(for: BundleLocator.self)]
        guard let url = resourceBundles.lazy.compactMap({
            $0.url(forResource: "MCPCatalog", withExtension: "json")
        }).first else {
            assertionFailure("MCPCatalog.json is missing from the application bundle")
            return .empty
        }

        do {
            let entries = try JSONDecoder().decode(
                [MCPCatalogEntry].self,
                from: Data(contentsOf: url)
            )
            return try MCPServerCatalog(entries: entries)
        } catch {
            assertionFailure("Could not load MCPCatalog.json: \(error)")
            return .empty
        }
    }()

    static let empty = MCPServerCatalog(
        entries: [],
        entriesByID: [:],
        entryIDsByLaunchConfiguration: [:]
    )

    let entries: [MCPCatalogEntry]

    private let entriesByID: [String: MCPCatalogEntry]
    private let entryIDsByLaunchConfiguration: [LaunchConfiguration: String]

    init(entries: [MCPCatalogEntry]) throws {
        var entriesByID: [String: MCPCatalogEntry] = [:]
        var entryIDsByLaunchConfiguration: [LaunchConfiguration: String] = [:]

        for entry in entries {
            guard entriesByID.updateValue(entry, forKey: entry.id) == nil else {
                throw MCPServerCatalogError.duplicateIdentifier(entry.id)
            }

            let launchConfigurations = [LaunchConfiguration(entry: entry)]
                + entry.legacyLaunchConfigurations.map(LaunchConfiguration.init)
            for launchConfiguration in launchConfigurations {
                guard entryIDsByLaunchConfiguration.updateValue(
                    entry.id,
                    forKey: launchConfiguration
                ) == nil else {
                    throw MCPServerCatalogError.duplicateLaunchConfiguration(
                        launchConfiguration.command
                    )
                }
            }
        }

        self.init(
            entries: entries,
            entriesByID: entriesByID,
            entryIDsByLaunchConfiguration: entryIDsByLaunchConfiguration
        )
    }

    func entry(id: String) -> MCPCatalogEntry? {
        entriesByID[id]
    }

    func entry(matching server: MCPServerConfig) -> MCPCatalogEntry? {
        if let catalogID = server.catalogID {
            return entriesByID[catalogID]
        }

        let launchConfiguration = LaunchConfiguration(server: server)
        guard let entryID = entryIDsByLaunchConfiguration[launchConfiguration] else {
            return nil
        }
        return entriesByID[entryID]
    }

    func configuredServer(
        for entry: MCPCatalogEntry,
        in servers: [MCPServerConfig]
    ) -> MCPServerConfig? {
        configurationIndex(for: entry, in: servers).map { servers[$0] }
    }

    func isEnabled(_ entry: MCPCatalogEntry, in servers: [MCPServerConfig]) -> Bool {
        configuredServer(for: entry, in: servers)?.isEnabled == true
    }

    /// Enables or disables a built-in server without duplicating legacy settings.
    /// Disabling an unconfigured server is a no-op; enabling it installs the
    /// catalog defaults and records its stable catalog identity.
    func setEnabled(
        _ enabled: Bool,
        for entry: MCPCatalogEntry,
        in servers: inout [MCPServerConfig]
    ) {
        if let index = configurationIndex(for: entry, in: servers) {
            synchronizeConfiguration(at: index, with: entry, in: &servers)
            servers[index].isEnabled = enabled
        } else if enabled {
            servers.append(entry.makeConfiguration())
        }
    }

    @discardableResult
    func migrateConfigurations(in servers: inout [MCPServerConfig]) -> Bool {
        var changed = false
        for entry in entries {
            guard let index = configurationIndex(for: entry, in: servers) else { continue }
            let original = servers[index]
            synchronizeConfiguration(at: index, with: entry, in: &servers)
            changed = changed || servers[index] != original
        }
        return changed
    }

    func customServers(in servers: [MCPServerConfig]) -> [MCPServerConfig] {
        servers.filter { entry(matching: $0) == nil }
    }

    private init(
        entries: [MCPCatalogEntry],
        entriesByID: [String: MCPCatalogEntry],
        entryIDsByLaunchConfiguration: [LaunchConfiguration: String]
    ) {
        self.entries = entries
        self.entriesByID = entriesByID
        self.entryIDsByLaunchConfiguration = entryIDsByLaunchConfiguration
    }

    private func configurationIndex(
        for entry: MCPCatalogEntry,
        in servers: [MCPServerConfig]
    ) -> Int? {
        if let index = servers.firstIndex(where: { $0.catalogID == entry.id }) {
            return index
        }

        let expectedLaunchConfiguration = LaunchConfiguration(entry: entry)
        return servers.firstIndex {
            guard $0.catalogID == nil else { return false }
            let launchConfiguration = LaunchConfiguration(server: $0)
            return launchConfiguration == expectedLaunchConfiguration
                || entry.legacyLaunchConfigurations.contains {
                    LaunchConfiguration($0) == launchConfiguration
                }
        }
    }

    private func synchronizeConfiguration(
        at index: Int,
        with entry: MCPCatalogEntry,
        in servers: inout [MCPServerConfig]
    ) {
        servers[index].catalogID = entry.id
        let launch = LaunchConfiguration(server: servers[index])
        guard launch == LaunchConfiguration(entry: entry)
            || entry.legacyLaunchConfigurations.contains(where: { LaunchConfiguration($0) == launch })
        else { return }
        servers[index].command = entry.command
        servers[index].arguments = entry.arguments
        for name in entry.excludedEnvironment {
            servers[index].environment[name] = nil
        }
    }

    private struct LaunchConfiguration: Hashable, Sendable {
        let command: String
        let arguments: [String]

        init(entry: MCPCatalogEntry) {
            command = entry.command
            arguments = entry.arguments
        }

        init(server: MCPServerConfig) {
            command = server.command
            arguments = server.arguments
        }

        init(_ legacy: MCPCatalogEntry.LegacyLaunchConfiguration) {
            command = legacy.command
            arguments = legacy.arguments
        }
    }

    private final class BundleLocator {}
}

// MARK: - Normtijden

/// Opt-in connection to the local Normtijden helper (`helper/mcp.py`), a
/// Python 3.10+ stdio MCP server that ships with the Normtijden extension.
///
/// Nothing is installed, enabled or guessed here: the user picks the helper and,
/// separately, the one folder agents may submit quotations from. The result is
/// an ordinary `MCPServerConfig`, so lifecycle, tool discovery and tool
/// permissions stay those of every other MCP server. Access rights, shared norms
/// and the data folder remain the helper's own: Amsi Lab passes no data folder,
/// no credentials and no rights.
enum NormtijdenMCP {
    static let catalogID = "normtijden"
    static let serverName = "Normtijden"
    static let helperFilename = "mcp.py"
    /// The helper imports this module from its own folder; its presence tells a
    /// Normtijden helper apart from any other `mcp.py`.
    static let helperCompanionFilename = "opdrachten.py"
    static let attachmentsKey = "NORMTIJDEN_BIJLAGEN"
    static let agentKey = "NORMTIJDEN_AGENT"
    static let agentName = "amsi"
    /// Never passed on: the helper's default data folder is shared with the
    /// browser side, so an inherited override would split the two.
    static let dataDirectoryKey = "NORMTIJDEN_MAP"
    static let minimumPython = PythonVersion(major: 3, minor: 10)
    static let quoteExtensions: Set<String> = ["pdf", "xlsx"]
    /// Running this stub without the developer tools makes macOS offer to install
    /// them, and Apple's own Python is older than 3.10 anyway.
    static let systemPythonStub = "/usr/bin/python3"

    struct PythonVersion: Comparable, Equatable, Sendable, CustomStringConvertible {
        let major: Int
        let minor: Int

        init(major: Int, minor: Int) {
            self.major = major
            self.minor = minor
        }

        /// Accepts `3.12`, `3.12.4` and `Python 3.12.4`.
        init?(parsing text: String) {
            guard let token = text.split(whereSeparator: \.isWhitespace).last else { return nil }
            let parts = token.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count >= 2, let major = Int(parts[0]), let minor = Int(parts[1]),
                major >= 0, minor >= 0 else { return nil }
            self.init(major: major, minor: minor)
        }

        var description: String { "\(major).\(minor)" }

        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.major, lhs.minor) < (rhs.major, rhs.minor)
        }
    }

    enum Problem: LocalizedError, Equatable {
        case helperNotChosen
        case helperNotAbsolute
        case helperMissing(String)
        case helperNotRecognized(String)
        case folderNotChosen
        case folderNotAbsolute
        case folderMissing(String)
        case folderTooBroad(String)
        case folderUnsupportedCharacter(String)
        case folderChanged(String)
        case pythonNotFound
        case pythonMissing(String)
        case pythonTooOld(path: String, found: String)
        case pythonSystemStub
        case configurationChanged
        case quoteMissing(String)
        case quoteUnsupported(String)
        case quoteOutsideFolder(String)
        case quoteUnreadable(String)
        case notConnected
        case toolsMissing(String)

        var errorDescription: String? {
            switch self {
            case .quoteUnreadable(let path):
                "The quotation \(path) cannot be read."
            case .notConnected:
                "Normtijden is not connected. Turn it on and wait until its tools are listed."
            case .toolsMissing(let names):
                "The connected helper does not offer the tools needed to check a quotation (\(names))."
            case .helperNotChosen:
                "Choose the Normtijden helper (mcp.py)."
            case .helperNotAbsolute:
                "The Normtijden helper must be chosen by its full path."
            case .helperMissing(let path):
                "The Normtijden helper was not found at \(path)."
            case .helperNotRecognized(let path):
                "\(path) is not the Normtijden helper: choose mcp.py in the helper folder of the extension, next to opdrachten.py."
            case .folderNotChosen:
                "Choose the folder agents may submit quotations from."
            case .folderNotAbsolute:
                "The quotations folder must be chosen by its full path."
            case .folderMissing(let path):
                "The quotations folder was not found at \(path)."
            case .folderTooBroad(let path):
                "\(path) is too broad: choose a folder that only holds quotations, not your home folder or a folder above it."
            case .folderUnsupportedCharacter(let path):
                "The quotations folder \(path) has a colon or line break in its path, which the helper reads as several folders. Choose or rename the folder."
            case .folderChanged(let path):
                "The quotations folder \(path) now points somewhere else. Choose the folder again."
            case .pythonNotFound:
                "No Python 3.10 or newer was found. Install Python yourself and choose it here; Amsi Lab installs nothing."
            case .pythonMissing(let path):
                "No Python that can be run was found at \(path)."
            case .pythonTooOld(let path, let found):
                "\(path) is Python \(found); the Normtijden helper needs Python 3.10 or newer."
            case .pythonSystemStub:
                "The Python that comes with macOS (/usr/bin/python3) is older than 3.10. Choose a Python 3.10 or newer."
            case .configurationChanged:
                "The Normtijden connection was changed outside its settings. Open the Normtijden settings and save them again."
            case .quoteMissing(let path):
                "No quotation file was found at \(path)."
            case .quoteUnsupported(let path):
                "\(path) is not a quotation the helper reads: choose a pdf or xlsx file."
            case .quoteOutsideFolder(let path):
                "\(path) is outside the quotations folder released to Normtijden."
            }
        }
    }

    /// The three user choices behind a connection, all absolute paths.
    struct Setup: Equatable, Sendable {
        var python: String
        var helper: String
        var folder: String
    }

    // MARK: Validation

    /// The standardized absolute path of a helper the user chose.
    static func validatedHelper(
        _ path: String, fileManager: FileManager = .default
    ) throws -> String {
        guard !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Problem.helperNotChosen
        }
        guard path.hasPrefix("/") else { throw Problem.helperNotAbsolute }
        let url = URL(fileURLWithPath: path, isDirectory: false).standardizedFileURL
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw Problem.helperMissing(url.path)
        }
        let companion = url.deletingLastPathComponent()
            .appendingPathComponent(helperCompanionFilename, isDirectory: false)
        var companionIsDirectory: ObjCBool = false
        guard !isDirectory.boolValue, url.lastPathComponent == helperFilename,
            fileManager.isReadableFile(atPath: url.path),
            fileManager.fileExists(atPath: companion.path, isDirectory: &companionIsDirectory),
            !companionIsDirectory.boolValue
        else { throw Problem.helperNotRecognized(url.path) }
        return url.path
    }

    /// The resolved absolute path of the one folder released for quotations.
    /// It is passed on exactly: never a parent, never a second folder.
    static func validatedFolder(
        _ path: String,
        homeDirectory: String = NSHomeDirectory(),
        fileManager: FileManager = .default
    ) throws -> String {
        guard !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Problem.folderNotChosen
        }
        guard path.hasPrefix("/") else { throw Problem.folderNotAbsolute }
        let chosen = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: chosen.path, isDirectory: &isDirectory),
            isDirectory.boolValue
        else { throw Problem.folderMissing(chosen.path) }
        let resolved = chosen.resolvingSymlinksInPath().path
        // The helper splits NORMTIJDEN_BIJLAGEN on ":", so such a path would
        // release other folders than the chosen one.
        guard !resolved.contains(where: { $0 == ":" || $0.isNewline || $0 == "\0" }) else {
            throw Problem.folderUnsupportedCharacter(resolved)
        }
        let home = URL(fileURLWithPath: homeDirectory, isDirectory: true)
            .standardizedFileURL.resolvingSymlinksInPath().path
        guard resolved != "/", !isInside(home, resolved) else {
            throw Problem.folderTooBroad(resolved)
        }
        return resolved
    }

    /// The resolved path of a quotation file inside the released folder.
    static func validatedQuote(
        _ path: String, folder: String, fileManager: FileManager = .default
    ) throws -> String {
        guard path.hasPrefix("/") else { throw Problem.quoteOutsideFolder(path) }
        let url = URL(fileURLWithPath: path, isDirectory: false).standardizedFileURL
        let resolved = url.resolvingSymlinksInPath()
        // Location first: nothing outside the folder is examined any further.
        guard isStrictlyInside(resolved.path, resolvedFolder(folder)) else {
            throw Problem.quoteOutsideFolder(url.path)
        }
        // A name with a line break would add lines of its own to the chat request made from it.
        let breaks = CharacterSet.controlCharacters.union(.newlines)
        guard !(url.path + resolved.path).unicodeScalars.contains(where: { breaks.contains($0) }) else {
            throw Problem.quoteUnsupported(url.path)
        }
        // The link is already followed, so this is the type of the file itself.
        guard let type = (try? fileManager.attributesOfItem(atPath: resolved.path))?[.type]
            as? FileAttributeType
        else { throw Problem.quoteMissing(url.path) }
        guard type == .typeRegular,
            quoteExtensions.contains(url.pathExtension.lowercased()),
            quoteExtensions.contains(resolved.pathExtension.lowercased())
        else { throw Problem.quoteUnsupported(url.path) }
        guard fileManager.isReadableFile(atPath: resolved.path) else {
            throw Problem.quoteUnreadable(url.path)
        }
        return resolved.path
    }

    // MARK: Checking a quotation from a chat

    /// The exact chat tool names of the connected helper.
    struct CheckTools: Equatable, Sendable {
        let submit: String
        let check: String
        let result: String?
        let answer: String?
    }

    /// Finds the helper's tools among the ones the host discovered. `name` is
    /// what a chat model calls, `displayName` what the helper calls it.
    static func checkTools(
        in tools: [(name: String, displayName: String)]
    ) throws -> CheckTools {
        guard !tools.isEmpty else { throw Problem.notConnected }
        func name(_ tool: String) -> String? {
            tools.first { $0.displayName == tool }?.name
        }
        guard let submit = name("submit_quote"), let check = name("check_quote") else {
            throw Problem.toolsMissing("submit_quote, check_quote")
        }
        return CheckTools(
            submit: submit, check: check,
            result: name("view_result"), answer: name("resolve_uncertainty")
        )
    }

    /// The request a user sends in a chat to have one quotation checked: the
    /// file, the tools in the order the helper needs them, and what stays with
    /// the user. It is only text; sending it and approving each tool stay manual.
    static func checkRequest(quote: String, tools: CheckTools) -> String {
        var lines = [
            String(localized: "Check this quotation with Normtijden: \(quote)"),
            String(localized: "1. Call \(tools.submit) with exactly this path."),
            String(localized: "2. Call \(tools.check) with the quote id you get back."),
        ]
        if let result = tools.result {
            lines.append(String(localized: "3. Show me the result: status, differences in hours and amounts, each with its source. You can read it again with \(result)."))
        } else {
            lines.append(String(localized: "3. Show me the result: status, differences in hours and amounts, each with its source."))
        }
        if let answer = tools.answer {
            lines.append(String(localized: "4. Put every open question to me and pass my answer on with \(answer). Answer nothing on my behalf."))
        } else {
            lines.append(String(localized: "4. Put every open question to me. Answer nothing on my behalf."))
        }
        lines.append(String(localized: "Tell me what you are doing at each step. Do not approve, reject or send anything."))
        return lines.joined(separator: "\n")
    }

    // MARK: Saving from the setup sheet

    /// What the user has chosen in the setup sheet. An empty `python` means:
    /// find an installed Python 3.10 or newer.
    struct Choices: Equatable, Sendable {
        var helper: String
        var folder: String
        var python: String
        var isEnabled: Bool
    }

    /// Checking the choices takes a moment and runs off the main thread. This
    /// keeps a finished check from saving anything the user no longer wants:
    /// one check at a time, and its result counts only when it was not
    /// cancelled and the choices are still the ones that were checked.
    struct SaveGate {
        private var pending: (token: UUID, choices: Choices)?

        init() {}

        var isChecking: Bool { pending != nil }

        /// Starts a check, or returns nil while another one is running.
        mutating func begin(_ choices: Choices) -> UUID? {
            guard pending == nil else { return nil }
            let token = UUID()
            pending = (token, choices)
            return token
        }

        /// Cancel, close or dismiss: a running check may no longer save.
        mutating func cancel() {
            pending = nil
        }

        /// Ends the check with this token. True only when its result may be used.
        mutating func finish(_ token: UUID, current: Choices) -> Bool {
            guard let pending, pending.token == token else { return false }
            self.pending = nil
            return pending.choices == current
        }
    }

    // MARK: Python

    typealias PythonProbe = @Sendable (URL) -> PythonVersion?

    /// Interpreters worth probing, best first. Only names and folders are
    /// inspected here; nothing is run.
    static func pythonCandidates(
        searchPath: String?, fileManager: FileManager = .default
    ) -> [String] {
        let directories = (searchPath ?? "").split(separator: ":").map(String.init)
            + ["/opt/homebrew/bin", "/usr/local/bin"]
        let names = (Int(minimumPython.minor)...20).reversed().map { "python3.\($0)" } + ["python3"]
        var seen = Set<String>()
        var candidates: [String] = []
        for directory in directories where directory.hasPrefix("/") {
            for name in names {
                let path = URL(fileURLWithPath: directory, isDirectory: true)
                    .appendingPathComponent(name, isDirectory: false).standardizedFileURL.path
                guard path != systemPythonStub, seen.insert(path).inserted,
                    fileManager.isExecutableFile(atPath: path) else { continue }
                candidates.append(path)
            }
        }
        return candidates
    }

    /// The absolute path of a Python 3.10+ interpreter: the user's own choice
    /// when given, otherwise the first installed candidate that qualifies.
    static func resolvePython(
        preferred: String?,
        searchPath: String?,
        fileManager: FileManager = .default,
        probe: PythonProbe = { NormtijdenMCP.probePythonVersion($0) }
    ) throws -> String {
        if let preferred, !preferred.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard preferred.hasPrefix("/") else { throw Problem.pythonMissing(preferred) }
            let path = URL(fileURLWithPath: preferred, isDirectory: false).standardizedFileURL.path
            guard path != systemPythonStub else { throw Problem.pythonSystemStub }
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: path, isDirectory: &isDirectory),
                !isDirectory.boolValue, fileManager.isExecutableFile(atPath: path),
                let version = probe(URL(fileURLWithPath: path))
            else { throw Problem.pythonMissing(path) }
            guard version >= minimumPython else {
                throw Problem.pythonTooOld(path: path, found: version.description)
            }
            return path
        }
        for path in pythonCandidates(searchPath: searchPath, fileManager: fileManager) {
            if let version = probe(URL(fileURLWithPath: path)), version >= minimumPython {
                return path
            }
        }
        throw Problem.pythonNotFound
    }

    /// Asks one interpreter for its version: started directly, without a shell,
    /// and stopped when it does not answer in time.
    static func probePythonVersion(
        _ executable: URL, timeout: TimeInterval = 5
    ) -> PythonVersion? {
        let process = Process()
        let output = Pipe()
        process.executableURL = executable
        process.arguments = ["-c", "import sys; print('%d.%d' % sys.version_info[:2])"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do { try process.run() } catch { return nil }
        guard finished.wait(timeout: .now() + timeout) == .success else {
            // No answer in time: stop it and give up. The exit status of a
            // process that may still be running is never read.
            process.terminate()
            if finished.wait(timeout: .now() + 1) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = finished.wait(timeout: .now() + 1)
            }
            return nil
        }
        guard !process.isRunning, process.terminationStatus == 0 else { return nil }
        return PythonVersion(parsing: writtenOutput(output.fileHandleForReading))
    }

    /// What an exited process left in its pipe. Read without blocking, so a
    /// child that still holds the pipe open cannot make this wait.
    private static func writtenOutput(_ handle: FileHandle) -> String {
        let descriptor = handle.fileDescriptor
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) >= 0 else { return "" }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 256)
        while data.count < 4096 {
            let count = read(descriptor, &buffer, buffer.count)
            guard count > 0 else { break }
            data.append(contentsOf: buffer[0..<count])
        }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: Configuration

    static func isManaged(_ server: MCPServerConfig) -> Bool {
        server.catalogID == catalogID
    }

    /// The connection the Normtijden settings manage. A server someone added by
    /// hand for an `mcp.py` is not this one: it stays an ordinary custom server
    /// with its own options, and is never changed or removed from here.
    static func configuredServer(in servers: [MCPServerConfig]) -> MCPServerConfig? {
        servers.first(where: isManaged)
    }

    /// Other servers that start the very same helper as the managed connection
    /// (or a second managed one). They are only reported, so the user can decide
    /// which to keep; a model would otherwise see the helper's tools twice.
    static func duplicates(in servers: [MCPServerConfig]) -> [MCPServerConfig] {
        guard let managed = configuredServer(in: servers) else { return [] }
        let helper = setup(of: managed).helper
        return servers.filter { server in
            guard server.id != managed.id else { return false }
            if isManaged(server) { return true }
            return !helper.isEmpty && server.arguments.contains {
                $0.hasPrefix("/")
                    && URL(fileURLWithPath: $0, isDirectory: false).standardizedFileURL.path == helper
            }
        }
    }

    /// The stored choices, as far as the configuration holds them.
    static func setup(of server: MCPServerConfig) -> Setup {
        Setup(
            python: server.command,
            helper: server.arguments.last(where: {
                URL(fileURLWithPath: $0).lastPathComponent == helperFilename
            }) ?? "",
            folder: server.environment[attachmentsKey] ?? ""
        )
    }

    /// The launch configuration for validated choices: interpreter and helper as
    /// separate arguments (spaces need no quoting, no shell is involved) and the
    /// folder and agent name in the environment.
    static func makeConfiguration(
        _ setup: Setup, replacing existing: MCPServerConfig? = nil, isEnabled: Bool
    ) -> MCPServerConfig {
        MCPServerConfig(
            id: existing?.id ?? UUID(),
            catalogID: catalogID,
            name: serverName,
            command: setup.python,
            arguments: [setup.helper],
            environment: [attachmentsKey: setup.folder, agentKey: agentName],
            isEnabled: isEnabled
        )
    }

    /// Validates the choices and stores them as the managed Normtijden
    /// connection. An existing managed connection keeps its identity (so kits,
    /// routines and tool permissions keep pointing at it). No other server is
    /// changed or removed; see `duplicates(in:)`.
    @discardableResult
    static func save(
        helper: String,
        folder: String,
        python: String,
        isEnabled: Bool,
        in servers: inout [MCPServerConfig],
        homeDirectory: String = NSHomeDirectory(),
        fileManager: FileManager = .default
    ) throws -> MCPServerConfig {
        guard python.hasPrefix("/") else { throw Problem.pythonMissing(python) }
        let setup = Setup(
            python: python,
            helper: try validatedHelper(helper, fileManager: fileManager),
            folder: try validatedFolder(
                folder, homeDirectory: homeDirectory, fileManager: fileManager
            )
        )
        let existing = configuredServer(in: servers)
        let saved = makeConfiguration(setup, replacing: existing, isEnabled: isEnabled)
        if let existing, let index = servers.firstIndex(where: { $0.id == existing.id }) {
            servers[index] = saved
        } else {
            servers.append(saved)
        }
        return saved
    }

    // MARK: Guards used by the MCP host

    static func excludedEnvironment(for server: MCPServerConfig) -> [String] {
        isManaged(server) ? [dataDirectoryKey] : []
    }

    /// Why a managed connection must not be started, checked at every start so a
    /// moved helper or folder gives a clear message instead of a broken server.
    static func launchProblem(
        for server: MCPServerConfig,
        homeDirectory: String = NSHomeDirectory(),
        fileManager: FileManager = .default
    ) -> Problem? {
        guard isManaged(server) else { return nil }
        let stored = setup(of: server)
        guard server.command.hasPrefix("/"), server.arguments == [stored.helper],
            server.environment == [attachmentsKey: stored.folder, agentKey: agentName]
        else { return .configurationChanged }
        do {
            guard try validatedHelper(stored.helper, fileManager: fileManager) == stored.helper
            else { return .configurationChanged }
            let folder = try validatedFolder(
                stored.folder, homeDirectory: homeDirectory, fileManager: fileManager
            )
            guard folder == stored.folder else { return .folderChanged(stored.folder) }
        } catch let problem as Problem {
            return problem
        } catch {
            return .configurationChanged
        }
        guard fileManager.isExecutableFile(atPath: server.command) else {
            return .pythonMissing(server.command)
        }
        return nil
    }

    /// The arguments to forward for one call to the managed connection, or the
    /// reason to refuse it. Checked at every call, before anything reaches the
    /// helper:
    /// - the connection is still exactly the approved one; in particular the
    ///   folder is still that same real folder and not a link to another one;
    /// - a `path` names a readable regular pdf or xlsx file inside that folder,
    ///   also after following links. The helper then gets the real path.
    /// Other servers get their arguments back untouched. The helper applies its
    /// own check as well.
    static func checkedToolArguments(
        _ argumentsJSON: String?,
        server: MCPServerConfig,
        homeDirectory: String = NSHomeDirectory(),
        fileManager: FileManager = .default
    ) throws -> String? {
        guard isManaged(server) else { return argumentsJSON }
        if let problem = launchProblem(
            for: server, homeDirectory: homeDirectory, fileManager: fileManager
        ) {
            throw problem
        }
        guard let argumentsJSON,
            var arguments = try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8))
                as? [String: Any],
            let value = arguments["path"]
        else { return argumentsJSON }
        guard let path = value as? String else {
            throw Problem.quoteOutsideFolder(String(describing: value))
        }
        let quote: String
        do {
            quote = try validatedQuote(
                path, folder: server.environment[attachmentsKey] ?? "", fileManager: fileManager
            )
        } catch Problem.quoteOutsideFolder {
            throw Problem.quoteOutsideFolder(path)
        }
        guard quote != path else { return argumentsJSON }
        arguments["path"] = quote
        guard let data = try? JSONSerialization.data(withJSONObject: arguments) else {
            throw Problem.quoteOutsideFolder(path)
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// Why a call to the managed connection is refused, if it is.
    static func toolCallProblem(
        argumentsJSON: String?,
        server: MCPServerConfig,
        homeDirectory: String = NSHomeDirectory(),
        fileManager: FileManager = .default
    ) -> Problem? {
        do {
            _ = try checkedToolArguments(
                argumentsJSON, server: server,
                homeDirectory: homeDirectory, fileManager: fileManager
            )
            return nil
        } catch {
            return error as? Problem ?? .configurationChanged
        }
    }

    // MARK: Paths

    private static func resolvedFolder(_ folder: String) -> String {
        URL(fileURLWithPath: folder, isDirectory: true)
            .standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// `path` is `parent` itself or lies below it.
    private static func isInside(_ path: String, _ parent: String) -> Bool {
        path == parent || isStrictlyInside(path, parent)
    }

    private static func isStrictlyInside(_ path: String, _ parent: String) -> Bool {
        guard parent.hasPrefix("/"), parent != "/" else { return false }
        return path.hasPrefix(parent.hasSuffix("/") ? parent : parent + "/")
    }
}
