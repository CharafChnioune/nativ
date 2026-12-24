import Foundation
import NativServerKit

typealias ChatImageModelSelectionHandler =
    @MainActor @Sendable (
        ChatImageModelSelectionRequest
    ) async throws -> String

struct ChatToolExecutionContext: Sendable {
    let imageGenerationModelID: String?
    let baseURL: URL
    let apiKey: String?
    let imageReferences: [ChatImageAttachment]
    let modelSearchPath: String
    let additionalModelSearchPaths: [String]
    var browsingMaximumResultBytes = ChatBrowsingBudget.maximumBytes(context: 8192)
    var sourceSearchRunID: UUID? = nil
    var sourceSearch: PublicSourceTool.Search = PublicSourceTool.search
    var knowledge: ChatKnowledgeToolScope? = nil
    var huggingFaceToken: String? = nil
    var analyticsDatabaseURL: URL? = nil
    var generationConnection: GenerationConnection? = nil
    var generationConnectionIdentity: String? = nil
    var generationIntentID: String? = nil
    var mediaRun: GenerationChatRun? = nil
    var imageToolDependencies = ChatImageToolDependencies.live
    var fileReadRootPath: String? = nil
    var fileReadTracker: ChatReadFileTracker? = nil
    var fileReadMaximumResultCharacters = ChatReadFileToolRegistry.defaultMaximumResultCharacters
    var fileReadToolDependencies = ChatReadFileToolDependencies.live
    var fileSearchTracker: ChatSearchFilesTracker? = nil
    var fileSearchMaximumResultCharacters =
        ChatSearchFilesToolRegistry.defaultMaximumResultCharacters
    var fileSearchToolDependencies = ChatSearchFilesToolDependencies.live
    var fileWriteRootPath: String? = nil
    var fileWriteApprovalGranted = false
    var fileOperationRunID = UUID()
    var fileMutationState = FileMutationState.shared
    var fileWriteToolDependencies = ChatFileWriteToolDependencies.live
    var terminalApprovalGranted = false
    var terminalDefaultWorkingDirectory: String? = nil
    var terminalToolDependencies = ChatTerminalToolDependencies.live
    var imageModelSelection: ChatImageModelSelectionHandler? = nil
    var imageExecutionWillStart: (@MainActor @Sendable (String) -> Void)? = nil
    var computerAction: (@MainActor @Sendable (AmsiCommand) async throws -> String)? = nil
    /// Runs one command of the coding agent tool to its end. Chat shows the output in the agent terminal.
    var codingAgentRun: ChatTerminalToolDependencies.Run? = nil
    var workAction: (@MainActor @Sendable (ChatWorkRequest) async throws -> String)? = nil
}

struct ChatToolExecutionOutcome: Sendable {
    let content: String
    let attachments: [ChatImageAttachment]
}

enum ChatToolRoundGate {
    static let maximumRounds = 32
    static let finalAnswerPrompt = """
        The tool round limit for this request has been reached. Tools are no longer available. \
        Write your final answer to the user's original request using the evidence already collected. \
        Do not emit or attempt further tool calls. Clearly state any requested work or source reads \
        that remain incomplete; do not claim that missing work was done.
        """

    /// A task on Amsi's screen takes one round per look, so it gets more of them.
    static let maximumComputerRounds = 60

    static func advertisesTools(atRound round: Int, computer: Bool = false) -> Bool {
        round < (computer ? maximumComputerRounds : maximumRounds)
    }
}

enum ChatNativeToolConfiguration: Hashable {
    case webSearch
    case webRead
    case fileRead
    case fileWrite

    var displayName: String {
        switch self {
        case .webSearch:
            String(localized: "Web Search")
        case .webRead:
            String(localized: "Web Read")
        case .fileRead:
            String(localized: "File Read")
        case .fileWrite:
            String(localized: "File Write")
        }
    }

    var isConfigured: Bool {
        switch self {
        case .webSearch:
            ChatWebSearchToolRegistry.isConfigured()
        case .webRead:
            ChatWebReadToolRegistry.isConfigured()
        case .fileRead:
            FileReadAccessPolicy.isConfigured(
                rootPath: NativSettings.load().fileReadRootPath
            )
        case .fileWrite:
            FileWriteAccessPolicy.isConfigured(
                rootPath: NativSettings.load().fileWriteRootPath
            )
        }
    }

    var systemImage: String {
        switch self {
        case .webSearch:
            "globe"
        case .webRead:
            "doc.text.magnifyingglass"
        case .fileRead:
            "doc.text"
        case .fileWrite:
            "square.and.pencil"
        }
    }

    var toolNames: [String] {
        switch self {
        case .webSearch:
            [ChatWebSearchToolRegistry.toolName]
        case .webRead:
            [ChatWebReadToolRegistry.toolName]
        case .fileRead:
            ChatReadFileToolRegistry.toolNames
        case .fileWrite:
            ChatFileWriteToolRegistry.toolNames
        }
    }
}

