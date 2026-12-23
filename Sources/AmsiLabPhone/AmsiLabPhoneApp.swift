import SwiftUI

@main
struct AmsiLabPhoneApp: App {
    @State private var mac = Mac()
    @AppStorage("standalone") private var standalone = false
    @State private var chats = ChatStore()
    @State private var player = Player()
    @State private var local = Local()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            Group {
                if mac.paired || standalone {
                    TabView {
                        Tab("Chat", systemImage: "bubble.left.and.bubble.right") { ChatList() }
                        if mac.paired { Tab("Amsi", systemImage: "macwindow.and.cursorarrow") { AmsiView() } }
                        Tab("Create", systemImage: "wand.and.stars") { CreateView() }
                        Tab("Audio", systemImage: "waveform") { AudioView() }
                        Tab("More", systemImage: "ellipsis.circle") { MoreView() }
                    }
                    // On an iPad the pages stand in a sidebar, as on the Mac.
                    .tabViewStyle(.sidebarAdaptable)
                    // A change of Mac dismisses the previous Mac's details and consent cards.
                    .id(mac.host)
                } else {
                    PairView(skip: { standalone = true })
                }
            }
            .onChange(of: mac.host) {
                player.stop()
                if mac.paired { standalone = false }
            }
            .environment(mac)
            .environment(chats)
            .environment(player)
            .environment(local)
            // The proof on a real device, started from a Mac: see `Local.selfTest`.
            .task {
                guard CommandLine.arguments.contains("-AmsiSelfTest") else { return }
                await local.selfTest(mac: mac)
                exit(0)
            }
            // The Mac may have restarted, or chosen another model, while the app was away.
            .task(id: phase) { if phase == .active { await mac.hello() } }
        }
    }
}

/// The pages that have no tab of their own.
struct MoreView: View {
    @Environment(Mac.self) private var mac

    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink { TranslateView() } label: { Label("Translate", systemImage: "character.bubble") }
                }
                // The Mac's own pages: each needs the Mac.
                if mac.paired {
                    Section("On the Mac") {
                        NavigationLink { ScheduledView() } label: { Label("Scheduled", systemImage: "calendar.badge.clock") }
                        NavigationLink { DocumentsView() } label: { Label("Documents", systemImage: "doc.richtext") }
                        NavigationLink { TeamsView() } label: { Label("Teams", systemImage: "person.3") }
                        NavigationLink { FilesView() } label: { Label("Files", systemImage: "folder") }
                        NavigationLink { KnowledgeView() } label: { Label("Knowledge", systemImage: "books.vertical") }
                        NavigationLink { MacStatusView() } label: { Label("Mac", systemImage: "desktopcomputer") }
                    }
                }
                Section {
                    NavigationLink { SettingsView() } label: { Label("Settings", systemImage: "gearshape") }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .principal) { Wordmark() } }
        }
    }
}

/// Shown where a page needs the Mac and the Mac does not answer.
struct Offline: View {
    @Environment(Mac.self) private var mac

    var body: some View {
        if mac.online == false {
            Label(mac.problem.isEmpty ? String(localized: "The Mac does not answer.") : mac.problem, systemImage: "wifi.exclamationmark")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .panel()
                .padding(.horizontal)
        }
    }
}
