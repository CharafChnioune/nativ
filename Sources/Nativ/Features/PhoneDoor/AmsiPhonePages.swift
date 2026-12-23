import Foundation
import Network

extension AmsiPhone {
    /// Gives the door the phone app's pages whose code needs the whole Mac app. Called once, at launch.
    func attachPages() {
        // A scheduled run keeps its answer as a chat. A window hears of it this way; so does the door's own engine,
        // or the phone's Chat page would not list the answer.
        NotificationCenter.default.addObserver(forName: .routineDidSaveChatSession, object: nil, queue: .main) { _ in
            Task { @MainActor in AmsiPhone.shared.phoneChat?.reloadPersistedSessions() }
        }
        // Not in a request: a read must not act. Every ten seconds, because the server gets a new key when it restarts.
        Task { @MainActor in
            while true {
                AmsiPhone.shared.connectLibraries()
                try? await Task.sleep(for: .seconds(10))
            }
        }
        pages = [
            "routines": { request, parts, device, connection in await AmsiPhone.shared.routines(request, parts, device: device, on: connection) },
            "documents": { request, parts, device, connection in await AmsiPhone.shared.documents(request, parts, device: device, on: connection) },
            "teams": { request, parts, device, connection in await AmsiPhone.shared.teams(request, parts, device: device, on: connection) },
            "files": { request, parts, device, connection in await AmsiPhone.shared.files(request, parts, device: device, on: connection) },
            "knowledge": { request, parts, device, connection in await AmsiPhone.shared.knowledge(request, parts, device: device, on: connection) },
            "status": { request, parts, device, connection in await AmsiPhone.shared.status(request, parts, device: device, on: connection) },
        ]
    }
}
