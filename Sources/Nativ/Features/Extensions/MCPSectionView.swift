import AppKit
import NativServerKit
import SwiftUI
import UniformTypeIdentifiers

struct MCPSectionView: View {
    @ObservedObject var host: MCPHostManager
    var model: NativModel
    @State private var editing: MCPServerConfig?
    @State private var pendingDelete: MCPServerConfig?
    @State private var normtijdenDraft: NormtijdenDraft?
    @State private var normtijdenNotice: String?
    @State private var normtijdenRequest: NormtijdenCheckRequest?
    @State private var packBusy = false
    @State private var packNotice: String?

    private let catalog = MCPServerCatalog.bundled

    var body: some View {
        HubSectionScaffold(
            title: "MCP",
            subtitle: "Connect Model Context Protocol servers so tool-capable models can use their tools."
        ) {
            Button {
                editing = MCPServerConfig(name: "", isEnabled: true)
            } label: {
                Label("Add MCP Server", systemImage: "plus")
            }
        } content: {
            if catalog.entries.isEmpty && customServers.isEmpty {
                HubEmptyHint(
                    icon: "server.rack",
                    text: "No built-in servers are available. You can still add your own MCP server."
                )
            } else {
                VStack(alignment: .leading, spacing: 22) {
                    if !catalog.entries.isEmpty {
                        serverGroup(title: "Built-in") {
                            ForEach(Array(catalog.entries.enumerated()), id: \.element.id) { index, entry in
                                if index > 0 { Divider() }
                                builtInServerRow(entry)
                            }
                        }
                    }

                    serverGroup(title: "Work sources") {
                        workSourceRows
                    }

                    serverGroup(title: "Normtijden") {
                        normtijdenRows
                    }

                    serverGroup(title: "Custom") {
                        if customServers.isEmpty {
                            Text("No custom servers have been added.")
                                .legacyTextStyle(.supporting)
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 11)
                        } else {
                            ForEach(Array(customServers.enumerated()), id: \.element.id) { index, server in
                                if index > 0 { Divider() }
                                configuredServerRow(server)
                            }
                        }
                    }
                }
            }
        }
        .sheet(item: $editing) { server in
            MCPServerEditor(server: server) { saved in
                save(saved)
                editing = nil
            } onCancel: {
                editing = nil
            }
        }
        .sheet(item: $normtijdenDraft) { draft in
            NormtijdenSetupSheet(draft: draft) { helper, folder, python, isEnabled in
                // A check that finishes after this sheet was closed saves nothing.
                guard normtijdenDraft?.id == draft.id else { return nil }
                let problem = saveNormtijden(
                    helper: helper, folder: folder, python: python, isEnabled: isEnabled
                )
                if problem == nil { normtijdenDraft = nil }
                return problem
            } onCancel: {
                normtijdenDraft = nil
            }
        }
        .sheet(item: $normtijdenRequest) { request in
            NormtijdenCheckRequestSheet(request: request) {
                normtijdenRequest = nil
            }
        }
        .alert(
            "Delete MCP server?",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            presenting: pendingDelete
        ) { server in
            Button("Delete", role: .destructive) {
                delete(server)
                pendingDelete = nil
            }
            .keyboardShortcut(.defaultAction)
            Button("Cancel", role: .cancel) {
                pendingDelete = nil
            }
        } message: { server in
            Text("“\(server.name.isEmpty ? String(localized: "This server") : server.name)” and its configuration will be removed.")
        }
    }

    private var customServers: [MCPServerConfig] {
        let normtijdenID = NormtijdenMCP.configuredServer(in: model.settings.mcpServers)?.id
        let listedAsWorkSource = Set(workSourceServers.map(\.id))
        return catalog.customServers(in: model.settings.mcpServers).filter {
            $0.id != normtijdenID
                && !listedAsWorkSource.contains($0.id)
                && !$0.command.trimmingCharacters(in: .whitespaces).isEmpty
        }
    }

    // MARK: Work sources

    @ViewBuilder
    private var workSourceRows: some View {
        let installed = WorkSourcePack.isInstalled()
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(installed ? "Installed" : "Not installed")
                    .legacyTextStyle(.rowTitle)
                Text("AFIS, Normtijden, Planon and TOPdesk: read-only tools that read the page you have open in Chrome. Choose per chat which of them a model may use: + → Sources and tools.")
                    .legacyTextStyle(.supporting)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            if packBusy { ProgressView().controlSize(.small) }
            if installed {
                Button("Load in Chrome") { loadWorkSourcesInChrome() }
            }
            Button("Install Work Sources…") { installWorkSources() }
                .disabled(packBusy)
        }
        .padding(.vertical, 11)
        if installed {
            Text("Load in Chrome opens Chrome and shows the four folders. Paste chrome://extensions into the address bar (it is on the clipboard), switch on Developer mode and drag the folders onto the page. After an update, reload them there.")
                .legacyTextStyle(.supporting)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 8)
        }
        if let packNotice {
            Text(packNotice)
                .legacyTextStyle(.supporting)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .padding(.bottom, 8)
        }
        ForEach(workSourceServers) { server in
            Divider()
            MCPServerRow(
                server: server,
                state: host.states[server.id],
                onToggle: { toggle(server) },
                onReconnect: { host.reconnect(server.id) },
                onEdit: { editing = server },
                onDelete: { pendingDelete = server }
            )
            if server.name == "Planon" { PlanonSection(model: model) }
        }
    }

    /// One server per source of the pack: the one `WorkSourcePack.configure` writes to. Any other
    /// server, also one with the same name, stays in the Custom list.
    private var workSourceServers: [MCPServerConfig] {
        WorkSourcePack.serverNames.compactMap { name in
            model.settings.mcpServers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        }
    }

    private func installWorkSources() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.zip]
        panel.message = String(localized: "Choose the work sources pack (Amsi-Werkbronnen.zip). Amsi Lab runs the installer inside it.")
        guard panel.runModal() == .OK, let zip = panel.url else { return }
        packBusy = true
        packNotice = nil
        Task {
            let outcome = await Task.detached(priority: .userInitiated) {
                Result {
                    try WorkSourcePack.install(
                        zip: zip, searchPath: ShellEnvironment.resolveFromLoginShell(names: ["PATH"])["PATH"])
                }
            }.value
            packBusy = false
            do {
                _ = try outcome.get()
                var servers = model.settings.mcpServers
                packNotice = try WorkSourcePack.configure(&servers)
                model.settings.mcpServers = servers
                // Same settings as before an update: only a restart makes the helpers run the new files.
                let packed = workSourceServers + [NormtijdenMCP.configuredServer(in: servers)].compactMap { $0 }
                for server in packed { host.reconnect(server.id) }
            } catch {
                packNotice = error.localizedDescription
            }
        }
    }

    private func loadWorkSourcesInChrome() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(WorkSourcePack.extensionsAddress, forType: .string)
        // Chrome refuses its own pages (chrome://…) from another app, so the address goes by the clipboard.
        if let chrome = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome") {
            NSWorkspace.shared.openApplication(at: chrome, configuration: NSWorkspace.OpenConfiguration())
        }
        NSWorkspace.shared.activateFileViewerSelecting(WorkSourcePack.extensionFolders())
    }

    // MARK: Normtijden

    @ViewBuilder
    private var normtijdenRows: some View {
        if let server = NormtijdenMCP.configuredServer(in: model.settings.mcpServers) {
            let setup = NormtijdenMCP.setup(of: server)
            MCPServerRow(
                server: server,
                state: host.states[server.id],
                onToggle: { toggle(server) },
                onReconnect: { host.reconnect(server.id) },
                onEdit: { normtijdenDraft = NormtijdenDraft(server: server) },
                onDelete: { pendingDelete = server }
            )
            VStack(alignment: .leading, spacing: 4) {
                normtijdenDetail("Helper", setup.helper)
                normtijdenDetail("Quotations folder", setup.folder)
                normtijdenDetail("Python", setup.python)
                HStack(spacing: 10) {
                    Button("Check Quotation…") {
                        checkQuote(with: server)
                    }
                    .controlSize(.small)
                    .disabled(!normtijdenIsConnected(server))
                    if !normtijdenIsConnected(server) {
                        Text("Turn Normtijden on and wait for its tools to check a quotation.")
                            .legacyTextStyle(.supporting)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if let normtijdenNotice {
                        Text(normtijdenNotice)
                            .legacyTextStyle(.supporting)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.top, 4)
                let doubles = NormtijdenMCP.duplicates(in: model.settings.mcpServers)
                    .map { $0.name.isEmpty ? $0.command : $0.name }
                    .joined(separator: ", ")
                if !doubles.isEmpty {
                    Text("Another MCP server also starts this Normtijden helper: \(doubles). Nothing was changed or removed. A model sees the tools of the helper twice until you turn off or delete the one you do not need.")
                        .legacyTextStyle(.supporting)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 4)
                }
            }
            .padding(.leading, 20)
            .padding(.bottom, 11)
        } else {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Not set up")
                        .legacyTextStyle(.rowTitle)
                    Text("Check quotations against norm times with the local Normtijden helper. Nothing is connected until you choose the helper and a quotations folder.")
                        .legacyTextStyle(.supporting)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Button("Set Up…") {
                    normtijdenDraft = NormtijdenDraft(server: nil)
                }
            }
            .padding(.vertical, 11)
        }
    }

    private func normtijdenDetail(_ label: LocalizedStringKey, _ path: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .legacyTextStyle(.supporting)
                .foregroundStyle(.secondary)
                .frame(width: 130, alignment: .leading)
            Text(path.isEmpty ? String(localized: "Not chosen") : path)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .lineLimit(2)
                .truncationMode(.middle)
        }
    }

    /// Stores the choices as the single Normtijden connection. Returns the
    /// message to show when they are not valid.
    private func saveNormtijden(
        helper: String, folder: String, python: String, isEnabled: Bool
    ) -> String? {
        var servers = model.settings.mcpServers
        do {
            try NormtijdenMCP.save(
                helper: helper, folder: folder, python: python,
                isEnabled: isEnabled, in: &servers
            )
        } catch {
            return error.localizedDescription.uiLocalized
        }
        model.settings.mcpServers = servers
        normtijdenNotice = nil
        return nil
    }

    private func normtijdenIsConnected(_ server: MCPServerConfig) -> Bool {
        if case .connected = host.states[server.id] { return server.isEnabled }
        return false
    }

    /// Lets the user choose one quotation inside the released folder and shows
    /// the request to send in a chat, with the exact tool names of the connected
    /// helper. Nothing is copied, sent or run here: the user copies the request
    /// and the chat asks for each tool as it does for every MCP tool.
    private func checkQuote(with server: MCPServerConfig) {
        normtijdenNotice = nil
        let folder = NormtijdenMCP.setup(of: server).folder
        if let problem = NormtijdenMCP.launchProblem(for: server) {
            normtijdenNotice = problem.localizedDescription.uiLocalized
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: folder, isDirectory: true)
        panel.allowedContentTypes = NormtijdenMCP.quoteExtensions.sorted().compactMap {
            UTType(filenameExtension: $0)
        }
        panel.prompt = String(localized: "Choose")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let quote = try NormtijdenMCP.validatedQuote(url.path, folder: folder)
            let tools = try NormtijdenMCP.checkTools(in: host.tools(forServer: server.id))
            normtijdenRequest = NormtijdenCheckRequest(
                quote: quote,
                text: NormtijdenMCP.checkRequest(quote: quote, tools: tools)
            )
        } catch {
            normtijdenNotice = error.localizedDescription.uiLocalized
        }
    }

    @ViewBuilder
    private func serverGroup<Content: View>(
        title: LocalizedStringKey,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .legacyTextStyle(.subsectionTitle)
                .foregroundStyle(.secondary)
                .padding(.bottom, 6)
            content()
        }
    }

    private func builtInServerRow(_ entry: MCPCatalogEntry) -> some View {
        let configured = catalog.configuredServer(
            for: entry,
            in: model.settings.mcpServers
        )
        let presentation = configured ?? entry.makeConfiguration(isEnabled: false)

        return MCPServerRow(
            server: presentation,
            state: configured.flatMap { host.states[$0.id] } ?? .disabled,
            onToggle: { toggle(entry) },
            onReconnect: configured.map { server in { host.reconnect(server.id) } },
            onEdit: { editing = presentation },
            onDelete: configured.map { server in { pendingDelete = server } }
        )
    }

    private func configuredServerRow(_ server: MCPServerConfig) -> some View {
        MCPServerRow(
            server: server,
            state: host.states[server.id],
            onToggle: { toggle(server) },
            onReconnect: { host.reconnect(server.id) },
            onEdit: { editing = server },
            onDelete: { pendingDelete = server }
        )
    }

    private func toggle(_ entry: MCPCatalogEntry) {
        var servers = model.settings.mcpServers
        catalog.setEnabled(
            !catalog.isEnabled(entry, in: servers),
            for: entry,
            in: &servers
        )
        model.settings.mcpServers = servers
    }

    private func toggle(_ server: MCPServerConfig) {
        guard let i = model.settings.mcpServers.firstIndex(where: { $0.id == server.id }) else { return }
        var servers = model.settings.mcpServers
        servers[i].isEnabled.toggle()
        model.settings.mcpServers = servers
    }

    private func delete(_ server: MCPServerConfig) {
        model.settings.mcpServers.removeAll { $0.id == server.id }
    }

    private func save(_ server: MCPServerConfig) {
        var servers = model.settings.mcpServers
        if let i = servers.firstIndex(where: { $0.id == server.id }) {
            servers[i] = server
        } else {
            servers.append(server)
        }
        model.settings.mcpServers = servers
    }
}

