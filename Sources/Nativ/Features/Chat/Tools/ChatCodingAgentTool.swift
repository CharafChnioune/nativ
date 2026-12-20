import Foundation
import NativServerKit

/// Amsi does not write software itself. It instructs Claude Code or Codex and keeps them at it until the check passes.
enum ChatCodingAgentTool {
    static let toolName = "coding_agent"
    /// The user's default agent, set in the tools list.
    static let agentKey = "amsi.codingAgent"
    static let maximumAttempts = 5
    static let agentTimeout: TimeInterval = 3600
    static let checkTimeout: TimeInterval = 1200

    static let definition = MLXChatToolDefinition(function: .init(
        name: toolName,
        description: """
            Have a coding agent (Claude Code or Codex) build or change software in a folder. Never write the code \
            yourself: describe the goal, what must work and how to verify it. Pass check, a shell command that proves \
            the work (build and tests); it runs in a sandbox that writes only in the folder. The tool runs the agent, runs the check, and sends failures back to the same \
            agent until the check passes, at most \(maximumAttempts) times. Read the result. Call again with \
            continue true to give the same agent session a follow-up. Report only what the check confirms.
            """,
        parameters: .object([
            "type": .string("object"), "additionalProperties": .bool(false),
            "properties": .object([
                "task": .object(["type": .string("string"), "description": .string("The complete instruction for the coding agent.")]),
                "cwd": .object(["type": .string("string"), "description": .string("Absolute path of the project folder. It is created when missing.")]),
                "check": .object(["type": .string("string"), "description": .string("Shell command run in cwd that exits 0 only when the work is right, such as swift build && swift test.")]),
                "agent": .object(["type": .string("string"), "enum": .array([.string("claude"), .string("codex")]),
                                  "description": .string("Leave out to use the user's default.")]),
                "continue": .object(["type": .string("boolean"), "description": .string("Continue the agent's last session in this folder.")]),
            ]),
            "required": .array([.string("task"), .string("cwd")]),
        ])))

    struct Request: Equatable {
        let task: String
        let cwd: URL
        let check: String?
        let agent: String?
        let continues: Bool

        init(call: MLXChatToolCall, home: String = Self.home) throws {
            guard call.function?.name == toolName, let json = call.function?.arguments,
                  let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
                  Set(object.keys).isSubset(of: ["task", "cwd", "check", "agent", "continue"]),
                  let task = object["task"] as? String, !task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  task.utf8.count <= 32_768, let folder = object["cwd"] as? String else {
                throw AmsiError("coding_agent needs task and cwd.")
            }
            let agent = object["agent"] as? String
            guard agent == nil || agent == "claude" || agent == "codex" else { throw AmsiError("agent must be claude or codex.") }
            let check = (object["check"] as? String).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            if let reason = check.flatMap({ TerminalCommandSafetyPolicy.assess(command: $0).blockedReason }) { throw AmsiError(reason) }
            self.task = task
            self.cwd = try Self.folder(folder, home: home)
            self.check = check
            self.agent = agent
            continues = object["continue"] as? Bool ?? false
        }

        static let home = real(FileManager.default.homeDirectoryForCurrentUser).path

        /// The agent works without asking inside this folder, so it must be a project folder: below the home folder by
        /// its real path, never a hidden or system folder and never a whole personal folder. The temporary folder is
        /// shared with every other app, so it is no place for a project.
        static func folder(_ raw: String, home: String = Self.home) throws -> URL {
            let path = NSString(string: raw).expandingTildeInPath
            let refused = AmsiError("cwd must be the absolute path of a project folder inside your home folder, not a hidden or Library folder.")
            guard path.hasPrefix("/") else { throw refused }
            let url = real(URL(fileURLWithPath: path, isDirectory: true))
            guard url.path.hasPrefix(home + "/") else { throw refused }
            let below = url.path.dropFirst(home.count + 1).split(separator: "/")
            let personal = ["Desktop", "Documents", "Downloads", "Movies", "Music", "Pictures", "Public"]
            guard !below.isEmpty, !below.contains(where: { $0.hasPrefix(".") }), !["Library", "Applications"].contains(String(below[0])),
                  below.count > 1 || !personal.contains(String(below[0]))
            else { throw refused }
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            // A link made in the meantime must not move the folder somewhere else.
            guard real(url) == url else { throw refused }
            return url
        }

        /// The path with every link resolved, also when its last folders do not exist yet.
        static func real(_ url: URL) -> URL {
            var existing = url.standardizedFileURL
            var missing: [String] = []
            while existing.path != "/", !FileManager.default.fileExists(atPath: existing.path) {
                missing.insert(existing.lastPathComponent, at: 0)
                existing.deleteLastPathComponent()
            }
            guard let resolved = realpath(existing.path, nil) else { return url.standardizedFileURL }
            defer { free(resolved) }
            return missing.reduce(URL(fileURLWithPath: String(cString: resolved), isDirectory: true)) {
                $0.appendingPathComponent($1, isDirectory: true)
            }
        }
    }

