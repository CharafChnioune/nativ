import Foundation
import Network

extension AmsiPhone {
    /// Gives the door the phone app's pages whose code needs the whole Mac app. Called once per client.
    func attachPages() {
        // A scheduled run keeps its answer as a chat. A window hears of it this way; so does the door's own engine,
        // or the phone's Chat page would not list the answer.
        routineObserver = NotificationCenter.default.addObserver(forName: .routineDidSaveChatSession, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.phoneChat?.reloadPersistedSessions() }
        }
        // Not in a request: a read must not act. Every ten seconds, because the server gets a new key when it restarts.
        Task { @MainActor [weak self] in
            while let self, !self.isLocalApp || self.appKeys.kept {
                self.connectLibraries()
                try? await Task.sleep(for: .seconds(10))
            }
        }
        pages = [
            "routines": { [weak self] request, parts, device, connection in await self?.routines(request, parts, device: device, on: connection) },
            "documents": { [weak self] request, parts, device, connection in await self?.documents(request, parts, device: device, on: connection) },
            "teams": { [weak self] request, parts, device, connection in await self?.teams(request, parts, device: device, on: connection) },
            "files": { [weak self] request, parts, device, connection in await self?.files(request, parts, device: device, on: connection) },
            "knowledge": { [weak self] request, parts, device, connection in await self?.knowledge(request, parts, device: device, on: connection) },
            "status": { [weak self] request, parts, device, connection in await self?.status(request, parts, device: device, on: connection) },
        ]
    }
}