// MARK: - Server row

private struct MCPServerRow: View {
    let server: MCPServerConfig
    let state: MCPServerConnectionState?
    let onToggle: () -> Void
    let onReconnect: (() -> Void)?
    let onEdit: () -> Void
    let onDelete: (() -> Void)?

    @State private var copiedAuthorizationCode = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                NativStatusDot(tone: statusTone, pulsing: isConnecting)
                VStack(alignment: .leading, spacing: 2) {
                    Text(server.name.isEmpty ? String(localized: "Untitled server") : server.name)
                        .legacyTextStyle(.rowTitle)
                    Text(statusText)
                        .legacyTextStyle(.supporting)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 12)
                if server.isEnabled, let onReconnect {
                    Button(action: onReconnect) {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Reconnect")
                    .accessibilityLabel("Reconnect")
                }
                Button(action: onEdit) {
                    Image(systemName: "pencil")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Edit")
                .accessibilityLabel("Edit")
                if let onDelete {
                    Menu {
                        Button(role: .destructive, action: onDelete) {
                            Label("Delete", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis").accessibilityLabel("Actions")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .frame(width: 22)
                }
                Toggle("", isOn: Binding(get: { server.isEnabled }, set: { _ in onToggle() }))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .accessibilityLabel("Enable \(server.name)")
            }

            if case .authorizingGitHub(let code, let verificationURL) = state {
                GitHubSetupCallout(
                    icon: "key.fill",
                    title: "Authorize Amsi Lab on GitHub",
                    message: "Enter this one-time code on GitHub to continue.",
                    actionTitle: "Open GitHub",
                    actionIcon: "arrow.up.right",
                    destination: verificationURL
                ) {
                    HStack(spacing: 6) {
                        Text(code)
                            .legacyTextStyle(.codeEmphasized)
                            .textSelection(.enabled)
                            .padding(.horizontal, 10)
                            .frame(height: 26)
                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 6, style: .continuous))

                        Button {
                            copyAuthorizationCode(code)
                        } label: {
                            Label(
                                copiedAuthorizationCode ? "Copied" : "Copy code",
                                systemImage: copiedAuthorizationCode ? "checkmark" : "doc.on.doc"
                            )
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .padding(.leading, 20)
            } else if case .installingGitHub(let installationURL) = state {
                GitHubSetupCallout(
                    icon: "folder.badge.plus",
                    title: "Choose Repository Access",
                    message: "GitHub authorization is complete. Select which repositories Amsi Lab can use. You can change this later on GitHub.",
                    actionTitle: "Choose repositories",
                    actionIcon: "arrow.up.right",
                    destination: installationURL
                )
                .padding(.leading, 20)
            } else if case .failed(let failure) = state,
                      let details = failure.details,
                      !details.isEmpty {
                MCPConnectionFailureCallout(details: details)
                    .padding(.leading, 20)
            }
        }
        .padding(.vertical, 11)
    }

    private var isConnecting: Bool {
        if case .connecting = state { return true }
        if case .authorizingGitHub = state { return true }
        if case .installingGitHub = state { return true }
        return false
    }

    private var statusTone: NativStatusTone {
        switch state {
        case .connected: .success
        case .connecting, .authorizingGitHub, .installingGitHub: .warning
        case .failed: .danger
        case .disabled, .none: .neutral
        }
    }

    private var statusText: String {
        switch state {
        case .connected(let count): count == 1 ? String(localized: "1 tool") : String(localized: "\(count) tools")
        case .connecting: String(localized: "Connecting\u{2026}")
        case .authorizingGitHub: String(localized: "Authorization required")
        case .installingGitHub: String(localized: "Repository access required")
        case .failed(let failure): failure.message.isEmpty ? String(localized: "Failed to connect") : failure.message.uiLocalized
        case .disabled: String(localized: "Off")
        case .none: server.isEnabled ? String(localized: "Not connected") : String(localized: "Off")
        }
    }

    private func copyAuthorizationCode(_ code: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
        copiedAuthorizationCode = true
    }
}

private struct MCPConnectionFailureCallout: View {
    let details: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .accessibilityHidden(true)

            Text(details)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: 650, alignment: .leading)
        .background(Color.red.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.red.opacity(0.16), lineWidth: 1)
        }
    }
}

