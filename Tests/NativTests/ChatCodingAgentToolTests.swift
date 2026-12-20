import NativServerKit
import XCTest

final class ChatCodingAgentToolTests: XCTestCase {
    private var folder: URL!
    /// Stands in for the home folder, so no test creates a folder in the real one.
    private let home = ChatCodingAgentTool.Request.real(FileManager.default.temporaryDirectory).path

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("amsi-coding-test-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func call(_ extra: String = "") -> MLXChatToolCall {
        .init(id: "build", function: .init(name: "coding_agent",
            arguments: #"{"task":"Bouw het pakket. Gebruik 'enkele' aanhalingstekens.","cwd":"\#(folder.path)"\#(extra)}"#))
    }

    private static func result(_ exit: Int32, _ output: String = "", timedOut: Bool = false) -> TerminalProcessResult {
        .init(stdout: output, stderr: "", exitCode: exit, terminationSignal: nil, timedOut: timedOut,
              durationMilliseconds: 1, outputTruncated: false)
    }

    /// Runs the tool with a fake process runner: `checks` are the exit codes of the successive check runs.
    private func run(_ call: MLXChatToolCall, agent: String = "claude", checks: [Int32] = [], agentExit: Int32 = 0) async throws
        -> (payload: [String: Any], commands: [String]) {
        let log = Commands(checks: checks)
        let content = try await ChatCodingAgentTool.execute(call: call, defaultAgent: agent, locate: { "/opt/tools/" + $0 }, home: home) { request in
            let check = await log.add(request.command)
            if request.command.hasPrefix("'/opt/tools/") { return Self.result(agentExit, "klaar") }
            return Self.result(check, "3 tests, 1 failure")
        }
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any])
        return (payload, await log.all)
    }

    private actor Commands {
        var all: [String] = []
        var checks: [Int32]
        init(checks: [Int32]) { self.checks = checks }
        /// Records the command and returns the exit code the next check run gets.
        func add(_ command: String) -> Int32 {
            all.append(command)
            return command.hasPrefix("'/opt/tools/") || checks.isEmpty ? 0 : checks.removeFirst()
        }
    }

