import Foundation

enum IntegrationTool: String, CaseIterable, Hashable, Identifiable, Sendable {
    case pi
    case codex
    case claudeCode
    case hermes
    case openCode
    case aider
    case goose
    case crush
    case qwenCode
    case openClaw
    case zed
    case continueDev
    case vscode
    case cline
    case cursor
    case jetbrains
    case buzz
    case openInterpreter
    case dsh

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .pi: "Pi"
        case .codex: "Codex"
        case .claudeCode: "Claude Code"
        case .hermes: "Hermes"
        case .openCode: "OpenCode"
        case .aider: "Aider"
        case .goose: "Goose"
        case .crush: "Crush"
        case .qwenCode: "Qwen Code"
        case .openClaw: "OpenClaw"
        case .zed: "Zed"
        case .continueDev: "Continue"
        case .vscode: "VS Code"
        case .cline: "Cline"
        case .cursor: "Cursor"
        case .jetbrains: "JetBrains"
        case .buzz: "Buzz"
        case .openInterpreter: "Open Interpreter"
        case .dsh: "DeepSeek Harness"
        }
    }

    var commandName: String {
        switch self {
        case .pi: "pi"
        case .codex: "codex"
        case .claudeCode: "claude"
        case .hermes: "hermes"
        case .openCode: "opencode"
        case .aider: "aider"
        case .goose: "goose"
        case .crush: "crush"
        case .qwenCode: "qwen"
        case .openClaw: "openclaw"
        case .zed: "zed"
        case .continueDev: "cn"
        case .vscode: "code"
        case .cline: "cline"
        case .cursor: "cursor"
        case .jetbrains: "jetbrains"
        case .buzz: "buzz"
        case .openInterpreter: "interpreter"
        case .dsh: "dsh"
        }
    }

    var optionalLaunchFlag: String? {
        switch self {
        case .openCode: "--standalone"
        default: nil
        }
    }

    var logoAssetName: String { "IntegrationLogo-\(rawValue)" }

    var summary: String {
        switch self {
        case .pi: String(localized: "Minimal, extensible coding agent")
        case .codex: String(localized: "OpenAI coding agent for the terminal")
        case .claudeCode: String(localized: "Anthropic’s agentic coding tool")
        case .hermes: String(localized: "Open agent with tools, skills, and memory")
        case .openCode: String(localized: "Open-source coding agent")
        case .aider: String(localized: "AI pair programming in your terminal")
        case .goose: String(localized: "Extensible on-machine AI agent")
        case .crush: String(localized: "Glamourous terminal coding agent")
        case .qwenCode: String(localized: "Agentic coding CLI tuned for Qwen")
        case .openClaw: String(localized: "Open personal AI agent and gateway")
        case .zed: String(localized: "High-performance, multiplayer code editor")
        case .continueDev: String(localized: "Open-source AI code assistant")
        case .vscode: String(localized: "Copilot BYOK via an OpenAI-compatible endpoint")
        case .cline: String(localized: "OpenAI-compatible provider in the Cline extension")
        case .cursor: String(localized: "OpenAI-compatible endpoint in Cursor’s AI panel")
        case .jetbrains: String(localized: "OpenAI-compatible endpoint in JetBrains AI Assistant")
        case .buzz: String(localized: "Self-hostable workspace for people and AI agents")
        case .openInterpreter: String(localized: "Codex-compatible terminal coding agent")
        case .dsh: String(localized: "OpenAI-compatible provider in DeepSeek Harness (dsh)")
        }
    }

    var installURL: URL {
        switch self {
        case .pi: URL(string: "https://pi.dev/docs/latest")!
        case .codex: URL(string: "https://developers.openai.com/codex/cli")!
        case .claudeCode: URL(string: "https://code.claude.com/docs/en/setup")!
        case .hermes: URL(string: "https://github.com/NousResearch/hermes-agent")!
        case .openCode: URL(string: "https://opencode.ai/docs")!
        case .aider: URL(string: "https://aider.chat/docs/install.html")!
        case .goose: URL(string: "https://github.com/block/goose")!
        case .crush: URL(string: "https://github.com/charmbracelet/crush")!
        case .qwenCode: URL(string: "https://github.com/QwenLM/qwen-code")!
        case .openClaw: URL(string: "https://docs.openclaw.ai/")!
        case .zed: URL(string: "https://zed.dev/download")!
        case .continueDev: URL(string: "https://docs.continue.dev/cli/quickstart")!
        case .vscode: URL(string: "https://code.visualstudio.com/docs/copilot/language-models")!
        case .cline: URL(string: "https://marketplace.visualstudio.com/items?itemName=saoudrizwan.claude-dev")!
        case .cursor: URL(string: "https://docs.cursor.com/settings/models")!
        case .jetbrains: URL(string: "https://www.jetbrains.com/help/ai-assistant/configure-openai-compatible-models.html")!
        case .buzz: URL(string: "https://github.com/block/buzz")!
        case .openInterpreter: URL(string: "https://www.openinterpreter.com/docs/terminal/install")!
        case .dsh: URL(string: "https://github.com/deepseek-ai/deepseek-harness")!
        }
    }

    var preferredModelHint: String? {
        switch self {
        case .qwenCode: String(localized: "Tuned for Qwen models — works with any model served here.")
        default: nil
        }
    }

    var isGuidedSetup: Bool {
        switch self {
        case .vscode: true
        case .cline: true
        case .cursor: true
        case .jetbrains: true
        case .buzz: true
        case .dsh: true
        default: false
        }
    }

    var appBundleIdentifier: String? {
        switch self {
        case .vscode: "com.microsoft.VSCode"
        case .cursor: "com.todesktop.230313mzl4w4u92"
        default: nil
        }
    }

    var guidedSetupSteps: [String] {
        switch self {
        case .vscode:
            [
                String(localized: "Start Amsi Nativ’s server and load a model from the Models page."),
                String(localized: "In VS Code, open the Command Palette and run \u{201C}Chat: Manage Language Models\u{201D}."),
                String(localized: "Choose \u{201C}OpenAI Compatible\u{201D}, set the Base URL and API key shown above, then choose your model."),
                String(localized: "Or install a community \u{201C}OpenAI Compatible\u{201D} chat extension and point it at the same Base URL and key.")
            ]
        case .cline:
            [
                String(localized: "Start Amsi Nativ’s server and load a model from the Models page."),
                String(localized: "Install the Cline extension in VS Code (or a compatible editor)."),
                String(localized: "Open Cline's settings and add an API Provider of type \u{201C}OpenAI Compatible\u{201D}."),
                String(localized: "Set the Base URL and API key shown above, then choose your model.")
            ]
        case .cursor:
            [
                String(localized: "Start Amsi Nativ’s server and load a model from the Models page."),
                String(localized: "In Cursor, open Settings \u{2192} Models."),
                String(localized: "Enable \u{201C}Override OpenAI Base URL\u{201D} and set the Base URL and API key shown above."),
                String(localized: "Add your model name, then choose it in the language model picker.")
            ]
        case .jetbrains:
            [
                String(localized: "Start Amsi Nativ’s server and load a model from the Models page."),
                String(localized: "In your JetBrains IDE, open Settings \u{2192} Tools \u{2192} AI Assistant \u{2192} Models."),
                String(localized: "Under Providers & API keys, add an \u{201C}OpenAI Compatible\u{201D} provider with the Base URL and API key shown above."),
                String(localized: "Choose your model, then use it from the AI Assistant chat.")
            ]
        case .buzz:
            [
                String(localized: "Start Amsi Nativ’s server and load a model from the Models page."),
                String(localized: "Install Buzz from github.com/block/buzz, add an agent, then open Edit Agent for it."),
                String(localized: "Set LLM provider to \u{201C}OpenAI-compatible\u{201D} (not \u{201C}OpenAI\u{201D}), then enter the API key above as the OpenAI-compatible Runtime API Key."),
                String(localized: "Set the Base URL under Advanced, choose your model from the Model dropdown, then message the agent in a room to use it.")
            ]
        case .dsh:
            [
                String(localized: "Start Amsi Nativ’s server and load a model from the Models page."),
                String(localized: "Run npx @deepseek-ai/dsh web (or dsh from a source checkout), then open Settings \u{2192} Models \u{2192} Add a custom provider."),
                String(localized: "Set the API protocol to \u{201C}openai-completions\u{201D}, then set the Base URL and API key shown above."),
                String(localized: "Add your model id from the list, then choose it as the default model in dsh.")
            ]
        default:
            []
        }
    }

    var guidedSetupCaveat: String? {
        switch self {
        case .vscode: String(localized: "Copilot BYOK requires the GitHub Copilot extension, signed in.")
        case .cline: String(localized: "Cline runs inside VS Code and compatible editors.")
        case .cursor: String(localized: "Only Cursor’s chat/AI panel honors a custom OpenAI endpoint \u{2014} Tab and inline edits stay on Cursor’s own models.")
        case .jetbrains: String(localized: "Requires the AI Assistant plugin (recent JetBrains IDE versions).")
        case .buzz: String(localized: "Buzz’s agent only acts on tool calls, so pick a model with reliable tool-calling \u{2014} a small/XS model may reply in plain text instead, which the agent can’t act on.")
        case .dsh: String(localized: "dsh always sends an API key with each request, so keep the one shown above rather than leaving it blank.")
        default: nil
        }
    }
}