private struct GitHubSetupCallout<Accessory: View>: View {
    let icon: String
    let title: LocalizedStringKey
    let message: LocalizedStringKey
    let actionTitle: LocalizedStringKey
    let actionIcon: String
    let destination: URL
    @ViewBuilder let accessory: Accessory

    init(
        icon: String,
        title: LocalizedStringKey,
        message: LocalizedStringKey,
        actionTitle: LocalizedStringKey,
        actionIcon: String,
        destination: URL,
        @ViewBuilder accessory: () -> Accessory
    ) {
        self.icon = icon
        self.title = title
        self.message = message
        self.actionTitle = actionTitle
        self.actionIcon = actionIcon
        self.destination = destination
        self.accessory = accessory()
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 28, height: 28)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .legacyTextStyle(.sectionTitle)

                Text(message)
                    .legacyTextStyle(.supporting)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                accessory
            }

            Spacer(minLength: 12)

            Link(destination: destination) {
                Label(actionTitle, systemImage: actionIcon)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(10)
        .frame(maxWidth: 650, alignment: .leading)
        .background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.accentColor.opacity(0.18), lineWidth: 1)
        }
    }
}

private extension GitHubSetupCallout where Accessory == EmptyView {
    init(
        icon: String,
        title: LocalizedStringKey,
        message: LocalizedStringKey,
        actionTitle: LocalizedStringKey,
        actionIcon: String,
        destination: URL
    ) {
        self.init(
            icon: icon,
            title: title,
            message: message,
            actionTitle: actionTitle,
            actionIcon: actionIcon,
            destination: destination
        ) {
            EmptyView()
        }
    }
}