struct ChatNativeToolDescriptor {
    let definition: MLXChatToolDefinition
    let displayDescription: String
    let configuration: ChatNativeToolConfiguration?
    var displayTitle: String? = nil
}

enum ChatToolRegistry {
    static func definitions(canEditImage: Bool) -> [MLXChatToolDefinition] {
        descriptors(canEditImage: canEditImage).map(\.definition)
    }

    static let alwaysOnToolNames: Set<String> = [ChatWorkToolRegistry.toolName]

    static func descriptors(canEditImage: Bool) -> [ChatNativeToolDescriptor] {
        var tools = ChatImageToolRegistry.definitions(canEdit: canEditImage).map {
            ChatNativeToolDescriptor(
                definition: $0,
                displayDescription: $0.function.name == ChatImageToolRegistry.editToolName
                    ? String(localized: "Edit an attached image by describing the changes.")
                    : String(localized: "Create an image from a written description."),
                configuration: nil
            )
        }
        tools += ChatGenerationToolRegistry.definitions().map {
            ChatNativeToolDescriptor(definition: $0, displayDescription: String(localized: "Create media in chat with a ready local model. External providers require confirmation."), configuration: nil)
        }
        tools += ChatModelLibraryToolRegistry.definitions().map {
            ChatNativeToolDescriptor(
                definition: $0,
                displayDescription: String(localized: "List the models downloaded on this device."),
                configuration: nil
            )
        }
        tools += ChatSwitchModelToolRegistry.definitions().map {
            ChatNativeToolDescriptor(
                definition: $0,
                displayDescription: String(localized: "Change which model this chat uses."),
                configuration: nil
            )
        }
        tools += ChatSystemMonitorToolRegistry.definitions().map {
            ChatNativeToolDescriptor(
                definition: $0,
                displayDescription: String(localized: "Check this device’s CPU, GPU, memory, and disk usage."),
                configuration: nil
            )
        }
        tools += ChatServerStatsToolRegistry.definitions().map {
            ChatNativeToolDescriptor(
                definition: $0,
                displayDescription: String(localized: "See the server’s speed, requests, and token usage."),
                configuration: nil
            )
        }
        tools.append(
            ChatNativeToolDescriptor(
                definition: ChatReadFileToolRegistry.definition,
                displayDescription: String(localized: "Read and search files in the folder you authorize."),
                configuration: .fileRead
            ))
        tools.append(
            ChatNativeToolDescriptor(
                definition: ChatSearchFilesToolRegistry.definition,
                displayDescription: String(localized: "Read and search files in the folder you authorize."),
                configuration: .fileRead
            ))
        tools += ChatFileWriteToolRegistry.definitions.map {
            ChatNativeToolDescriptor(
                definition: $0,
                displayDescription: String(localized: "Create and edit files in the folder you authorize."),
                configuration: .fileWrite
            )
        }
        tools.append(
            ChatNativeToolDescriptor(
                definition: ChatTerminalToolRegistry.definition,
                displayDescription:
                    String(localized: "Run approved shell commands locally on this Mac."),
                configuration: nil
            ))
        tools.append(ChatNativeToolDescriptor(
            definition: ChatCodingAgentTool.definition,
            displayDescription: String(localized: "Amsi instructs Claude Code or Codex and repeats until the build and tests pass."),
            configuration: nil,
            displayTitle: String(localized: "Coding agent")
        ))
        tools.append(ChatNativeToolDescriptor(
            definition: PublicSourceTool.definition,
            displayDescription: "Zoek lokaal in openbare bronnen over vastgoed en inkoop. Alleen de vaste bronnen worden online bijgewerkt. " + PublicSourceTool.help,
            configuration: nil,
            displayTitle: PublicSourceTool.title
        ))
        tools.append(
            ChatNativeToolDescriptor(
                definition: ChatWebSearchToolRegistry.definition,
                displayDescription: String(localized: "Search the web for current information and sources."),
                configuration: .webSearch
            ))
        tools.append(
            ChatNativeToolDescriptor(
                definition: ChatWebReadToolRegistry.definition,
                displayDescription: String(localized: "Read and find relevant information on public web pages."),
                configuration: .webRead
            ))
        tools.append(ChatNativeToolDescriptor(
            definition: ChatWorkToolRegistry.definition,
            displayDescription: String(localized: "Work on documents, code, websites, and shared terminals beside chat."),
            configuration: nil
        ))
        tools.append(ChatNativeToolDescriptor(
            definition: ComputerChatTool.definition,
            displayDescription: String(localized: "Amsi operates apps on its own screen while you keep working."),
            configuration: nil
        ))
        return tools
    }
}

enum ChatUnknownToolError: LocalizedError {
    case unknownTool(String)

