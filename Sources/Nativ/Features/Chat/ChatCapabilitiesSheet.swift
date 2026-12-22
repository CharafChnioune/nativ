import SwiftUI

private enum GlobalChatCapabilityKind: Int, CaseIterable {
    case connection
    case skill
    case tool

    var title: String {
        switch self {
        case .connection: String(localized: "MCPs")
        case .skill: String(localized: "Skills")
        case .tool: String(localized: "Tools")
        }
    }
}

private enum GlobalChatCapabilityTarget: Hashable {
    case nativeTools([String])
    case customTool(String)
    case skill(UUID)
    case mcpServer(UUID)
    case group(String)

    var keys: [String] {
        switch self {
        case .nativeTools(let names): names.map(ChatToolSelection.tool)
        case .customTool(let name): [ChatToolSelection.tool(name)]
        case .skill(let id): [ChatToolSelection.skill(id)]
        case .mcpServer(let id): [ChatToolSelection.server(id)]
        case .group(let key): [key]
        }
    }
}

private struct GlobalChatCapabilityItem: Identifiable {
    let id: String
    let target: GlobalChatCapabilityTarget
    let title: String
    let detail: String
    let kind: GlobalChatCapabilityKind
    let systemImage: String
    let isAvailable: Bool
    let setupSection: ExtensionsHubView.HubSection?
}