    func testCommandLinesRunEachAgentHeadlessInTheFolder() throws {
        let claude = ChatCodingAgentTool.command(agent: "claude", executable: "/bin/claude", task: "it's done", continues: false,
                                                 cwd: "/tmp/p", lastMessage: "/tmp/m")
        XCTAssertTrue(claude.hasPrefix(#"'/bin/claude' -p 'it'\''s done' --output-format text --permission-mode acceptEdits "#
            + "--permission-prompts none --settings '{"), claude)
        XCTAssertTrue(claude.hasSuffix("}' </dev/null"), claude)
        // Claude Code never runs without its sandbox: no bypass mode, and no command may leave the sandbox.
        XCTAssertFalse(claude.contains("bypassPermissions"))
        let settings = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(ChatCodingAgentTool.claudeSettings.utf8)) as? [String: Any])
        let sandbox = try XCTUnwrap(settings["sandbox"] as? [String: Any])
        XCTAssertEqual(sandbox["enabled"] as? Bool, true)
        XCTAssertEqual(sandbox["allowUnsandboxedCommands"] as? Bool, false)
        XCTAssertEqual(sandbox["failIfUnavailable"] as? Bool, true)
        let writable = try XCTUnwrap((sandbox["filesystem"] as? [String: Any])?["allowWrite"] as? [String])
        XCTAssertFalse(writable.contains { ["~", "~/", "/", NSHomeDirectory()].contains($0) })
        let hidden = try XCTUnwrap((sandbox["filesystem"] as? [String: Any])?["denyRead"] as? [String])
        let denied = try XCTUnwrap((settings["permissions"] as? [String: Any])?["deny"] as? [String])
        XCTAssertFalse(writable.contains { ["~/.cargo", "~/.gradle", "~/.m2", "~/.swiftpm", "~/Library/Developer", "/private/tmp"].contains($0) },
                       "No folder on the PATH or with a tool's settings is writable")
        for path in ["~/.ssh", "~/Library/Keychains", "~/.config/gh", "~/.codex", "~/.zsh_history"] {
            XCTAssertTrue(hidden.contains(path), path)
            XCTAssertTrue(denied.contains("Read(\(path)/**)"), path)
        }
        XCTAssertTrue(ChatCodingAgentTool.command(agent: "claude", executable: "c", task: "t", continues: true, cwd: "", lastMessage: "")
            .hasSuffix("--continue </dev/null"))
        let codex = ChatCodingAgentTool.command(agent: "codex", executable: "/bin/codex", task: "t", continues: false,
                                                cwd: "/tmp/my project", lastMessage: "/tmp/m")
        XCTAssertTrue(codex.hasPrefix("'/bin/codex' exec -s workspace-write -C '/tmp/my project' "), codex)
        XCTAssertTrue(codex.hasSuffix("-o '/tmp/m' 't' </dev/null"), codex)
        XCTAssertTrue(ChatCodingAgentTool.command(agent: "codex", executable: "c", task: "t", continues: true, cwd: "/p", lastMessage: "m")
            .hasPrefix("'c' exec resume --last -c sandbox_mode=workspace-write "))
    }

    func testRepeatsUntilTheCheckPasses() async throws {
        let done = try await run(call(#","check":"swift test""#), checks: [1, 1, 0])
        XCTAssertEqual(done.payload["ok"] as? Bool, true)
        XCTAssertEqual(done.payload["verified"] as? Bool, true)
        XCTAssertEqual(done.payload["attempts"] as? Int, 3)
        XCTAssertEqual(done.commands.count, 6)
        XCTAssertFalse(done.commands[0].contains("--continue"))
        // The failure goes back to the same session, with what the check printed.
        XCTAssertTrue(done.commands[2].contains("--continue"))
        XCTAssertTrue(done.commands[2].contains("3 tests, 1 failure"))
        // The check runs code the agent wrote: in a sandbox that writes in the project and reads no other part of the home folder.
        XCTAssertTrue(done.commands[1].hasPrefix("/usr/bin/sandbox-exec -p '(version 1)(allow default)(deny file-write*)"), done.commands[1])
        XCTAssertTrue(done.commands[1].hasSuffix(" /bin/zsh -c 'swift test'"), done.commands[1])
        let profile = ChatCodingAgentTool.checkCommand("true", cwd: "/Users/x/code/it's \"mine\"", home: "/Users/x")
        XCTAssertTrue(profile.contains(#"(deny file-read-data (subpath "/Users/x") (subpath "/"#), profile)
        XCTAssertTrue(profile.contains(#"(subpath "/Users/x/code/it'\''s \"mine\"")"#), profile)
        XCTAssertFalse(profile.contains(#"(subpath "/Users/x/.cargo/bin")"#))
        XCTAssertTrue(profile.contains(#"(deny file-read-data (subpath "/Users/x/.cargo/credentials.toml")"#), profile)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path), "A missing project folder is created")
    }

    func testStopsAfterFiveFailedChecksAndSaysSo() async throws {
        let stuck = try await run(call(#","check":"make test","agent":"codex""#), checks: Array(repeating: 2, count: 9))
        XCTAssertEqual(stuck.payload["ok"] as? Bool, false)
        XCTAssertEqual(stuck.payload["verified"] as? Bool, false)
        XCTAssertEqual(stuck.payload["attempts"] as? Int, ChatCodingAgentTool.maximumAttempts)
        XCTAssertEqual(stuck.payload["check_exit_code"] as? Int, 2)
        XCTAssertEqual(stuck.commands.count, 10)
        XCTAssertTrue(stuck.commands[0].hasPrefix("'/opt/tools/codex' exec -s workspace-write"))
        XCTAssertTrue(stuck.commands[2].hasPrefix("'/opt/tools/codex' exec resume --last"))
    }

    func testWithoutACheckNothingIsCalledVerifiedAndAFailedAgentStopsTheLoop() async throws {
        let unchecked = try await run(call())
        XCTAssertEqual(unchecked.payload["ok"] as? Bool, true)
        XCTAssertEqual(unchecked.payload["verified"] as? Bool, false)
        XCTAssertEqual(unchecked.commands.count, 1)
        let failed = try await run(call(#","check":"swift test""#), agentExit: 1)
        XCTAssertEqual(failed.payload["ok"] as? Bool, false)
        XCTAssertEqual(failed.commands.count, 1, "No check after an agent that failed")
    }

    func testRefusesUnsafeFoldersChecksAndMissingAgents() async throws {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        XCTAssertThrowsError(try ChatCodingAgentTool.Request.folder(folder.path), "The shared temporary folder is no project folder")
        for path in ["/", home, home + "/Desktop", "relative/path", "/tmp", "/tmp/project", "/usr/local/project", "/Applications/project",
                     home + "/.ssh", home + "/.config/project", home + "/Library/LaunchAgents", home + "/Desktop/project/.git",
                     home + "/Desktop/../.ssh", home + "/Applications/project"] {
            XCTAssertThrowsError(try ChatCodingAgentTool.Request.folder(path), path)
        }
        // A link to a refused folder is refused by where it leads.
        let link = folder.deletingLastPathComponent().appendingPathComponent("amsi-link-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: URL(fileURLWithPath: home + "/Library"))
        defer { try? FileManager.default.removeItem(at: link) }
        XCTAssertThrowsError(try ChatCodingAgentTool.Request.folder(link.path + "/LaunchAgents"))
        XCTAssertThrowsError(try ChatCodingAgentTool.Request(call: call(#","check":"rm -rf /""#), home: self.home))
        XCTAssertThrowsError(try ChatCodingAgentTool.Request(call: call(#","agent":"gpt""#), home: self.home))
        XCTAssertThrowsError(try ChatCodingAgentTool.Request(call: call(#","shell":"true""#), home: self.home))
        do {
            _ = try await ChatCodingAgentTool.execute(call: call(), defaultAgent: "codex", locate: { _ in nil }, home: self.home) { _ in Self.result(0) }
            XCTFail("A missing agent must be reported")
        } catch let error as AmsiError {
            XCTAssertTrue(error.message.contains("Codex"))
        }
        let operation = ChatToolOperation.classify(toolName: "coding_agent", customKind: nil, workAction: nil, isMCP: false,
                                                   usesNativeFilesystem: false, protectedWrite: false)
        XCTAssertEqual(operation, .command)
        XCTAssertTrue(ChatToolRegistry.definitions(canEditImage: false).contains(ChatCodingAgentTool.definition))
    }
}