    static let recoveryHint = """
        A tool call was rejected because its name was not registered. That call performed no action. \
        Choose a tool from the current tool list using its exact name and schema. \
        For work-pane documents, when chat_work is available, call chat_work with action="read", \
        then chat_work with action="update" using the returned id and revision as expected_revision. \
        read and update are action values, not tool names. Do not retry the rejected tool name.
        """

    var errorDescription: String? {
        switch self {
        case .unknownTool(let name):
            return "Unknown tool: \(name)"
        }
    }
}

private struct ChatUnknownToolResultPayload: Codable {
    let ok: Bool
    let error: String?
    var errorCode: String?
    var recoveryHint: String?

    enum CodingKeys: String, CodingKey {
        case ok, error
        case errorCode = "error_code"
        case recoveryHint = "recovery_hint"
    }
}

enum ChatToolDispatcher {
    private typealias Handler =
        @Sendable (
            MLXChatToolCall,
            ChatToolExecutionContext
        ) async throws -> ChatToolExecutionOutcome
    private typealias FailureHandler = @Sendable (String, Error) -> String

    private static let handlers: [String: Handler] = [
        ChatGenerationToolRegistry.music: { call, context in
            let content = try await ChatGenerationToolExecutor().execute(call: call, connection: context.generationConnection, connectionIdentity: context.generationConnectionIdentity, intentID: context.generationIntentID, chat: context.mediaRun)
            return ChatToolExecutionOutcome(content: content, attachments: [])
        },
        ChatGenerationToolRegistry.video: { call, context in
            let content = try await ChatGenerationToolExecutor().execute(call: call, connection: context.generationConnection, connectionIdentity: context.generationConnectionIdentity, intentID: context.generationIntentID, chat: context.mediaRun)
            return ChatToolExecutionOutcome(content: content, attachments: [])
        },
        ChatCodingAgentTool.toolName: { call, context in
            let content = try await ChatCodingAgentTool.execute(call: call, run: context.codingAgentRun ?? { try await TerminalProcessRunner().run($0) })
            return ChatToolExecutionOutcome(content: content, attachments: [])
        },
        ComputerChatTool.name: { call, context in
            guard let run = context.computerAction else { throw ComputerActionError.unavailable }
            let content = try await run(ComputerChatTool.decode(call))
            return ChatToolExecutionOutcome(content: content, attachments: [])
        },
        ChatWorkToolRegistry.toolName: { call, context in
            try await executeWorkTool(call: call, context: context)
        },
        ChatImageToolRegistry.generateToolName: { call, context in
            try await executeImageTool(call: call, context: context)
        },
        ChatImageToolRegistry.editToolName: { call, context in
            try await executeImageTool(call: call, context: context)
        },
        ChatSystemMonitorToolRegistry.toolName: { call, context in
            try await executeSystemMonitorTool(call: call, context: context)
        },
        ChatModelLibraryToolRegistry.toolName: { call, context in
            try await executeModelLibraryTool(call: call, context: context)
        },
        ChatServerStatsToolRegistry.toolName: { call, context in
            try await executeServerStatsTool(call: call, context: context)
        },
        PublicSourceTool.name: { call, context in
            let request = try PublicSourceTool.Request(arguments: call.function?.arguments ?? "")
            let content = try await request.execute(
                runID: context.sourceSearchRunID ?? context.fileOperationRunID,
                maximumBytes: context.browsingMaximumResultBytes, search: context.sourceSearch)
            return ChatToolExecutionOutcome(content: content, attachments: [])
        },
        ChatWebSearchToolRegistry.toolName: { call, context in
            try await executeWebSearchTool(call: call, context: context)
        },
        ChatWebReadToolRegistry.toolName: { call, context in
            try await executeWebReadTool(call: call, context: context)
        },
        ChatReadFileToolRegistry.toolName: { call, context in
            try await executeReadFileTool(call: call, context: context)
        },
        ChatSearchFilesToolRegistry.toolName: { call, context in
            try await executeSearchFilesTool(call: call, context: context)
        },
        ChatFileWriteToolRegistry.writeToolName: { call, context in
            try await executeFileWriteTool(call: call, context: context)
        },
        ChatFileWriteToolRegistry.patchToolName: { call, context in
            try await executeFileWriteTool(call: call, context: context)
        },
        ChatTerminalToolRegistry.toolName: { call, context in
            try await executeTerminalTool(call: call, context: context)
        },
    ]