struct ChatCapabilitiesSheet: View {
    var model: NativModel
    @ObservedObject var chat: ChatViewModel
    @State private var thisChat = true
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openExtensionsHubSection) private var openExtensionsHubSection
    @State private var query = ""

    private var filteredItems: [GlobalChatCapabilityItem] {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else { return allItems }
        return allItems.filter {
            $0.title.localizedCaseInsensitiveContains(trimmedQuery)
                || $0.detail.localizedCaseInsensitiveContains(trimmedQuery)
        }
    }

    private var allItems: [GlobalChatCapabilityItem] {
        var items = nativeToolItems
        if thisChat {
            items += [
                .init(id: "knowledge", target: .group("knowledge"), title: String(localized: "Knowledge libraries"),
                      detail: String(localized: "Search linked libraries and attachments"), kind: .tool,
                      systemImage: "books.vertical", isAvailable: true, setupSection: nil),
                .init(id: "studio", target: .group("studio"), title: "Studio",
                      detail: String(localized: "Tools from Studio"), kind: .tool,
                      systemImage: "wrench.and.screwdriver", isAvailable: true, setupSection: nil)
            ]
        }
        items += model.settings.customTools.map { tool in
            GlobalChatCapabilityItem(
                id: "custom-tool-\(tool.id.uuidString)",
                target: .customTool(tool.toolName),
                title: tool.name,
                detail: String(localized: "Tool · Custom"),
                kind: .tool,
                systemImage: tool.kind == .script
                    ? "terminal"
                    : "point.3.connected.trianglepath.dotted",
                isAvailable: true,
                setupSection: nil
            )
        }
        items += model.settings.skills.map { skill in
            GlobalChatCapabilityItem(
                id: "skill-\(skill.id.uuidString)",
                target: .skill(skill.id),
                title: skill.name.isEmpty ? String(localized: "Untitled skill") : skill.name.uiLocalized,
                detail: String(localized: "Skill"),
                kind: .skill,
                systemImage: "sparkles",
                isAvailable: true,
                setupSection: nil
            )
        }
        items += model.settings.mcpServers
            .filter { !$0.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { server in
                let entry = MCPServerCatalog.bundled.entry(matching: server)
                let requiredEnvironment = entry?.requiredEnvironment ?? []
                let hasRequiredEnvironment = requiredEnvironment.allSatisfy {
                    server.environment[$0]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        == false
                }
                return GlobalChatCapabilityItem(
                    id: "mcp-\(server.id.uuidString)",
                    target: .mcpServer(server.id),
                    title: server.name.isEmpty ? String(localized: "Untitled server") : server.name,
                    detail: String(localized: "MCP connection"),
                    kind: .connection,
                    systemImage: entry?.symbol ?? "server.rack",
                    isAvailable: hasRequiredEnvironment,
                    setupSection: hasRequiredEnvironment ? nil : .mcp
                )
            }

        return items.sorted {
            if $0.kind.rawValue == $1.kind.rawValue {
                return $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
            return $0.kind.rawValue < $1.kind.rawValue
        }
    }

    private var nativeToolItems: [GlobalChatCapabilityItem] {
        var seenConfigurations = Set<ChatNativeToolConfiguration>()
        return ChatToolRegistry.descriptors(canEditImage: false).compactMap { descriptor in
            let toolName = descriptor.definition.function.name
            guard thisChat || !ChatToolRegistry.alwaysOnToolNames.contains(toolName) else { return nil }
            let configuration = descriptor.configuration
            if let configuration,
                configuration.toolNames.count > 1,
                !seenConfigurations.insert(configuration).inserted
            {
                return nil
            }
            let toolNames = configuration?.toolNames ?? [toolName]
            return GlobalChatCapabilityItem(
                id: "native-tool-\(toolName)",
                target: .nativeTools(toolNames),
                title: toolName == ChatWorkToolRegistry.toolName ? String(localized: "Work pane") :
                    descriptor.displayTitle ?? configuration?.displayName ?? humanized(toolName).uiLocalized,
                detail: String(localized: "Tool · Built-in"),
                kind: .tool,
                systemImage: configuration?.systemImage ?? "wrench.and.screwdriver",
                isAvailable: configuration?.isConfigured ?? true,
                setupSection: configuration?.isConfigured == false ? .tools : nil
            )
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Sources and tools")
                    .legacyTextStyle(.sheetTitle)
                Spacer()
                Picker("Scope", selection: $thisChat) {
                    Text("This chat").tag(true)
                    Text("All chats").tag(false)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 210)
                NativHoverCloseButton { dismiss() }
            }

            if thisChat {
                HStack {
                    Text(chat.canChooseChatTools
                        ? String(localized: "Only what is switched on goes with your next message.")
                        : String(localized: "Wait until the chat has finished."))
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("All Off") { chat.setChatTools(.init(defaultOn: false)) }
                    Button("Reset") { chat.setChatTools(.init()) }
                }.disabled(!chat.canChooseChatTools)
            } else {
                Text("These settings apply to every chat.").foregroundStyle(.secondary)
            }

            TextField("Search directory", text: $query)
                .textFieldStyle(.roundedBorder)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    if filteredItems.isEmpty {
                        Text(
                            query.isEmpty
                                ? "No capabilities are available." : "No matching capabilities."
                        )
                        .legacyTextStyle(.supporting)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 44)
                    } else {
                        ForEach(GlobalChatCapabilityKind.allCases, id: \.rawValue) { kind in
                            capabilitySection(kind)
                        }
                    }
                }
                .padding(.trailing, 12)
            }
            .scrollIndicators(.hidden)
        }
        .padding(20)
        .frame(width: 564, height: 560)
    }

    @ViewBuilder
    private func capabilitySection(_ kind: GlobalChatCapabilityKind) -> some View {
        let sectionItems = filteredItems.filter { $0.kind == kind }
        if !sectionItems.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(kind.title.uppercased())
                    .legacyTextStyle(.badge)
                    .foregroundStyle(.secondary)

                VStack(spacing: 0) {
                    ForEach(Array(sectionItems.enumerated()), id: \.element.id) { index, item in
                        if index > 0 { Divider() }
                        capabilityRow(item)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func capabilityRow(_ item: GlobalChatCapabilityItem) -> some View {
        if thisChat && item.isAvailable {
            let enabled = isEnabled(item)
            let selected = enabled && item.target.keys.allSatisfy { chat.chatTools[$0] }
            HStack(spacing: 8) {
                capabilityRowContent(item)
                if !enabled {
                    Button("Off for all chats") { thisChat = false }.buttonStyle(.link)
                } else {
                    Toggle(item.title, isOn: Binding(get: { selected }, set: { value in
                        var choice = chat.chatTools
                        for key in item.target.keys { choice[key] = value }
                        chat.setChatTools(choice)
                    })).labelsHidden().toggleStyle(.switch).controlSize(.small)
                        .disabled(!chat.canChooseChatTools)
                }
            }
            if selected, case .mcpServer(let id) = item.target {
                let tools = chat.mcpHost?.tools(forServer: id) ?? []
                if !tools.isEmpty {
                    DisclosureGroup("\(tools.filter { !chat.chatTools.excludedMCPTools.contains($0.name) }.count) of \(tools.count) tools") {
                        ForEach(tools, id: \.name) { tool in
                            Toggle(tool.displayName, isOn: Binding(get: {
                                !chat.chatTools.excludedMCPTools.contains(tool.name)
                            }, set: { value in
                                var choice = chat.chatTools
                                if value { choice.excludedMCPTools.remove(tool.name) }
                                else { choice.excludedMCPTools.insert(tool.name) }
                                chat.setChatTools(choice)
                            })).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }.padding(.leading, 36).padding(.bottom, 8).disabled(!chat.canChooseChatTools)
                } else {
                    Text("No tools connected yet").foregroundStyle(.secondary).padding(.leading, 36)
                }
            }
        } else if item.isAvailable {
            Button {
                toggle(item)
            } label: {
                capabilityRowContent(item)
            }
            .buttonStyle(.plain)
        } else {
            capabilityRowContent(item)
        }
    }

    private func capabilityRowContent(_ item: GlobalChatCapabilityItem) -> some View {
        HStack(spacing: 12) {
            Image(systemName: item.systemImage)
                .font(.system(size: 14))
                .foregroundStyle(
                    item.isAvailable
                        ? Color.secondary
                        : Color(nsColor: .tertiaryLabelColor)
                )
                .frame(width: 24, height: 24)

            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .legacyTextStyle(.rowTitleEmphasized)
                    .foregroundStyle(item.isAvailable ? Color.primary : Color.secondary)

                if item.isAvailable {
                    Text(item.detail)
                        .legacyTextStyle(.supporting)
                        .foregroundStyle(.secondary)
                } else if let setupSection = item.setupSection {
                    GlobalCapabilitySetupDetail(detail: item.detail) {
                        openSetup(setupSection)
                    }
                }
            }

            Spacer(minLength: 20)

            if !thisChat && isEnabled(item) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color.green)
                    .frame(width: 18, height: 18)
                    .accessibilityLabel("Enabled globally")
            }
        }
        .padding(.vertical, 10)
        .padding(.trailing, 8)
        .contentShape(Rectangle())
    }

    private func isEnabled(_ item: GlobalChatCapabilityItem) -> Bool {
        guard item.isAvailable else { return false }
        switch item.target {
        case .nativeTools(let toolNames):
            return toolNames.allSatisfy { ChatToolRegistry.alwaysOnToolNames.contains($0) || model.settings.isToolEnabled($0) }
        case .group: return true
        case .customTool(let toolName):
            return model.settings.isToolEnabled(toolName)
        case .skill(let id):
            return model.settings.skills.first { $0.id == id }?.isEnabled == true
        case .mcpServer(let id):
            return model.settings.mcpServers.first { $0.id == id }?.isEnabled == true
        }
    }

    private func toggle(_ item: GlobalChatCapabilityItem) {
        switch item.target {
        case .group: return
        case .nativeTools(let toolNames):
            let enabled = !toolNames.allSatisfy(model.settings.isToolEnabled)
            for toolName in toolNames {
                model.settings.setToolEnabled(enabled, toolName: toolName)
            }
        case .customTool(let toolName):
            model.settings.setToolEnabled(
                !model.settings.isToolEnabled(toolName),
                toolName: toolName
            )
        case .skill(let id):
            guard let index = model.settings.skills.firstIndex(where: { $0.id == id }) else {
                return
            }
            model.settings.skills[index].isEnabled.toggle()
        case .mcpServer(let id):
            guard let index = model.settings.mcpServers.firstIndex(where: { $0.id == id }) else {
                return
            }
            model.settings.mcpServers[index].isEnabled.toggle()
        }
    }

    private func humanized(_ name: String) -> String {
        name.split(separator: "_")
            .map { String($0).capitalized }
            .joined(separator: " ")
    }

    private func openSetup(_ section: ExtensionsHubView.HubSection) {
        let openExtensionsHubSection = openExtensionsHubSection
        dismiss()
        Task { @MainActor in
            await Task.yield()
            openExtensionsHubSection(section)
        }
    }
}

