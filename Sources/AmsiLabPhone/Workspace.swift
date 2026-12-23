import SwiftUI

/// The Mac's sidebar and composer navigate the same workspace. Each iPad window owns its selection.
@MainActor
@Observable
final class Workspace {
    enum Page: Hashable {
        case chat, amsi, create, audio, translate, scheduled, documents, teams, files, knowledge, mac, models, settings
        var slot: Page {
            switch self {
            case .chat, .amsi, .create, .audio: self
            default: .settings
            }
        }
    }

    enum Thread: Hashable {
        case mac(String?)
        case local(UUID)
    }

    enum Mode: Hashable { case chat, image, music, video }

    var page = Page.chat
    var media = Mode.image
    var thread = Thread.mac(nil)
    var generation = UUID()
    var project = ""
    var drawer = false
    var collapsed = false
    var refresh = 0

    func select(_ page: Page) {
        if self.page != page {
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        }
        self.page = page
        drawer = false
    }

    func open(_ thread: Thread, project: String = "") {
        if thread != self.thread || thread == .mac(nil) { generation = UUID() }
        self.thread = thread
        self.project = project
        select(.chat)
    }

    func newChat(onDevice: Bool) { open(onDevice ? .local(UUID()) : .mac(nil)) }

    /// Removing the session being viewed resets the conversation, leaving search and the sidebar open.
    func removed(_ deleted: Thread) {
        guard thread == deleted else { return }
        generation = UUID()
        project = ""
        switch deleted {
        case .mac: thread = .mac(nil)
        case .local: thread = .local(UUID())
        }
    }

    func mode(_ value: Mode) {
        if value == .chat { select(.chat) }
        else { media = value; select(.create) }
    }
}

struct WorkspaceView: View {
    @Environment(Mac.self) private var mac
    @Environment(\.horizontalSizeClass) private var size
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var workspace = Workspace()

    var body: some View {
        GeometryReader { geometry in
            let wide = size == .regular && geometry.size.width >= 740
            let drawer = !wide && workspace.drawer
            let detailWidth = geometry.size.width - (wide && !workspace.collapsed ? 260 : 0)
            ZStack(alignment: .leading) {
                HStack(spacing: 0) {
                    if wide && !workspace.collapsed {
                        WorkspaceSidebar().frame(width: 260)
                        Divider()
                    }
                    pages
                        .accessibilityHidden(drawer)
                        .environment(\.wideWorkspace, wide)
                        .environment(\.composerWidth, detailWidth)
                }
                if drawer {
                    Color.black.opacity(0.38).ignoresSafeArea()
                        .onTapGesture { workspace.drawer = false }
                        .accessibilityHidden(true)
                        .transition(.opacity)
                    WorkspaceSidebar()
                        .frame(width: min(328, geometry.size.width - 44))
                        .transition(.move(edge: .leading))
                        .accessibilityAction(.escape) { workspace.drawer = false }
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.21), value: drawer)
            .onChange(of: wide) { workspace.drawer = false }
        }
        .background(Theme.background.ignoresSafeArea())
        .environment(workspace)
        .onAppear {
            // An existing chat, including a private one, never moves when the connection changes.
            if workspace.thread == .mac(nil), !mac.paired {
                workspace.thread = .local(UUID())
            }
        }
    }

    // Keep chat drafts, the recorder, Amsi and media jobs alive while switching pages.
    private var pages: some View {
        TabView(selection: Binding(get: { workspace.page.slot }, set: { _ in })) {
            NavigationStack {
                ChatView()
                    .workspaceToolbar()
            }
            .toolbar(.hidden, for: .tabBar).tag(Workspace.Page.chat)
            if mac.paired {
                AmsiView().toolbar(.hidden, for: .tabBar).tag(Workspace.Page.amsi)
            }
            CreateView().toolbar(.hidden, for: .tabBar).tag(Workspace.Page.create)
            AudioView().toolbar(.hidden, for: .tabBar).tag(Workspace.Page.audio)
            NavigationStack {
                tool.workspaceToolbar()
            }
            .id(workspace.page.slot == .settings ? workspace.page : .settings)
            .toolbar(.hidden, for: .tabBar).tag(Workspace.Page.settings)
        }
        .tabViewStyle(.tabBarOnly)
    }

    @ViewBuilder private var tool: some View {
        switch workspace.page {
        case .translate: TranslateView()
        case .scheduled: ScheduledView()
        case .documents: DocumentsView()
        case .teams: TeamsView()
        case .files: FilesView()
        case .knowledge: KnowledgeView()
        case .mac: MacStatusView()
        case .models: ModelsPage()
        case .settings: SettingsView()
        default: EmptyView()
        }
    }
}

extension EnvironmentValues {
    @Entry var wideWorkspace = false
    @Entry var composerWidth: CGFloat = 0
}

extension View {
    func workspaceToolbar() -> some View {
        toolbar {
            ToolbarItem(placement: .topBarLeading) { SidebarToggle() }
        }
    }
}

private struct SidebarToggle: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.wideWorkspace) private var wide

    var body: some View {
        Button {
            if wide { workspace.collapsed.toggle() }
            else {
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                workspace.drawer.toggle()
            }
        } label: {
            Image(systemName: "sidebar.left").foregroundStyle(.secondary)
        }
        .accessibilityLabel("Sidebar")
        .accessibilityIdentifier("sidebar")
    }
}

/// Four modes in the same order as the Mac composer. Compact widths keep the full names for VoiceOver.
struct WorkspaceModes: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.composerWidth) private var width
    @Environment(Mac.self) private var mac
    @Environment(\.dynamicTypeSize) private var type
    var compact = false

    var body: some View {
        let selection = Binding(get: { workspace.page == .create ? workspace.media : .chat }, set: workspace.mode)
        let symbols = compact && (width < 620 || type.isAccessibilitySize)
        Picker("Mode", selection: selection) {
            if symbols {
                Image(systemName: "bubble.left").accessibilityLabel("Chat").tag(Workspace.Mode.chat)
                Image(systemName: "photo").accessibilityLabel("Image").tag(Workspace.Mode.image)
                if mac.paired {
                    Image(systemName: "music.note").accessibilityLabel("Music").tag(Workspace.Mode.music)
                    Image(systemName: "video").accessibilityLabel("Video").tag(Workspace.Mode.video)
                }
            } else {
                Text("Chat").tag(Workspace.Mode.chat)
                Text("Images").tag(Workspace.Mode.image)
                if mac.paired {
                    Text("Music").tag(Workspace.Mode.music)
                    Text("Video").tag(Workspace.Mode.video)
                }
            }
        }
        .pickerStyle(.segmented)
        .frame(maxWidth: symbols ? 232 : 390)
        .accessibilityIdentifier("modes")
    }
}