    private static let failureHandlers: [String: FailureHandler] = [
        ComputerChatTool.name: { _, error in
            unknownToolFailurePayload(error: error)
        },
        ChatWorkToolRegistry.toolName: { _, error in
            ChatWorkToolRegistry.failurePayload(error: error)
        },
        ChatImageToolRegistry.generateToolName: { name, error in
            failurePayloadForImageTool(name: name, error: error)
        },
        ChatImageToolRegistry.editToolName: { name, error in
            failurePayloadForImageTool(name: name, error: error)
        },
        ChatSystemMonitorToolRegistry.toolName: { name, error in
            ChatSystemMonitorToolExecutor().failurePayload(operation: name, error: error)
        },
        ChatModelLibraryToolRegistry.toolName: { name, error in
            ChatModelLibraryToolExecutor().failurePayload(operation: name, error: error)
        },
        ChatServerStatsToolRegistry.toolName: { name, error in
            ChatServerStatsToolExecutor().failurePayload(operation: name, error: error)
        },
        ChatSwitchModelToolRegistry.toolName: { name, error in
            ChatSwitchModelToolExecutor().failurePayload(operation: name, error: error)
        },
        PublicSourceTool.name: { _, error in
            let message = (error as? StudioProblem)?.message ?? "Openbare bronnen doorzoeken is niet gelukt."
            return (try? encodedPayload(ChatUnknownToolResultPayload(ok: false, error: message)))
                ?? #"{"ok":false,"error":"Bronnen doorzoeken mislukt."}"#
        },
        ChatWebSearchToolRegistry.toolName: { _, error in
            ChatWebSearchToolExecutor().failurePayload(error: error)
        },
        ChatWebReadToolRegistry.toolName: { _, error in
            ChatWebReadToolExecutor().failurePayload(error: error)
        },
        ChatReadFileToolRegistry.toolName: { _, error in
            ChatReadFileToolExecutor().failurePayload(error: error)
        },
        ChatSearchFilesToolRegistry.toolName: { _, error in
            ChatSearchFilesToolExecutor().failurePayload(error: error)
        },
        ChatFileWriteToolRegistry.writeToolName: { _, error in
            ChatFileWriteToolExecutor().failurePayload(error: error)
        },
        ChatFileWriteToolRegistry.patchToolName: { _, error in
            ChatFileWriteToolExecutor().failurePayload(error: error)
        },
        ChatTerminalToolRegistry.toolName: { _, error in
            ChatTerminalToolExecutor().failurePayload(error: error)
        },
    ]

    static func execute(
        call: MLXChatToolCall,
        context: ChatToolExecutionContext
    ) async throws -> ChatToolExecutionOutcome {
        if let outcome = try await ChatKnowledgeTools.execute(call, context: context) { return outcome }
        guard let name = call.function?.name, let handler = handlers[name] else {
            throw ChatUnknownToolError.unknownTool(call.function?.name ?? "unknown")
        }
        return try await handler(call, context)
    }

    static func failurePayload(toolName: String?, error: Error) -> String {
        if let payload = ChatKnowledgeTools.failurePayload(toolName: toolName, error: error) { return payload }
        guard let toolName, let handler = failureHandlers[toolName] else {
            return unknownToolFailurePayload(error: error)
        }
        return handler(toolName, error)
    }

    private static func unknownToolFailurePayload(error: Error) -> String {
        var payload = ChatUnknownToolResultPayload(ok: false, error: error.localizedDescription)
        if error is ChatUnknownToolError {
            payload.errorCode = "unknown_tool"
            payload.recoveryHint = ChatUnknownToolError.recoveryHint
        }
        return (try? encodedPayload(payload)) ?? #"{"ok":false,"error":"Unknown tool."}"#
    }

    static func isUnknownToolFailure(_ message: ChatTranscriptMessage) -> Bool {
        guard message.role == .tool, message.toolStatus == .failed,
              let payload = try? JSONDecoder().decode(ChatUnknownToolResultPayload.self, from: Data(message.content.utf8)),
              !payload.ok else { return false }
        if payload.errorCode == "unknown_tool" { return true }
        guard let name = message.toolName else { return false }
        return payload.error == ChatUnknownToolError.unknownTool(name).localizedDescription
    }

