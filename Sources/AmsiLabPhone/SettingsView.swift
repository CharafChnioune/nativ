import SwiftUI

struct SettingsView: View {
    @Environment(Mac.self) private var mac
    @State private var leaving = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Mac") {
                    LabeledContent("Name", value: mac.name.isEmpty ? "—" : mac.name)
                    LabeledContent("Status") {
                        Text(mac.online == true ? "Connected" : mac.online == false ? "Not reachable" : "Connecting…")
                            .foregroundStyle(mac.online == false ? .red : .secondary)
                    }
                    LabeledContent("Amsi") { Text(mac.hands ? "Ready" : "Needs a fresh code").foregroundStyle(.secondary) }
                    Button("Check again") { Task { await mac.hello() } }
                }
                Section {
                    Picker("Chat model", selection: Binding(get: { mac.model }, set: { id in
                        if let model = mac.models.first(where: { $0.id == id }) { Task { await mac.choose(model) } }
                    })) {
                        ForEach(mac.models) { Text($0.name).tag($0.id) }
                    }
                    .pickerStyle(.navigationLink)
                } header: {
                    Text("Models")
                } footer: {
                    Text("The models run on your Mac. The choice here is the Mac's choice too.")
                }
                Section {
                    Button("Disconnect", role: .destructive) { leaving = true }
                } footer: {
                    Text("The Mac forgets this phone. Your chats stay on the phone.")
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .principal) { Wordmark() } }
            .confirmationDialog("Disconnect this phone from the Mac?", isPresented: $leaving, titleVisibility: .visible) {
                Button("Disconnect", role: .destructive) { Task { await mac.unpair() } }
            }
        }
    }
}
