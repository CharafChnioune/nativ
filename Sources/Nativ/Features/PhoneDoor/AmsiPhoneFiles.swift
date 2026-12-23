import Foundation
import NativServerKit
import Network

// The Files page for the phone app: everything Amsi Lab made or was given, under `/mac/files…`.
//
// Reading only, with the kept key: the list and a file's bytes. Nothing here deletes, renames or restores.
extension AmsiPhone {
    /// The store behind the Mac's own Files page, built as a window builds its own. The door keeps this one, so no
    /// window has to be open.
    private static var filesStore: ArtifactStore?

    /// Music and video live with the generation service. A window connects their two libraries to the model server
    /// when it opens, and again when the server came back with a new key. The door is a window without a view: while
    /// a phone app is paired it does the same, so the Files page has music and video with no window open.
    func connectLibraries() {
        guard appKeys.kept, let shared, let model, let fresh = GenerationConnectionProfiles.shared.connection(using: model) else { return }
        _ = shared.generationHub
        for library in [shared.musicLibrary, shared.videoLibrary] where library.connection?.baseURL != fresh.baseURL || library.connection?.apiKey != fresh.apiKey {
            library.connect(fresh, profileID: GenerationConnectionProfiles.shared.selectedID)
        }
    }

    func files(_ request: AmsiTaskServer.Request, _ parts: [String], device: String?, on connection: NWConnection) async {
        let missing = { [self] in send(["ok": false, "error": "Not found."], "404 Not Found", on: connection) }
        guard request.method == "GET", device != nil, let shared else { return missing() }
        let store = Self.filesStore ?? ArtifactStore(persistedDataChanges: shared.persistedDataChanges, fileIndex: shared.fileIndex, trash: shared.artifactTrash,
                                                     generationLibraries: [shared.musicLibrary, shared.videoLibrary])
        Self.filesStore = store

        switch parts.count {
        case 2:
            // The Mac's own page rescans when it opens. The door has no page: each list asks for a rescan and waits
            // for it, ten seconds at most.
            store.refresh()
            var waits = 0
            while store.isRefreshing, waits < 200 {
                try? await Task.sleep(for: .milliseconds(50))
                waits += 1
            }
            let kind = (URLComponents(string: "?" + request.query)?.queryItems ?? []).first { $0.name == "kind" }?.value.flatMap(ArtifactKind.init(rawValue:))
            let rows = store.artifacts.filter { kind == nil || $0.kind == kind }.sorted { $0.createdAt > $1.createdAt }.prefix(300)
            send(["ok": true, "files": rows.map {
                ["id": $0.id.uuidString, "name": store.displayName(for: $0), "kind": $0.kind.rawValue, "at": $0.createdAt.ISO8601Format(), "bytes": $0.byteSize] as [String: Any]
            }], on: connection)

        case 3:
            // The id is looked up in the store's own list: no path is made from what the phone sent.
            guard let id = UUID(uuidString: parts[2]), let file = store.artifacts.first(where: { $0.id == id }) else { return missing() }
            let place: URL?
            if let reference = file.serviceReference { place = try? await GenerationMediaAccess.file(for: reference) } else { place = store.fileURL(for: file) }
            // Plain bytes, whatever the file is: the app goes by the name. The file's own name, with its extension:
            // the list shows the name the owner gave it, which may have none.
            guard let place, reply(file: place, "application/octet-stream",
                                   extra: "X-Amsi-Name: \(file.filename.addingPercentEncoding(withAllowedCharacters: Self.plain) ?? "file")\r\n", on: connection) else {
                return missing()
            }

        default:
            missing()
        }
    }
}