    private static func encodedPayload(_ payload: ChatUnknownToolResultPayload) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(payload), as: UTF8.self)
    }

    private static func executeImageTool(
        call: MLXChatToolCall,
        context: ChatToolExecutionContext
    ) async throws -> ChatToolExecutionOutcome {
        let imageRequest = try ChatImageToolRequest(
            call: call,
            hasImageReference: !context.imageReferences.isEmpty
        )
        let availableModels = try await context.imageToolDependencies.discoverModels(
            imageRequest.operation,
            context.modelSearchPath,
            context.additionalModelSearchPaths,
            context.huggingFaceToken,
            context.imageGenerationModelID
        )
        let imageModelID: String
        switch ChatImageModelSelection.resolve(
            operation: imageRequest.operation,
            selectedModelID: context.imageGenerationModelID,
            availableModels: availableModels
        ) {
        case .selected(let model):
            imageModelID = model.modelID
        case .selectionRequired(let selectionRequest):
            guard let requestSelection = context.imageModelSelection else {
                throw selectionRequest.models.isEmpty
                    ? ChatImageToolError.noCompatibleModels(imageRequest.operation)
                    : ChatImageToolError.modelSelectionUnavailable(imageRequest.operation)
            }
            let selectedModelID = try await requestSelection(selectionRequest)
            guard
                let selectedModel = ChatImageModelSelection.selectedModel(
                    withID: selectedModelID,
                    from: selectionRequest
                )
            else {
                throw ChatImageToolError.modelSelectionUnavailable(imageRequest.operation)
            }
            imageModelID = selectedModel.modelID
        }
        await context.imageExecutionWillStart?(imageModelID)
        let result = try await context.imageToolDependencies.execute(
            imageRequest,
            imageModelID,
            context.baseURL,
            context.apiKey,
            context.imageReferences
        )
        return ChatToolExecutionOutcome(
            content: result.content,
            attachments: result.attachments
        )
    }

    private static func executeSystemMonitorTool(
        call: MLXChatToolCall,
        context: ChatToolExecutionContext
    ) async throws -> ChatToolExecutionOutcome {
        let content = try await ChatSystemMonitorToolExecutor().execute(call: call)
        return ChatToolExecutionOutcome(content: content, attachments: [])
    }

    private static func executeModelLibraryTool(
        call: MLXChatToolCall,
        context: ChatToolExecutionContext
    ) async throws -> ChatToolExecutionOutcome {
        let content = try await ChatModelLibraryToolExecutor().execute(call: call, context: context)
        return ChatToolExecutionOutcome(content: content, attachments: [])
    }

    private static func executeServerStatsTool(
        call: MLXChatToolCall,
        context: ChatToolExecutionContext
    ) async throws -> ChatToolExecutionOutcome {
        let content = try ChatServerStatsToolExecutor().execute(call: call, context: context)
        return ChatToolExecutionOutcome(content: content, attachments: [])
    }

    private static func executeWebSearchTool(
        call: MLXChatToolCall,
        context: ChatToolExecutionContext
    ) async throws -> ChatToolExecutionOutcome {
        let content = try await ChatWebSearchToolExecutor().execute(call: call)
        return ChatToolExecutionOutcome(content: ChatBrowsingBudget.bound(content, maximumBytes: context.browsingMaximumResultBytes), attachments: [])
    }

    private static func executeWebReadTool(
        call: MLXChatToolCall,
        context: ChatToolExecutionContext
    ) async throws -> ChatToolExecutionOutcome {
        let content = try await ChatWebReadToolExecutor().execute(call: call)
        return ChatToolExecutionOutcome(content: ChatBrowsingBudget.bound(content, maximumBytes: context.browsingMaximumResultBytes), attachments: [])
    }

    private static func executeReadFileTool(
        call: MLXChatToolCall,
        context: ChatToolExecutionContext
    ) async throws -> ChatToolExecutionOutcome {
        let content = try await ChatReadFileToolExecutor().execute(
            call: call,
            context: context
        )
        return ChatToolExecutionOutcome(content: content, attachments: [])
    }

    private static func executeSearchFilesTool(
        call: MLXChatToolCall,
        context: ChatToolExecutionContext
    ) async throws -> ChatToolExecutionOutcome {
        let content = try await ChatSearchFilesToolExecutor().execute(
            call: call,
            context: context
        )
        return ChatToolExecutionOutcome(content: content, attachments: [])
    }

    private static func executeFileWriteTool(
        call: MLXChatToolCall,
        context: ChatToolExecutionContext
    ) async throws -> ChatToolExecutionOutcome {
        let content = try await ChatFileWriteToolExecutor().execute(call: call, context: context)
        return ChatToolExecutionOutcome(content: content, attachments: [])
    }

    private static func executeTerminalTool(
        call: MLXChatToolCall,
        context: ChatToolExecutionContext
    ) async throws -> ChatToolExecutionOutcome {
        let content = try await ChatTerminalToolExecutor(
            dependencies: context.terminalToolDependencies
        ).execute(call: call, context: context)
        return ChatToolExecutionOutcome(content: content, attachments: [])
    }

    private static func executeWorkTool(
        call: MLXChatToolCall,
        context: ChatToolExecutionContext
    ) async throws -> ChatToolExecutionOutcome {
        guard let action = context.workAction else { throw ChatWorkError.unavailable }
        let request = try ChatWorkRequest.decode(call)
        try Task.checkCancellation()
        let content = try await action(request)
        let bounded = request.action.isBrowserAction || (request.action == .open && (request.url != nil || request.elementID != nil))
            ? ChatBrowsingBudget.bound(content, maximumBytes: context.browsingMaximumResultBytes,
                                       prioritizeText: [.open, .navigate, .search, .back, .forward].contains(request.action)) : content
        return ChatToolExecutionOutcome(content: bounded, attachments: [])
    }

    private static func failurePayloadForImageTool(name: String, error: Error) -> String {
        ChatImageToolExecutor().failurePayload(operation: name, error: error)
    }
}

