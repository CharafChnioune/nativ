import Foundation
import Network

// Recordings and meetings for the phone app: the Mac's own audio library under `/mac/recordings…`.
//
// Reading takes the kept key. A recording made on the phone comes in signed, in parts, and then goes the way of one
// made here: transcript, speakers, summary, action list, drafts. Nothing is sent to anyone: the owner reads and sends.
/// What the door needs of the Mac's recording library and its documents. The app fills it in at launch.
@MainActor
struct AmsiPhoneLibrary {
    /// The recordings the Mac is still reading.
    var working: @MainActor () -> Set<String>
    /// The owner's name, as the meetings know it.
    var owner: @MainActor () -> String
    /// Takes a file in as a recording. `added` gets the record's id once it is in the library; the answer, after
    /// the Mac has read all of it, is what went wrong when `added` never came.
    var add: @MainActor (URL, AudioRecordKind, String, Date?, @escaping @MainActor (String) -> Void) async -> String?
    var delete: @MainActor (AudioTranscriptionRecord) -> Void
    /// A document's file name (nil: Amsi Lab has no such document) and its bytes.
    var documentName: @MainActor (UUID) -> String?
    var documentFile: @MainActor (UUID) async -> Data?
}

extension AmsiPhone {
    /// One upload: parts of 8 MB at most, 128 of them (1 GB: more than a day of speech).
    nonisolated static let uploadPart = 8 << 20, uploadParts = 128

    /// What stays as it is when a name goes into a header or a path: plain letters, digits and four signs. Every
    /// other character goes as `%XX`, so a title with an accent arrives whole.
    nonisolated static let plain = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    /// Uploads that are being brought in, and the recording each finished one became: a `done` that is sent twice
    /// makes one recording. Both are forgotten when Amsi Lab quits; the parts are gone by then too.
    struct Uploads {
        private var joining: [String: UUID] = [:]
        private var arrived: [String: [UUID: String]] = [:]

        func busy(_ device: String) -> Bool { joining[device] != nil }
        mutating func begin(_ device: String, _ upload: UUID) -> Bool {
            guard !busy(device) else { return false }
            joining[device] = upload
            return true
        }
        mutating func finish(_ device: String, _ upload: UUID, id: String?) {
            guard joining[device] == upload else { return }
            joining[device] = nil
            if let id { arrived[device, default: [:]][upload] = id }
        }
        func receipt(_ device: String, _ upload: UUID) -> String? { arrived[device]?[upload] }
    }

    private static var incoming = Uploads()

    /// Where a device's upload waits until its last part is in.
    nonisolated static func uploads(_ device: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("AmsiPhoneUpload-\(digest(device))", isDirectory: true)
    }

    /// Removes what a device's upload left in the temporary folder. Without a device: every upload, every picture to
    /// edit and every first frame of a film, for when nothing can be on its way (Amsi Lab starts, or the last device leaves).
    nonisolated static func sweep(_ device: String? = nil) {
        if let device { try? FileManager.default.removeItem(at: uploads(device)); return }
        let folder = FileManager.default.temporaryDirectory
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where ["AmsiPhoneUpload-", "AmsiPhoneEdit-", "AmsiPhoneFrame-"].contains(where: name.hasPrefix) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    /// The parts `0..<count` of an upload as one file, or nil when one of them is not there.
    nonisolated static func joined(_ count: Int, in folder: URL, as name: String) -> URL? {
        guard (1...uploadParts).contains(count) else { return nil }
        let whole = folder.appendingPathComponent(name)
        guard FileManager.default.createFile(atPath: whole.path, contents: nil), let out = try? FileHandle(forWritingTo: whole) else { return nil }
        defer { try? out.close() }
        for part in 0..<count {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(String(part)), options: .mappedIfSafe), !data.isEmpty,
                  data.count <= uploadPart, (try? out.write(contentsOf: data)) != nil else { return nil }
        }
        return whole
    }

    /// A recording in the list.
    static func row(_ record: AudioTranscriptionRecord, busy: Bool) -> [String: Any] {
        ["id": record.id, "title": record.displayTitle, "kind": record.resolvedKind.rawValue, "at": record.recordedAt.ISO8601Format(),
         "seconds": Int(record.durationSeconds ?? 0), "words": record.wordCount, "busy": busy]
    }