    private static func quoted(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    // MARK: Sandbox

    /// Folders in the home folder that builds write to: caches only, never a folder with a tool's settings or start-up
    /// scripts (~/.gradle/init.d, ~/.m2/settings.xml, SwiftPM's configuration) or one on the PATH.
    private static let caches = ["Library/Caches/org.swift.swiftpm", "Library/Caches/pip", "Library/Developer/Xcode/DerivedData",
                                 "Library/org.swift.swiftpm/security", ".npm", ".cache", ".cargo/registry", ".cargo/git",
                                 ".gradle/caches", ".gradle/wrapper/dists", ".m2/repository"]
    /// Tool folders that builds only read.
    private static let tools = ["Library/Developer", "Library/org.swift.swiftpm", ".swiftpm", ".cargo", ".rustup", ".bun", ".nvm", ".pyenv",
                                ".gradle", ".m2", ".local/bin", ".local/lib", ".gitconfig"]
    /// The user's temporary folder and the compiler's module cache, by their real paths.
    /// shortcut: the temporary folder is shared with the user's other apps, because Apple's build tools ignore TMPDIR
    /// (swbuild.tmp.*, TemporaryItems); narrow it when they honour a private one.
    private static let userRoot = Request.real(FileManager.default.temporaryDirectory.deletingLastPathComponent()).path
    private static let temporary = [userRoot + "/T", userRoot + "/C/clang"]

    /// Claude Code's own sandbox, the counterpart of Codex's workspace-write: commands write only in the project folder,
    /// the temporary folders and the caches of package managers, and nothing runs outside the sandbox. The task text comes
    /// from a local model that may have read a web page, so the agent never gets the whole Mac.
    static let claudeSettings: String = {
        // Keys, tokens, browser profiles, mail and other apps' data: not for a build, and the agent has network access.
        let secrets = ["~/.ssh", "~/.aws", "~/.gnupg", "~/.netrc", "~/.git-credentials", "~/.npmrc", "~/.pypirc", "~/.docker", "~/.kube",
                       "~/.codex", "~/.config/gh", "~/.config/hub", "~/.config/op", "~/.config/gcloud", "~/.config/opencode",
                       "~/.local/share/opencode", "~/.cargo/credentials.toml", "~/.cargo/credentials", "~/.zsh_history",
                       "~/.bash_history", "~/Library/Keychains", "~/Library/Cookies", "~/Library/Safari", "~/Library/Mail",
                       "~/Library/Messages", "~/Library/Containers", "~/Library/Group Containers"]
            + ["Google", "Firefox", "BraveSoftware", "Microsoft Edge", "Arc", "Chromium", "com.operasoftware.Opera", "Claude",
               "io.github.charafchnioune.nativ"].map { "~/Library/Application Support/" + $0 }
        let settings: [String: Any] = [
            "sandbox": [
                "enabled": true, "autoAllowBashIfSandboxed": true, "allowUnsandboxedCommands": false, "failIfUnavailable": true,
                "filesystem": ["denyRead": secrets,
                               "allowWrite": temporary + temporary.map { String($0.dropFirst("/private".count)) } + caches.map { "~/" + $0 }],
                "network": ["allowedDomains": ["github.com", "*.github.com", "*.githubusercontent.com", "registry.npmjs.org",
                                               "pypi.org", "files.pythonhosted.org", "crates.io", "static.crates.io", "index.crates.io"]],
            ],
            "permissions": ["deny": secrets.flatMap { ["Read(\($0))", "Read(\($0)/**)"] }],
        ]
        return String(decoding: (try? JSONSerialization.data(withJSONObject: settings, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data(),
                      as: UTF8.self)
    }()

    /// The check runs code the agent wrote, so it gets walls of its own: it writes in the project, the temporary folder
    /// and package caches, and of the home folder it reads only the project and the tool folders. The network stays open.
    static func checkCommand(_ check: String, cwd: String, home: String = Request.home) -> String {
        func paths(_ list: [String]) -> String {
            list.map { "(subpath \"" + $0.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\")" }
                .joined(separator: " ")
        }
        let inHome = { (list: [String]) in list.map { home + "/" + $0 } }
        let profile = "(version 1)(allow default)(deny file-write*)"
            + "(allow file-write* \(paths(["/dev", cwd] + temporary + inHome(caches))))"
            + "(deny file-read-data \(paths([home, userRoot])))"
            + "(allow file-read-data \(paths([cwd] + temporary + inHome(caches + tools))))"
            + "(deny file-read-data \(paths(inHome([".cargo/credentials.toml", ".cargo/credentials"]))))"
        return "/usr/bin/sandbox-exec -p \(quoted(profile)) /bin/zsh -c \(quoted(check))"
    }

    /// Headless runs under the user's own login. Both agents may edit files and run commands in the folder without asking.
    static func command(agent: String, executable: String, task: String, continues: Bool, cwd: String, lastMessage: String) -> String {
        let parts: [String]
        // `codex exec resume` has no -s and falls back to read-only, so the sandbox goes in as a config value there.
        if agent == "codex" {
            parts = [quoted(executable), "exec"] + (continues ? ["resume", "--last", "-c", "sandbox_mode=workspace-write"] : ["-s", "workspace-write", "-C", quoted(cwd)])
                + ["-c", "sandbox_workspace_write.network_access=true", "--skip-git-repo-check", "-o", quoted(lastMessage), quoted(task)]
        } else {
            parts = [quoted(executable), "-p", quoted(task), "--output-format", "text", "--permission-mode", "acceptEdits",
                     "--permission-prompts", "none", "--settings", quoted(claudeSettings)] + (continues ? ["--continue"] : [])
        }
        // Both wait for a prompt on stdin when it is open: Codex does not start its turn until stdin closes.
        return parts.joined(separator: " ") + " </dev/null"
    }

    static func executable(_ agent: String, path: String = ChatTerminalToolExecutor.scrubbedEnvironment()["PATH"] ?? "") -> String? {
        let manager = FileManager.default
        let name = agent == "codex" ? "codex" : "claude"
        let home = manager.homeDirectoryForCurrentUser.path
        let bundled = agent == "codex" ? [
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex", "/Applications/ChatGPT.app/Contents/Resources/codex",
            "/Applications/Codex.app/Contents/Resources/codex",
        ] : [home + "/.claude/local/claude", home + "/.local/bin/claude"]
        return (path.split(separator: ":").map { $0 + "/" + name } + bundled).first(where: manager.isExecutableFile(atPath:))
    }

    private static func tail(_ text: String, _ limit: Int) -> String { text.count > limit ? "…" + text.suffix(limit) : text }

    static func execute(
        call: MLXChatToolCall,
        defaultAgent: String = UserDefaults.standard.string(forKey: agentKey) ?? "claude",
        locate: (String) -> String? = { executable($0) },
        home: String = Request.home,
        run: ChatTerminalToolDependencies.Run
    ) async throws -> String {
        let request = try Request(call: call, home: home)
        let agent = request.agent ?? defaultAgent
        guard let executable = locate(agent) else {
            throw AmsiError(agent == "codex" ? "Codex is not installed on this Mac." : "Claude Code is not installed on this Mac.")
        }
        let environment = ChatTerminalToolExecutor.scrubbedEnvironment()
        let lastMessage = FileManager.default.temporaryDirectory.appendingPathComponent("amsi-coding-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: lastMessage) }
        var task = request.task
        var continues = request.continues
        var payload: [String: Any] = ["agent": agent, "cwd": request.cwd.path]
        for attempt in 1...maximumAttempts {
            try Task.checkCancellation()
            let work = try await run(TerminalProcessRequest(
                command: command(agent: agent, executable: executable, task: task, continues: continues, cwd: request.cwd.path,
                                 lastMessage: lastMessage.path),
                currentDirectoryURL: request.cwd, timeout: agentTimeout, environment: environment))
            let said = (try? String(contentsOf: lastMessage, encoding: .utf8)) ?? work.stdout
            payload["attempts"] = attempt
            payload["agent_message"] = tail(FileReadSecretRedactor.redact(said).text, 6000)
            guard work.exitCode == 0, !work.timedOut else {
                payload["ok"] = false
                payload["error"] = work.timedOut ? "The coding agent timed out." : "The coding agent stopped with an error."
                payload["agent_error"] = tail(FileReadSecretRedactor.redact(work.stderr).text, 3000)
                break
            }
            guard let check = request.check else {
                payload["ok"] = true
                payload["verified"] = false
                payload["note"] = "No check was given, so nothing proves the work. Verify it yourself."
                break
            }
            let checked = try await run(TerminalProcessRequest(
                command: checkCommand(check, cwd: request.cwd.path, home: home), currentDirectoryURL: request.cwd, timeout: checkTimeout,
                environment: environment))
            let output = tail(FileReadSecretRedactor.redact(checked.stdout + "\n" + checked.stderr).text, 4000)
            payload["check_exit_code"] = checked.exitCode.map { Int($0) } ?? -1
            payload["check_output"] = output
            // SwiftPM cannot start its own sandbox inside this one: that is the check's fault, not the code's.
            if output.contains("sandbox_apply: Operation not permitted") {
                payload["ok"] = false
                payload["error"] = "The check runs in a sandbox and cannot start one of its own. Add --disable-sandbox to swift build and swift test in check, then call again with continue true."
                break
            }
            if checked.exitCode == 0, !checked.timedOut {
                payload["ok"] = true
                payload["verified"] = true
                break
            }
            payload["ok"] = false
            payload["verified"] = false
            payload["error"] = "The check still fails after \(attempt) attempt\(attempt == 1 ? "" : "s")."
            continues = true
            task = """
                The check `\(check)` fails\(checked.timedOut ? " (it timed out)" : " with exit code \(checked.exitCode ?? -1)"). \
                Find the cause, fix it, and run the check yourself until it passes. Output of the check:

                \(output)
                """
        }
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }
}