enum ChatPendingDecisionScope {
    static func soleID<Decision>(
        in pending: [UUID: Decision],
        matching sessionID: UUID?,
        session: (Decision) -> UUID?
    ) -> UUID? {
        guard let sessionID else { return nil }
        let scoped = pending.filter { session($0.value) == sessionID }
        return scoped.count == 1 ? scoped.keys.first : nil
    }
}

@MainActor
final class ChatToolConsentGate {
    private var pending: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var sessions: [UUID: UUID] = [:]

    var pendingCount: Int {
        pending.count
    }

    var pendingSessions: [UUID: UUID] {
        sessions.filter { pending[$0.key] != nil }
    }

    func authorize(
        _ operation: ChatToolOperation, mode: ChatAccessMode, id: UUID, sessionID: UUID,
        onAwaiting: () -> Void
    ) async -> ChatToolConsentOutcome {
        guard !Task.isCancelled else { return .cancelled }
        guard mode.requiresApproval(for: operation) else { return .approved }
        onAwaiting()
        let approved = await awaitDecision(for: id, inSession: sessionID)
        return ChatToolConsentRouter.outcome(approved: approved, isCancelled: Task.isCancelled)
    }

    func confirm(_ id: UUID) {
        resolve(id, approved: true)
    }

    func deny(_ id: UUID) {
        resolve(id, approved: false)
    }

    private func resolve(_ id: UUID, approved: Bool) {
        sessions.removeValue(forKey: id)
        pending.removeValue(forKey: id)?.resume(returning: approved)
    }

    func awaitDecision(for id: UUID, inSession sessionID: UUID? = nil) async -> Bool {
        let denyRequest: @MainActor @Sendable () -> Void = { [weak self] in
            self?.deny(id)
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                pending[id] = continuation
                if let sessionID {
                    sessions[id] = sessionID
                }
                if Task.isCancelled {
                    resolve(id, approved: false)
                }
            }
        } onCancel: {
            Task { @MainActor in
                denyRequest()
            }
        }
    }
}

/// Access modes change consent only; executor safety checks remain mandatory.
enum ChatAccessMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case standard
    case medium
    case fullAccess

    var id: Self { self }
    var title: String {
        switch self {
        case .standard: String(localized: "Standard")
        case .medium: String(localized: "Medium")
        case .fullAccess: String(localized: "Full access")
        }
    }

    func requiresApproval(for operation: ChatToolOperation) -> Bool {
        switch operation {
        case .routine: false
        case .workPane: self == .standard
        case .sensitive: self != .fullAccess
        case .command: true
        case .external: false
        }
    }

}

/// Classifies effects independently of the selected approval mode.
enum ChatToolOperation: CaseIterable, Sendable {
    case routine, workPane, sensitive, command, external

    static func classify(
        toolName: String?, customKind: CustomToolKind?, workAction: ChatWorkRequest.Action?,
        isMCP: Bool, usesNativeFilesystem: Bool, protectedWrite: Bool
    ) -> Self {
        if toolName == ComputerChatTool.name || toolName == StudioToolSchema.make || toolName == "studio_ticket" {
            return .sensitive
        }
        if let customKind {
            switch customKind {
            case .script: return .command
            case .endpoint: return .external
            }
        }
        if isMCP {
            return usesNativeFilesystem ? (protectedWrite ? .sensitive : .routine) : .external
        }
        // Only fixed-source updates use the network. The actual query runs on this Mac.
        if toolName == PublicSourceTool.name { return .routine }
        if toolName == ChatTerminalToolRegistry.toolName || toolName == ChatCodingAgentTool.toolName { return .command }
        if toolName == ChatWorkToolRegistry.toolName {
            guard let workAction else { return .sensitive }
            return work(workAction)
        }
        if protectedWrite || toolName == ChatSwitchModelToolRegistry.toolName { return .sensitive }
        return .routine
    }

    static func work(_ action: ChatWorkRequest.Action) -> Self {
        // Exhaustive so every new work action requires an explicit policy decision.
        switch action {
        case .run: .command
        case .click, .type, .upload: .sensitive
        case .list, .attachments, .read, .create, .update, .open, .search, .inspect,
             .navigate, .back, .forward, .reload, .interrupt: .workPane
        }
    }
}

enum ChatToolConsentOutcome: Equatable {
    case cancelled
    case declined
    case approved
}

enum ChatToolConsentRouter {
    static func outcome(approved: Bool, isCancelled: Bool) -> ChatToolConsentOutcome {
        if isCancelled {
            return .cancelled
        }
        return approved ? .approved : .declined
    }
}