// MARK: - Normtijden setup

private struct NormtijdenDraft: Identifiable {
    let id = UUID()
    let isNew: Bool
    var helper: String
    var folder: String
    /// Empty means: let Amsi Lab find an installed Python 3.10 or newer.
    var python: String
    var isEnabled: Bool

    init(server: MCPServerConfig?) {
        isNew = server == nil
        let setup = server.map(NormtijdenMCP.setup(of:))
        // With the work sources pack installed, its helper is the one to connect.
        let packed = WorkSourcePack.normtijdenHelper().path
        helper = setup?.helper ?? (FileManager.default.fileExists(atPath: packed) ? packed : "")
        folder = setup?.folder ?? ""
        python = setup?.python.hasPrefix("/") == true ? setup?.python ?? "" : ""
        // A new connection stays off until the user turns it on here or in the list.
        isEnabled = server?.isEnabled ?? false
    }

    var choices: NormtijdenMCP.Choices {
        NormtijdenMCP.Choices(
            helper: helper, folder: folder, python: python, isEnabled: isEnabled
        )
    }
}

private struct NormtijdenCheckRequest: Identifiable {
    let id = UUID()
    let quote: String
    let text: String
}

/// Shows the request for one chosen quotation. It reaches the pasteboard only
/// when the user presses the copy button.
private struct NormtijdenCheckRequestSheet: View {
    let request: NormtijdenCheckRequest
    let onClose: () -> Void

    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Check Quotation")
                .legacyTextStyle(.sheetTitle)
            Text(URL(fileURLWithPath: request.quote).lastPathComponent)
                .legacyTextStyle(.rowTitle)
            Text("1. Copy the request below.\n2. Open a chat with a model that can use tools and has Normtijden turned on.\n3. Paste the request and send it. Amsi Lab asks your permission for each tool as usual; the result and any questions appear in that chat.")
                .legacyTextStyle(.supporting)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                Text(request.text)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .frame(height: 150)
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color(nsColor: .separatorColor), lineWidth: 0.5)
            )
            Text("Nothing has been copied, sent or started yet. The request contains the full path of the file.")
                .legacyTextStyle(.supporting)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                if copied {
                    Text("Copied. Paste it into a chat to have the quotation checked.")
                        .legacyTextStyle(.supporting)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Close", action: onClose)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(request.text, forType: .string)
                    copied = true
                } label: {
                    Label("Copy Request", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 560)
    }
}