struct ChatKitsPickerSheet: View {
    var model: NativModel
    @ObservedObject var manager: NativExtensionManager
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let kits = model.kitLibrary.catalog.kits
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Kits")
                    .legacyTextStyle(.sheetTitle)
                Spacer()
                NativHoverCloseButton { dismiss() }
            }

            Text("Enable a ready-made set of capabilities for every chat.")
                .legacyTextStyle(.supporting)
                .foregroundStyle(.secondary)

            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(kits) { kit in
                        VStack(spacing: 0) {
                            kitRow(kit)
                            if kit.id != kits.last?.id {
                                Divider()
                            }
                        }
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .padding(20)
        .presentationSizing(.form)
    }

    @ViewBuilder
    private func kitRow(_ kit: NativKit) -> some View {
        let state = NativKitActivation.state(
            of: kit,
            model: model,
            isExtensionEnabled: manager.isEnabled(extensionID:)
        )
        if state == .enabled {
            kitRowContent(kit, state: state)
                .accessibilityElement(children: .combine)
        } else {
            Button {
                NativKitActivation.enableMissing(
                    in: kit,
                    model: model,
                    isExtensionEnabled: manager.isEnabled(extensionID:),
                    enableExtension: { manager.setEnabled(true, extensionID: $0) }
                )
            } label: {
                kitRowContent(kit, state: state)
            }
            .buttonStyle(.plain)
            .accessibilityHint(state == .partial ? "Enables the missing Kit capabilities" : "Enables this Kit")
        }
    }

    private func kitRowContent(_ kit: NativKit, state: NativKitState) -> some View {
        let actionTitle = switch state {
        case .off: String(localized: "Enable")
        case .partial: String(localized: "Enable Missing")
        case .enabled: String(localized: "Enabled")
        }
        return HStack(spacing: 12) {
            Image(systemName: kit.symbol)
                .font(.headline)
                .foregroundStyle(Color.nativTint(kit.tintName))
                .frame(minWidth: 28, minHeight: 28)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(kit.name.uiLocalized)
                    .legacyTextStyle(.rowTitle)
                    .foregroundStyle(.primary)
                Text(kit.summary.uiLocalized)
                    .legacyTextStyle(.supporting)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Label(
                    actionTitle,
                    systemImage: state == .enabled ? "checkmark.circle.fill" : "plus.circle"
                )
                .legacyTextStyle(.actionLabel)
                .foregroundStyle(state == .enabled ? Color.green : Color.accentColor)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 12)
        .padding(.trailing, 8)
        .contentShape(Rectangle())
    }
}

private struct GlobalCapabilitySetupDetail: View {
    let detail: String
    let action: () -> Void

    var body: some View {
        Link(destination: URL(string: "https://nativ.local/extensions/setup")!) {
            HStack(spacing: 0) {
                Text(detail + " · ")
                    .foregroundColor(.secondary)
                Text("Needs setup")
                    .foregroundColor(.accentColor)
                    .underline()
            }
        }
        .legacyTextStyle(.metadata)
        .multilineTextAlignment(.leading)
        .buttonStyle(.plain)
        .environment(
            \.openURL,
            OpenURLAction { _ in
                action()
                return .handled
            })
    }
}