struct IntegrationModelDescriptor: Identifiable, Equatable, Sendable {
    let id: String
    let displayName: String
    let provider: LocalModelProvider?
    let contextWindow: Int?
    let supportsVision: Bool
    let supportsReasoning: Bool
    let supportsTools: Bool
}

struct IntegrationToolStatus: Equatable, Sendable {
    var executableURL: URL?
    var version: String?
    var isConfigured: Bool

    static let unavailable = IntegrationToolStatus(executableURL: nil, version: nil, isConfigured: false)
}

enum IntegrationServiceError: LocalizedError {
    case missingExecutable(IntegrationTool)
    case invalidConfiguration(URL)
    case noModel
    case serverUnavailable
    case modelLoadFailed(String, String)
    case modelLoadTimedOut(String)
    case terminalLaunchFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingExecutable(let tool):
            return String(localized: "\(tool.displayName) is not installed or could not be found in the application bundle or shell PATH.")
        case .invalidConfiguration(let url):
            return String(localized: "The existing configuration at \(url.path) is not valid JSON. It was left unchanged.")
        case .noModel:
            return String(localized: "Choose an installed language model first.")
        case .serverUnavailable:
            return String(localized: "The local model server did not become ready in time.")
        case .modelLoadFailed(let model, let message):
            return String(localized: "Couldn’t load \(model): \(message)")
        case .modelLoadTimedOut(let model):
            return String(localized: "Loading \(model) took longer than five minutes. The coding tool was not opened.")
        case .terminalLaunchFailed(let message):
            return String(localized: "Couldn’t open Terminal: \(message)")
        }
    }
}