private struct NormtijdenSetupSheet: View {
    /// Returns the message to show when the choices could not be saved.
    let onSave: (_ helper: String, _ folder: String, _ python: String, _ isEnabled: Bool) -> String?
    let onCancel: () -> Void

    @State private var draft: NormtijdenDraft
    @State private var problem: String?
    @State private var gate = NormtijdenMCP.SaveGate()
    @State private var checkTask: Task<Void, Never>?

    private var isChecking: Bool { gate.isChecking }

    init(
        draft: NormtijdenDraft,
        onSave: @escaping (String, String, String, Bool) -> String?,
        onCancel: @escaping () -> Void
    ) {
        _draft = State(initialValue: draft)
        self.onSave = onSave
        self.onCancel = onCancel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(draft.isNew ? "Connect Normtijden" : "Edit Normtijden Connection")
                .legacyTextStyle(.sheetTitle)
            Text("Amsi Lab starts the helper you choose with Python 3.10 or newer, directly and without a shell. Agents can only submit quotations from the folder you choose here. Rights, shared norms and stored data stay with the helper.")
                .legacyTextStyle(.supporting)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            choice("Normtijden helper (mcp.py)", path: draft.helper) {
                if let url = choose(files: true, types: [.pythonScript]) {
                    draft.helper = url.path
                    problem = nil
                }
            }
            .disabled(isChecking)
            choice("Folder agents may submit quotations from", path: draft.folder) {
                if let url = choose(files: false) {
                    draft.folder = url.path
                    problem = nil
                }
            }
            .disabled(isChecking)
            VStack(alignment: .leading, spacing: 6) {
                Text("Python 3.10 or newer")
                    .legacyTextStyle(.supportingEmphasized)
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Text(draft.python.isEmpty ? String(localized: "Automatic") : draft.python)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .lineLimit(2)
                        .truncationMode(.middle)
                    Spacer(minLength: 8)
                    if !draft.python.isEmpty {
                        Button("Automatic") {
                            draft.python = ""
                            problem = nil
                        }
                    }
                    Button("Choose…") {
                        if let url = choose(files: true, resolvesAliases: false) {
                            draft.python = url.path
                            problem = nil
                        }
                    }
                }
            }
            .disabled(isChecking)