enum ChatToolPresentation {
    static func title(toolName: String?, status: ChatTranscriptMessage.ToolStatus?) -> String {
        switch toolName {
        case ChatGenerationToolRegistry.music:
            return status == .succeeded ? String(localized: "Music generated") : String(localized: "Generate music")
        case ChatGenerationToolRegistry.video:
            return status == .succeeded ? String(localized: "Video generated") : String(localized: "Generate video")
        case ChatImageToolRegistry.generateToolName:
            return imageTitle(isEdit: false, status: status)
        case ChatImageToolRegistry.editToolName:
            return imageTitle(isEdit: true, status: status)
        case ChatSystemMonitorToolRegistry.toolName:
            return systemMonitorTitle(status: status)
        case ChatModelLibraryToolRegistry.toolName:
            return modelLibraryTitle(status: status)
        case ChatServerStatsToolRegistry.toolName:
            return serverStatsTitle(status: status)
        case ChatSwitchModelToolRegistry.toolName:
            return switchModelTitle(status: status)
        case ComputerChatTool.name:
            return String(localized: "Computer Use")
        case ChatWorkToolRegistry.toolName:
            return String(localized: "Work pane")
        case PublicSourceTool.name:
            switch status {
            case .running: return "Openbare bronnen doorzoeken…"
            case .succeeded: return "Openbare bronnen doorzocht"
            case .failed: return "Zoeken in openbare bronnen mislukt"
            case .cancelled: return "Bronnen zoeken geannuleerd"
            default: return PublicSourceTool.title
            }
        case ChatWebSearchToolRegistry.toolName:
            return webSearchTitle(status: status)
        case ChatWebReadToolRegistry.toolName:
            return webReadTitle(status: status)
        case ChatReadFileToolRegistry.toolName:
            return readFileTitle(status: status)
        case ChatSearchFilesToolRegistry.toolName:
            return searchFilesTitle(status: status)
        case ChatFileWriteToolRegistry.writeToolName:
            return fileWriteTitle(isPatch: false, status: status)
        case ChatFileWriteToolRegistry.patchToolName:
            return fileWriteTitle(isPatch: true, status: status)
        case ChatTerminalToolRegistry.toolName:
            return terminalTitle(status: status)
        default:
            return genericTitle(toolName: toolName, status: status)
        }
    }

    static func symbolName(toolName: String?, status: ChatTranscriptMessage.ToolStatus?) -> String {
        switch status {
        case .preparing:
            return "magnifyingglass"
        case .awaitingImageModelSelection:
            return "photo.badge.checkmark"
        case .failed:
            return "exclamationmark.triangle.fill"
        case .cancelled, .declined:
            return "xmark.circle"
        case .awaitingConsent:
            return "questionmark.circle"
        case .succeeded, .running, nil:
            switch toolName {
            case ChatImageToolRegistry.generateToolName,
                ChatImageToolRegistry.editToolName:
                return "photo"
            case ChatSystemMonitorToolRegistry.toolName:
                return "cpu"
            case ChatModelLibraryToolRegistry.toolName:
                return "shippingbox"
            case ChatServerStatsToolRegistry.toolName:
                return "chart.line.uptrend.xyaxis"
            case ChatSwitchModelToolRegistry.toolName:
                return "arrow.triangle.2.circlepath"
            case ComputerChatTool.name:
                return "cursorarrow.rays"
            case ChatWorkToolRegistry.toolName:
                return "sidebar.right"
            case PublicSourceTool.name:
                return "books.vertical"
            case ChatWebSearchToolRegistry.toolName:
                return "globe"
            case ChatWebReadToolRegistry.toolName:
                return "doc.text.magnifyingglass"
            case ChatReadFileToolRegistry.toolName:
                return "doc.text"
            case ChatSearchFilesToolRegistry.toolName:
                return "doc.text.magnifyingglass"
            case ChatFileWriteToolRegistry.writeToolName,
                ChatFileWriteToolRegistry.patchToolName:
                return "square.and.pencil"
            case ChatTerminalToolRegistry.toolName:
                return "terminal"
            default:
                return "wrench.and.screwdriver"
            }
        }
    }

    private static func imageTitle(isEdit: Bool, status: ChatTranscriptMessage.ToolStatus?)
        -> String
    {
        switch status {
        case .preparing:
            return String(localized: "Checking image model…")
        case .awaitingImageModelSelection:
            return String(localized: "Choose image model")
        case .running:
            return isEdit ? String(localized: "Editing image…") : String(localized: "Generating image…")
        case .succeeded:
            return isEdit ? String(localized: "Edited image") : String(localized: "Generated image")
        case .failed, .cancelled, .awaitingConsent, .declined:
            return isEdit ? String(localized: "Image edit") : String(localized: "Image generation")
        case nil:
            return String(localized: "Image tool")
        }
    }

    private static func systemMonitorTitle(status: ChatTranscriptMessage.ToolStatus?) -> String {
        switch status {
        case .preparing, .running:
            return String(localized: "Checking system stats…")
        case .succeeded:
            return String(localized: "Checked system stats")
        case .failed, .cancelled, .awaitingConsent, .awaitingImageModelSelection, .declined:
            return String(localized: "System stats")
        case nil:
            return String(localized: "System tool")
        }
    }

