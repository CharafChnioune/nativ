import SwiftUI

@main
struct AmsiLabPhoneApp: App {
    @State private var mac = Mac()
    @State private var chats = ChatStore()
    @State private var player = Player()
    @State private var local = Local()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            Group {
                if mac.paired {
                    TabView {
                        Tab("Chat", systemImage: "bubble.left.and.bubble.right") { ChatList() }
                        Tab("Amsi", systemImage: "macwindow.and.cursorarrow") { AmsiView() }
                        Tab("Create", systemImage: "wand.and.stars") { CreateView() }
                        Tab("Settings", systemImage: "gearshape") { SettingsView() }
                    }
                    // On an iPad the pages stand in a sidebar, as on the Mac.
                    .tabViewStyle(.sidebarAdaptable)
                } else {
                    PairView()
                }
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