            Toggle("Turn on for agents", isOn: $draft.isEnabled)
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(isChecking)
            if !draft.isEnabled {
                Text("Agents cannot use Normtijden until you turn it on, here or in the list.")
                    .legacyTextStyle(.supporting)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let problem {
                Text(problem)
                    .legacyTextStyle(.supporting)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            HStack {
                if isChecking {
                    ProgressView().controlSize(.small)
                    Text("Checking…")
                        .legacyTextStyle(.supporting)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel") {
                    cancelCheck()
                    onCancel()
                }
                Button("Save", action: save)
                    .buttonStyle(.borderedProminent)
                    .disabled(isChecking || draft.helper.isEmpty || draft.folder.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 560)
        .onDisappear(perform: cancelCheck)
    }

    /// After this a check that is still running can no longer save or report.
    private func cancelCheck() {
        gate.cancel()
        checkTask?.cancel()
        checkTask = nil
    }

    private func choice(
        _ label: LocalizedStringKey, path: String, action: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .legacyTextStyle(.supportingEmphasized)
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Text(path.isEmpty ? String(localized: "Not chosen") : path)
                    .font(.caption.monospaced())
                    .foregroundStyle(path.isEmpty ? Color.secondary : Color.primary)
                    .textSelection(.enabled)
                    .lineLimit(2)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                Button("Choose…", action: action)
            }
        }
    }