    /// A change the meeting proposes for its action list, in parts the phone words itself. Nil for a draft:
    /// mails and the next meeting are read, not accepted.
    static func change(_ proposal: MeetingProposal, items: [MeetingItem]) -> [String: Any]? {
        var row: [String: Any] = ["id": proposal.id, "quote": proposal.quote, "decision": proposal.decision.rawValue]
        switch proposal.change {
        case .add(let kind, let text, let owner, let due):
            row.merge(["change": "add", "kind": kind.rawValue, "text": text, "owner": owner ?? "", "due": due ?? ""]) { $1 }
        case .update(let item, let status, let owner, let due, let remark):
            row.merge(["change": "update", "text": items.first { $0.id == item }?.text ?? "", "status": status?.rawValue ?? "",
                       "owner": owner ?? "", "due": due ?? "", "remark": remark ?? ""]) { $1 }
        case .mail, .followUp:
            return nil
        }
        return row
    }

    func recordings(_ request: AmsiTaskServer.Request, _ parts: [String], device: String?, on connection: NWConnection) async {
        let missing = { [self] in send(["ok": false, "error": "Not found."], "404 Not Found", on: connection) }
        guard let library, let device else { return missing() }
        let store = AudioAnalyticsStore.shared, actions = MeetingActionStore.shared
        // A dictation is not a recording: it has no page on the phone.
        let found = parts.count > 2 ? parts[2].removingPercentEncoding.flatMap(store.record(withID:)).flatMap { $0.resolvedKind == .dictation ? nil : $0 } : nil
        func busy(_ id: String) -> Bool { library.working().contains(id) || actions.extractingRecordIDs.contains(id) }

        switch (request.method, parts.count) {
        case ("GET", 2):
            let rows = store.records.filter { $0.resolvedKind != .dictation }.sorted { $0.recordedAt > $1.recordedAt }.prefix(300)
            send(["ok": true, "recordings": rows.map { Self.row($0, busy: busy($0.id)) }], on: connection)

        case ("GET", 3):
            guard let found else { return missing() }
            let proposals = actions.proposals(for: found.id), list = actions.seriesContaining(recordID: found.id)
            let drafts = actions.drafts[found.id]
            let next = MeetingConcepts.followUp(from: proposals, start: found.recordedAt, duration: found.durationSeconds ?? 3600)
            let report = drafts?.report.flatMap { library.documentName($0) == nil ? nil : $0.uuidString }
            var answer = Self.row(found, busy: busy(found.id))
            answer.merge([
                "ok": true, "transcript": found.displayTranscript, "summary": found.summary ?? "", "list": list?.name ?? "",
                "changes": proposals.compactMap { Self.change($0, items: list?.items ?? []) },
                "mails": actions.mails(for: found.id, title: drafts?.title ?? found.displayTitle, date: found.recordedAt, owner: library.owner())
                    .filter { !$0.dropped }.map { ["to": $0.to, "address": $0.address ?? "", "subject": $0.subject, "body": $0.body] },
                "next": next.map { ["start": $0.start.ISO8601Format(), "end": $0.end.ISO8601Format()] } ?? [:],
                "report": report ?? "",
            ]) { $1 }
            send(answer, on: connection)

        case ("POST", 5) where parts[2] == "upload":
            guard let upload = UUID(uuidString: parts[3]) else { return missing() }
            let folder = Self.uploads(device).appendingPathComponent(upload.uuidString, isDirectory: true)
            // The UUID belongs to one device. A retry after a lost reply must not create another recording.
            if let id = Self.incoming.receipt(device, upload), store.record(withID: id) != nil {
                return send(["ok": true, "id": id], on: connection)
            }
            guard !Self.incoming.busy(device) else {
                return send(["ok": false, "error": String(localized: "The Mac is still working on this recording.")], "409 Conflict", on: connection)
            }
            if let part = Int(parts[4]) {
                guard (0..<Self.uploadParts).contains(part), !request.body.isEmpty, request.body.count <= Self.uploadPart else {
                    return send(["ok": false, "error": "A part holds 8 MB at most, and a recording 128 parts."], "400 Bad Request", on: connection)
                }
                // One upload per device at a time: the first part of a new one clears what another left behind, and a
                // later part is taken only for the upload that began so. That keeps a device to 1 GB here.
                if part == 0 { try? FileManager.default.removeItem(at: Self.uploads(device)) }
                guard part == 0 || FileManager.default.fileExists(atPath: folder.path) else { return missing() }
                do {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    try request.body.write(to: folder.appendingPathComponent(String(part)), options: .atomic)
                    send(["ok": true], on: connection)
                } catch {
                    send(["ok": false, "error": error.localizedDescription], "507 Insufficient Storage", on: connection)
                }
            } else if parts[4] == "done" {
                guard Self.incoming.begin(device, upload) else { return missing() }
                var id: String?
                defer { if id == nil { Self.incoming.finish(device, upload, id: nil) } }
                let title = (Self.field("title", request) as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let count = Self.field("parts", request) as? Int ?? 0
                // Up to 1 GB is copied: not on the main actor.
                guard !title.isEmpty, title.count <= 200, let whole = await Task.detached(operation: { Self.joined(count, in: folder, as: "recording.m4a") }).value else {
                    try? FileManager.default.removeItem(at: folder)
                    return send(["ok": false, "error": String(localized: "The recording did not arrive whole. Send it again.")], "400 Bad Request", on: connection)
                }
                guard appKeys.device(request.key) == device, hands[device]?.known == true else {
                    try? FileManager.default.removeItem(at: folder)
                    return send(["ok": false, "error": String(localized: "Scan the code on the Mac again.")], "401 Unauthorized", on: connection)
                }
                let recordedAt = (Self.field("recordedAt", request) as? Double).flatMap { stamp -> Date? in
                    guard stamp > 0, stamp <= Date().timeIntervalSince1970 + 300 else { return nil }
                    return Date(timeIntervalSince1970: stamp)
                }
                // The answer goes out as soon as the recording is in the library. Reading it takes minutes more.
                let problem = await library.add(whole, Self.field("kind", request) as? String == "meeting" ? .meeting : .voiceNote, title, recordedAt) { [self] in
                    id = $0
                    Self.incoming.finish(device, upload, id: $0)
                    try? FileManager.default.removeItem(at: folder)
                    send(["ok": true, "id": $0], on: connection)
                }
                if id == nil {
                    try? FileManager.default.removeItem(at: folder)
                    send(["ok": false, "error": problem ?? String(localized: "The Mac could not read this recording.")], "400 Bad Request", on: connection)
                }
            } else {
                missing()
            }

        case ("POST", 5) where parts[3] == "changes":
            guard let found, let ok = Self.field("ok", request) as? Bool,
                  let proposal = actions.proposals(for: found.id).first(where: { $0.id == parts[4] && $0.decision == .pending && !$0.isDraft }) else { return missing() }
            if ok { actions.accept(proposal.id, recordTitle: found.displayTitle) } else { actions.reject(proposal.id) }
            // A change to an item that is gone from the list stays open: the answer says so.
            let done = actions.proposals(for: found.id).first { $0.id == proposal.id }?.decision != .pending
            send(["ok": done], done ? "200 OK" : "409 Conflict", on: connection)

        case ("POST", 4) where parts[3] == "rename":
            guard let found, let title = (Self.field("title", request) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty, title.count <= 200 else { return missing() }
            store.updateTitle(title, for: found.id)
            send(["ok": true], on: connection)

        case ("DELETE", 3):
            guard let found else { return missing() }
            guard !busy(found.id) else {
                return send(["ok": false, "error": String(localized: "The Mac is still working on this recording.")], "409 Conflict", on: connection)
            }
            library.delete(found)
            send(["ok": true], on: connection)

        default:
            missing()
        }
    }

    /// A document of Amsi Lab as its file: a meeting's report, and what Documents made.
    func document(_ id: String, on connection: NWConnection) async {
        guard let id = UUID(uuidString: id), let library, let name = library.documentName(id), let data = await library.documentFile(id) else {
            return send(["ok": false, "error": "Not found."], "404 Not Found", on: connection)
        }
        // The name goes in a header, as bytes the phone turns back: a title may hold any character.
        reply(data, "application/octet-stream", extra: "X-Amsi-Name: \(name.addingPercentEncoding(withAllowedCharacters: Self.plain) ?? "document")\r\n", on: connection)
    }
}