    private static func modelLibraryTitle(status: ChatTranscriptMessage.ToolStatus?) -> String {
        switch status {
        case .preparing, .running:
            return String(localized: "Listing downloaded models…")
        case .succeeded:
            return String(localized: "Listed downloaded models")
        case .failed, .cancelled, .awaitingConsent, .awaitingImageModelSelection, .declined:
            return String(localized: "Model library")
        case nil:
            return String(localized: "Model library tool")
        }
    }

    private static func serverStatsTitle(status: ChatTranscriptMessage.ToolStatus?) -> String {
        switch status {
        case .preparing, .running:
            return String(localized: "Checking server stats…")
        case .succeeded:
            return String(localized: "Checked server stats")
        case .failed, .cancelled, .awaitingConsent, .awaitingImageModelSelection, .declined:
            return String(localized: "Server stats")
        case nil:
            return String(localized: "Server stats tool")
        }
    }

    private static func switchModelTitle(status: ChatTranscriptMessage.ToolStatus?) -> String {
        switch status {
        case .awaitingConsent:
            return String(localized: "Switch model?")
        case .awaitingImageModelSelection:
            return String(localized: "Model switch")
        case .preparing, .running:
            return String(localized: "Switching model…")
        case .succeeded:
            return String(localized: "Switched model")
        case .declined:
            return String(localized: "Model switch declined")
        case .failed, .cancelled:
            return String(localized: "Model switch")
        case nil:
            return String(localized: "Model switch tool")
        }
    }

    private static func webSearchTitle(status: ChatTranscriptMessage.ToolStatus?) -> String {
        switch status {
        case .preparing, .running:
            return String(localized: "Searching the web…")
        case .succeeded:
            return String(localized: "Searched the web")
        case .failed, .cancelled, .awaitingConsent, .awaitingImageModelSelection, .declined:
            return String(localized: "Web search")
        case nil:
            return String(localized: "Web search")
        }
    }

    private static func webReadTitle(status: ChatTranscriptMessage.ToolStatus?) -> String {
        switch status {
        case .preparing, .running:
            return String(localized: "Reading web pages…")
        case .succeeded:
            return String(localized: "Read web pages")
        case .failed, .cancelled, .awaitingConsent, .awaitingImageModelSelection, .declined:
            return String(localized: "Web read")
        case nil:
            return String(localized: "Web read")
        }
    }

    private static func readFileTitle(status: ChatTranscriptMessage.ToolStatus?) -> String {
        switch status {
        case .preparing, .running:
            return String(localized: "Reading file…")
        case .succeeded:
            return String(localized: "Read file")
        case .failed, .cancelled, .awaitingConsent, .awaitingImageModelSelection, .declined:
            return String(localized: "File read")
        case nil:
            return String(localized: "File read")
        }
    }

    private static func searchFilesTitle(status: ChatTranscriptMessage.ToolStatus?) -> String {
        switch status {
        case .preparing, .running:
            return String(localized: "Searching files…")
        case .succeeded:
            return String(localized: "Searched files")
        case .failed, .cancelled, .awaitingConsent, .awaitingImageModelSelection, .declined:
            return String(localized: "File search")
        case nil:
            return String(localized: "File search")
        }
    }

    private static func fileWriteTitle(
        isPatch: Bool,
        status: ChatTranscriptMessage.ToolStatus?
    ) -> String {
        switch status {
        case .awaitingConsent:
            return isPatch ? String(localized: "Patch protected file?") : String(localized: "Write protected file?")
        case .preparing, .running:
            return isPatch ? String(localized: "Patching files…") : String(localized: "Writing file…")
        case .succeeded:
            return isPatch ? String(localized: "Patched files") : String(localized: "Wrote file")
        case .declined:
            return isPatch ? String(localized: "Patch declined") : String(localized: "File write declined")
        case .failed, .cancelled, .awaitingImageModelSelection:
            return isPatch ? String(localized: "File patch") : String(localized: "File write")
        case nil:
            return isPatch ? String(localized: "File patch") : String(localized: "File write")
        }
    }

    private static func terminalTitle(status: ChatTranscriptMessage.ToolStatus?) -> String {
        switch status {
        case .awaitingConsent:
            return String(localized: "Run terminal command?")
        case .preparing, .running:
            return String(localized: "Running terminal command…")
        case .succeeded:
            return String(localized: "Ran terminal command")
        case .declined:
            return String(localized: "Terminal command declined")
        case .failed, .cancelled, .awaitingImageModelSelection:
            return String(localized: "Terminal command")
        case nil:
            return String(localized: "Terminal")
        }
    }

    private static func genericTitle(toolName: String?, status: ChatTranscriptMessage.ToolStatus?)
        -> String
    {
        let name = toolName ?? "tool"
        switch status {
        case .preparing, .running:
            return String(localized: "Running \(name)…")
        case .succeeded:
            return String(localized: "Ran \(name)")
        case .failed, .cancelled, .awaitingConsent, .awaitingImageModelSelection, .declined, nil:
            return name
        }
    }
}