    private func choose(
        files: Bool, types: [UTType] = [], resolvesAliases: Bool = true
    ) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = files
        panel.canChooseDirectories = !files
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        // A Python from Homebrew or python.org is a link in a bin folder; keep
        // the link the user chose so an update of Python does not break it.
        panel.resolvesAliases = resolvesAliases
        panel.showsHiddenFiles = !resolvesAliases
        if !types.isEmpty { panel.allowedContentTypes = types }
        panel.prompt = String(localized: "Choose")
        return panel.runModal() == .OK ? panel.url : nil
    }

    /// Checks the three choices off the main thread (finding and asking Python
    /// for its version starts a process) and saves only when all are valid.
    ///
    /// One check at a time. Its result is used only when the sheet was not
    /// cancelled or closed meanwhile and the choices are still the checked ones.
    private func save() {
        let choices = draft.choices
        guard let token = gate.begin(choices) else { return }
        let helper = choices.helper
        let folder = choices.folder
        let preferred = choices.python
        let isEnabled = choices.isEnabled
        problem = nil
        checkTask = Task {
            let outcome = await Task.detached(priority: .userInitiated) { () -> Outcome in
                do {
                    _ = try NormtijdenMCP.validatedHelper(helper)
                    _ = try NormtijdenMCP.validatedFolder(folder)
                    let searchPath = preferred.isEmpty
                        ? ShellEnvironment.resolveFromLoginShell(names: ["PATH"])["PATH"]
                        : nil
                    return .python(
                        try NormtijdenMCP.resolvePython(
                            preferred: preferred.isEmpty ? nil : preferred,
                            searchPath: searchPath
                        )
                    )
                } catch {
                    return .problem(error.localizedDescription)
                }
            }.value
            guard !Task.isCancelled, gate.finish(token, current: draft.choices) else { return }
            checkTask = nil
            switch outcome {
            case .python(let python):
                problem = onSave(helper, folder, python, isEnabled)
            case .problem(let message):
                problem = message.uiLocalized
            }
        }
    }

    private enum Outcome: Sendable {
        case python(String)
        case problem(String)
    }
}

// MARK: - Add / edit overlay

private struct MCPServerJSON: Codable {
    var name: String
    var command: String
    var arguments: [String]
    var environment: [String: String]
    var isEnabled: Bool

    enum CodingKeys: String, CodingKey {
        case name
        case command
        case arguments = "args"
        case environment = "env"
        case isEnabled
    }

    init(server: MCPServerConfig) {
        name = server.name
        command = server.command
        arguments = server.arguments
        environment = server.environment
        isEnabled = server.isEnabled
    }

    // Lenient: the scaffold and pasted standard mcp.json entries may omit name
    // and isEnabled.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        command = try container.decode(String.self, forKey: .command)
        arguments = try container.decodeIfPresent([String].self, forKey: .arguments) ?? []
        environment = try container.decodeIfPresent([String: String].self, forKey: .environment) ?? [:]
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
    }
}

private let mcpJSONScaffold = """
{
  "name": "filesystem",
  "command": "npx",
  "args": ["-y", "@modelcontextprotocol/server-filesystem", "/path/to/directory"],
  "env": {}
}
"""

private struct MCPServerEditor: View {
    let onSave: (MCPServerConfig) -> Void
    let onCancel: () -> Void

    @State private var server: MCPServerConfig
    @State private var launchCommandText: String
    @State private var launchCommandError: String?
    @State private var editingJSON = false
    @State private var jsonText = ""
    @State private var jsonError: String?

    init(server: MCPServerConfig, onSave: @escaping (MCPServerConfig) -> Void, onCancel: @escaping () -> Void) {
        _server = State(initialValue: server)
        _launchCommandText = State(
            initialValue: server.command.isEmpty
                ? ""
                : MCPLaunchCommand(
                    executable: server.command,
                    arguments: server.arguments
                ).rendered
        )
        self.onSave = onSave
        self.onCancel = onCancel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(server.name.isEmpty ? "New MCP Server" : "Edit MCP Server")
                    .legacyTextStyle(.sheetTitle)
                Spacer()
                Toggle("Edit as JSON", isOn: $editingJSON)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .onChange(of: editingJSON) { _, isEditingJSON in
                        switchEditorMode(isEditingJSON: isEditingJSON)
                    }
            }

