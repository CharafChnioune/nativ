import ImageIO
import QuickLook
import SwiftUI

/// Everything Amsi Lab made or was given on the Mac: pictures, music, video, documents and the files of chats.
/// Reading only. A file opens in the system's own viewer, where it can be shared.
struct FilesView: View {
    /// A file as the Mac's Files page lists it.
    private struct Row: Identifiable {
        let id: String
        let name: String
        let kind: String
        let at: Date
        let bytes: Int

        init?(_ row: [String: Any]) {
            // The id becomes part of a path, here and on the Mac: only the Mac's own form of it is taken.
            guard let id = row["id"] as? String, UUID(uuidString: id) != nil else { return nil }
            self.id = id
            name = row["name"] as? String ?? ""
            kind = row["kind"] as? String ?? "document"
            at = (row["at"] as? String).flatMap { try? Date($0, strategy: .iso8601) } ?? .distantPast
            bytes = row["bytes"] as? Int ?? 0
        }

        var path: String { "/mac/files/" + id.plain }
        var icon: String { kind == "image" ? "photo" : kind == "audio" ? "waveform" : kind == "video" ? "film" : "doc.text" }
    }

    @Environment(Mac.self) private var mac
    /// The kind the list shows, in the Mac's own word; empty for all.
    @State private var kind = ""
    @State private var rows: [Row] = []
    /// The pictures in their small form, by id: a row that scrolls back does not fetch its picture again.
    @State private var small: [String: UIImage] = [:]
    /// The id of the file on its way to the phone.
    @State private var loading = ""
    @State private var opened: URL?
    @State private var problem = ""

    var body: some View {
        List {
            Section {
                Picker("Kind", selection: $kind) {
                    Text("All").tag("")
                    Text("Images").tag("image")
                    Text("Videos").tag("video")
                    Text("Audio").tag("audio")
                    Text("Documents").tag("document")
                }
                if !problem.isEmpty { Text(problem).font(.footnote).foregroundStyle(.red) }
            }
            Section {
                if rows.isEmpty { Text("No files yet.").foregroundStyle(.secondary) }
                ForEach(rows) { row in
                    Button { Task { await open(row) } } label: {
                        HStack(spacing: 12) {
                            Group {
                                if loading == row.id {
                                    ProgressView().controlSize(.small)
                                } else if let picture = small[row.id] {
                                    Image(uiImage: picture).resizable().scaledToFill()
                                } else {
                                    Image(systemName: row.icon).foregroundStyle(.secondary)
                                }
                            }
                            .frame(width: 44, height: 44)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: row.name).lineLimit(1).foregroundStyle(.primary)
                                Text(verbatim: row.at.formatted(date: .abbreviated, time: .shortened) + " · " + ByteCountFormatter.string(fromByteCount: Int64(row.bytes), countStyle: .file))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .task { await picture(row) }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle("Files")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .top) { Offline() }
        .quickLookPreview($opened)
        .refreshable { await load() }
        .task(id: kind) { await load() }
    }

    /// The Mac filters by kind, so the 300 newest of that kind come, not what is left of the 300 newest of all.
    private func load() async {
        do {
            let answer = try await mac.json("GET", "/mac/files" + (kind.isEmpty ? "" : "?kind=" + kind))
            rows = (answer["files"] as? [[String: Any]] ?? []).compactMap(Row.init)
            problem = ""
        } catch {
            // Another kind was chosen while this list was on its way: that is not a fault to show.
            if !Task.isCancelled { problem = error.localizedDescription }
        }
    }

    /// A picture's small form for its row.
    // shortcut: the whole picture comes over for its small form, a small-picture route on the Mac when the list gets slow.
    private func picture(_ row: Row) async {
        guard row.kind == "image", small[row.id] == nil, let data = try? await mac.data(mac.request("GET", row.path)).0 else { return }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 132,
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return }
        small[row.id] = UIImage(cgImage: image)
    }

    /// Brings the file to the phone under its own name and shows it. The bytes go from the answer to the disk once
    /// and are let go: the viewer reads the file, not the memory.
    private func open(_ row: Row) async {
        guard loading.isEmpty else { return }
        loading = row.id
        defer { loading = "" }
        do {
            opened = try await mac.download(row.path, named: row.name)
            problem = ""
        } catch { problem = error.localizedDescription }
    }
}