            if editingJSON {
                TextEditor(text: $jsonText)
                    .legacyTextStyle(.code)
                    .frame(minHeight: 220)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color(nsColor: .separatorColor), lineWidth: 0.5)
                    )
                    .onChange(of: jsonText) { _, _ in
                        validateJSON()
                    }
                if let jsonError {
                    Text(jsonError)
                        .legacyTextStyle(.supporting)
                        .foregroundStyle(.red)
                }
            } else {
                field("Name (optional)") {
                    TextField("Derived from the command if left empty", text: $server.name)
                        .textFieldStyle(.roundedBorder)
                }
                field("Launch command") {
                    TextField(
                        "/Applications/Humla.app/Contents/MacOS/humla-mcp",
                        text: $launchCommandText
                    )
                        .legacyTextStyle(.code)
                        .textFieldStyle(.roundedBorder)
                    Text("Paste the executable and any arguments on one line. Amsi Lab launches it directly over stdio without invoking a shell.")
                        .legacyTextStyle(.supporting)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let launchCommandError {
                        Text(launchCommandError)
                            .legacyTextStyle(.supporting)
                            .foregroundStyle(.red)
                    }
                }
                field("Environment (KEY=VALUE per line)") {
                    TextEditor(text: environmentText)
                        .legacyTextStyle(.code)
                        .frame(height: 60)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(Color(nsColor: .separatorColor), lineWidth: 0.5)
                        )
                }
            }

            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                Button("Save") {
                    if editingJSON {
                        guard applyJSON() else { return }
                    } else {
                        guard applyLaunchCommand() else { return }
                    }
                    onSave(server)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canSave)
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    @ViewBuilder
    private func field<Content: View>(_ label: LocalizedStringKey, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).legacyTextStyle(.supportingEmphasized).foregroundStyle(.secondary)
            content()
        }
    }

    private var environmentText: Binding<String> {
        Binding(
            get: { server.environment.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: "\n") },
            set: { raw in
                var env: [String: String] = [:]
                for line in raw.split(separator: "\n") {
                    guard let eq = line.firstIndex(of: "=") else { continue }
                    let key = line[..<eq].trimmingCharacters(in: .whitespaces)
                    let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                    if !key.isEmpty { env[key] = value }
                }
                server.environment = env
            }
        )
    }

    private var canSave: Bool {
        if editingJSON {
            return decodedJSONServer() != nil
        }
        return (try? MCPLaunchCommand(parsing: launchCommandText)) != nil
    }

    private func switchEditorMode(isEditingJSON: Bool) {
        if isEditingJSON {
            _ = applyLaunchCommand()
            jsonText = server.command.isEmpty ? mcpJSONScaffold : currentJSON()
            validateJSON()
        } else if applyJSON() {
            launchCommandText = MCPLaunchCommand(
                executable: server.command,
                arguments: server.arguments
            ).rendered
        }
    }

    @discardableResult
    private func applyLaunchCommand() -> Bool {
        do {
            let launchCommand = try MCPLaunchCommand(parsing: launchCommandText)
            server.command = launchCommand.executable
            server.arguments = launchCommand.arguments
            if server.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                server.name = launchCommand.suggestedName
            }
            launchCommandError = nil
            return true
        } catch {
            launchCommandError = error.localizedDescription.uiLocalized
            return false
        }
    }

    private func currentJSON() -> String {
        let payload = MCPServerJSON(server: server)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(payload),
              let text = String(data: data, encoding: .utf8)
        else {
            return "{}"
        }
        return text
    }

    private func validateJSON() {
        if decodedJSONServer() == nil {
            jsonError = String(localized: "Enter a valid Amsi Lab MCP server JSON object.")
        } else {
            jsonError = nil
        }
    }

    @discardableResult
    private func applyJSON() -> Bool {
        guard let decoded = decodedJSONServer() else {
            validateJSON()
            return false
        }
        server = decoded
        jsonError = nil
        return true
    }

    private func decodedJSONServer() -> MCPServerConfig? {
        guard let data = jsonText.data(using: .utf8),
              let payload = try? JSONDecoder().decode(MCPServerJSON.self, from: data),
              !payload.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return nil
        }

        var decoded = server
        decoded.name = payload.name
        decoded.command = payload.command
        decoded.arguments = payload.arguments
        decoded.environment = payload.environment
        decoded.isEnabled = payload.isEnabled
        if decoded.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            decoded.name = MCPLaunchCommand(executable: decoded.command).suggestedName
        }
        return decoded
    }
}
