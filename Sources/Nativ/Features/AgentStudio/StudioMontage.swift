import AppKit
import AVFoundation
import AVKit
import NativServerKit
import SwiftUI
import UniformTypeIdentifiers

struct StudioMontage: View {
    let run: StudioRun
    let model: NativModel
    let store: StudioStore

    var body: some View {
        StudioMontageEditor(run: run, store: store, connection: model.generationConnection()).id(run.id)
    }
}

private struct StudioMontageEditor: View {
    let run: StudioRun
    let store: StudioStore
    let connection: GenerationConnection?
    #if DEBUG
    var trial: StudioMontageQualification?
    @State private var testReplacement: UUID?
    #endif

    @State private var document = StudioMontageProject()
    @State private var previewVisible = false
    @State private var player: AVPlayer?
    @State private var selected: UUID?
    @State private var loaded = false
    @State private var issue: String?
    @State private var status: [String] = []
    @State private var refresh = 0
    @State private var exported: URL?
    @State private var exportJob: Task<Void, Never>?
    @State private var requestedSource: String?

    private struct Source: Equatable {
        let name: String
        let reference: GenerationChatJobReference
        let archive: StudioFile?
        let available: Bool
        let initialDuration: Double?
        var key: String { reference.storeID + "/" + reference.modality.rawValue + "/" + reference.jobID }
    }

    private struct Watch: Equatable {
        let connection: GenerationConnection?
        let jobs: [Source]
        let revision: Int
    }

    private var sources: [Source] {
        guard !run.simulated else { return [] }
        let nodes = (try? run.graph.ordered()) ?? run.graph.nodes
        let durations = StudioMontageTool.initialDurations(run)
        return nodes.compactMap { node in
            guard node.kind == .tool, let step = run.steps[node.id], step.phase == .done,
                  let ref = GenerationChatJobReference.parse(step.output),
                  ChatGenerationToolRegistry.modality(for: node.tool) == ref.modality else { return nil }
            let archive = store.library.files?.last { $0.belongs(to: run) && $0.node == node.id && !$0.final }
            return Source(name: node.title, reference: ref, archive: archive,
                          available: archive.flatMap { store.transfers.verified($0) } != nil,
                          initialDuration: durations[node.id])
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Montage", systemImage: "film.stack").font(.headline)
                Spacer()
                Text("\(document.seconds, specifier: "%.1f") s").monospacedDigit().foregroundStyle(.secondary)
                if !document.clips.isEmpty {
                    Button(previewVisible ? "Sluit voorvertoning" : "Speel af",
                           systemImage: previewVisible ? "xmark.circle" : "play.fill") {
                        previewVisible.toggle()
                    }.disabled(!loaded || exportJob != nil)
                    #if DEBUG
                    .montageControl(trial?.selector("preview"))
                    #endif
                }
                if let exportJob {
                    ProgressView().controlSize(.small)
                    Button("Annuleer") { exportJob.cancel() }
                } else {
                    Button("Exporteer MP4", systemImage: "square.and.arrow.up", action: export)
                        .disabled(document.clips.isEmpty)
                        #if DEBUG
                        .montageControl(trial?.selector("export"))
                        #endif
                }
            }

            if previewVisible && !document.clips.isEmpty {
                Group {
                    if let player { VideoPlayer(player: player) }
                    else { ProgressView("Montage laden") }
                }
                .frame(maxWidth: .infinity, minHeight: 180, idealHeight: 260, maxHeight: 360)
                .task(id: document) {
                    player?.pause()
                    player = nil
                    do {
                        let item = try await document.preview()
                        try Task.checkCancellation()
                        let fresh = AVPlayer(playerItem: item)
                        #if DEBUG
                        if let trial {
                            fresh.isMuted = true
                            trial.player = fresh
                        }
                        #endif
                        player = fresh
                        fresh.play()
                    } catch {
                        if !Task.isCancelled {
                            issue = error.localizedDescription
                            previewVisible = false
                        }
                    }
                }
                .onDisappear {
                    player?.pause()
                    player = nil
                    #if DEBUG
                    trial?.player = nil
                    #endif
                }
            }

            Group {
                if !document.clips.isEmpty {
                    strip
                    if let id = selected ?? document.clips.first?.id,
                       let index = document.clips.firstIndex(where: { $0.id == id }) {
                        controls(index: index, clip: document.clips[index])
                    }
                    #if DEBUG
                    if let trial, let target = testReplacement, selected == target {
                        Button("Gebruik scène 7", systemImage: "film") {
                            insert(trial.replacement, audio: false, replacing: target)
                            testReplacement = nil
                        }
                        .accessibilityIdentifier(trial.selector("scene7"))
                    }
                    #endif
                }
                HStack {
                    Button("Scène", systemImage: "plus") { choose() }
                    Button("Muziek", systemImage: "music.note") { choose(audio: true) }
                    if !sources.isEmpty {
                        Menu("Bronnen", systemImage: "photo.on.rectangle.angled") {
                            ForEach(sources, id: \.key) { source in
                                Button(source.name) {
                                    requestedSource = source.key
                                    refresh += 1
                                }
                            }
                        }
                        .fixedSize().help("Herstel een gegenereerde bron in deze montage")
                    }
                    if let music = document.music {
                        Text(music.name).lineLimit(1).truncationMode(.middle)
                        Button("Verwijder muziek", systemImage: "xmark.circle") { document.music = nil }
                            .labelStyle(.iconOnly)
                    }
                }
                Text(document.music == nil ? "Origineel geluid per scène" : "Muziek vervangt het scènegeluid en herhaalt tot het einde.")
                    .foregroundStyle(.secondary).font(.caption)
            }
            .disabled(!loaded || exportJob != nil)

            if !status.isEmpty {
                HStack {
                    Text(status.joined(separator: "\n")).font(.caption).foregroundStyle(.secondary)
                    Button("Ververs", systemImage: "arrow.clockwise") { refresh += 1 }.labelStyle(.iconOnly)
                }
            }
            if let issue {
                Label(issue, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            }
            if let exported {
                Button("Toon gecontroleerde film in Finder", systemImage: "folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([exported])
                }
            }
        }
        .controlSize(.small)
        #if DEBUG
        .onChange(of: issue) { _, value in trial?.issue = value }
        .onChange(of: selected) { _, value in trial?.selected = value }
        .onChange(of: testReplacement) { _, value in trial?.choosing = value }
        #endif
        .onChange(of: document) { _, project in
            guard loaded else { return }
            exported = nil
            #if DEBUG
            if let trial { trial.project = project; return }
            #endif
            do { try project.save(run.id) } catch { issue = "Montage niet opgeslagen. " + error.localizedDescription }
        }
        .task(id: Watch(connection: connection, jobs: sources, revision: refresh)) {
            #if DEBUG
            if let trial {
                if !loaded {
                    document = trial.original
                    loaded = true
                    trial.project = document
                }
                return
            }
            #endif
            if !loaded {
                do { document = try StudioMontageProject.load(run.id); loaded = true }
                catch { issue = "De opgeslagen montage kan niet worden geopend."; return }
            }
            await observe()
        }
        .onDisappear { exportJob?.cancel() }
    }

    private var strip: some View {
        ScrollViewReader { reader in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 5) {
                    ForEach(document.clips) { clip in
                        Button { selected = clip.id } label: {
                            StudioMontageTile(clip: clip, active: (selected ?? document.clips.first?.id) == clip.id)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(clip.name), \(clip.duration, specifier: "%.1f") seconden")
                        #if DEBUG
                        .montageControl(trial?.clipSelector(clip.id))
                        #endif
                        .id(clip.id)
                    }
                }
                .padding(3)
            }
            .frame(height: 106)
            .onChange(of: selected) { _, id in if let id { reader.scrollTo(id) } }
        }
    }

    private func controls(index: Int, clip: StudioMontageClip) -> some View {
        HStack(spacing: 5) {
            Button("Naar links", systemImage: "chevron.left") {
                document.clips.swapAt(index, index - 1); selected = clip.id
            }.disabled(index == 0)
            Button("Naar rechts", systemImage: "chevron.right") {
                document.clips.swapAt(index, index + 1); selected = clip.id
            }.disabled(index + 1 == document.clips.count)
            TextField("Duur", value: Binding(get: { clip.duration }, set: { seconds in
                guard let i = document.clips.firstIndex(where: { $0.id == clip.id }), seconds.isFinite else { return }
                document.clips[i].duration = min(max(seconds, 0.1), clip.sourceDuration)
            }), format: .number.precision(.fractionLength(1)))
            .frame(width: 56).textFieldStyle(.roundedBorder).id(clip.id)
            Text("/ \(clip.sourceDuration, specifier: "%.1f") s").font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button("Dupliceer scène", systemImage: "plus.square.on.square") {
                var duplicate = clip
                duplicate.id = UUID()
                document.clips.insert(duplicate, at: index + 1)
                selected = duplicate.id
            }.help("Dupliceer scène")
            Button("Vervang scène", systemImage: "arrow.triangle.2.circlepath") { choose(replacing: clip.id) }
                .help("Vervang scène")
                #if DEBUG
                .montageControl(trial?.selector("replace"))
                #endif
            Button("Verwijder scène", systemImage: "trash") {
                document.clips.removeAll { $0.id == clip.id }
                selected = document.clips.first?.id
            }.help("Haal uit montage")
        }
        .labelStyle(.iconOnly)
    }

    private func choose(audio: Bool = false, replacing: UUID? = nil) {
        #if DEBUG
        if let trial {
            if replacing == trial.target { testReplacement = replacing }
            return
        }
        #endif
        let panel = NSOpenPanel()
        panel.allowedContentTypes = audio ? [.audio] : [.movie, .video]
        panel.allowsMultipleSelection = replacing == nil && !audio
        panel.canChooseDirectories = false
        panel.begin { response in
            guard response == .OK else { return }
            Task {
                issue = nil
                for file in panel.urls {
                    do {
                        let clip = try await StudioMontageClip.read(file, audio: audio)
                        insert(clip, audio: audio, replacing: replacing)
                    } catch { issue = error.localizedDescription }
                }
            }
        }
    }

    private func insert(_ clip: StudioMontageClip, audio: Bool, replacing: UUID?) {
        if audio { document.music = clip }
        else if let replacing { document.replace(replacing, with: clip) }
        else { document.clips.append(clip); selected = clip.id }
    }

    private func export() {
        #if DEBUG
        if let trial {
            do { export(to: try trial.destination(for: document)) }
            catch { issue = error.localizedDescription }
            return
        }
        #endif
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.nameFieldStringValue = "Montage.mp4"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            export(to: url)
        }
    }

    private func export(to url: URL) {
        let snapshot = document
        issue = nil
        exportJob = Task {
            defer { exportJob = nil }
            do {
                try await snapshot.export(to: url)
                exported = url
                #if DEBUG
                if let trial {
                    trial.exports.append(url)
                    return
                }
                #endif
                if !run.simulated {
                    try await store.publishFile(url, runID: run.id, nodeID: nil, final: true)
                }
            } catch {
                if !Task.isCancelled { issue = error.localizedDescription }
            }
        }
    }

    /// Poll existing job IDs only. Opening a montage can never submit a new generation.
    private func observe() async {
        while !Task.isCancelled {
            var pending = [String]()
            var retry = false
            for source in sources {
                let key = source.key
                if document.imported.contains(key), requestedSource != key {
                    // A cached movie can be evicted. Reacquire only clips still
                    // in the edit list, preserving deliberate removals.
                    let linked = (document.clips + [document.music].compactMap { $0 }).filter { $0.sourceJob == key }
                    if linked.allSatisfy({ FileManager.default.fileExists(atPath: $0.file.path) }) { continue }
                }
                let ref = source.reference
                do {
                    let file: URL
                    if let archive = source.archive {
                        // Synced files are resolved through this Mac's vault. A peer's
                        // generation store ID is never looked up on the local server.
                        guard source.available || requestedSource == key || archive.source == StudioSync.nodeID else {
                            pending.append("Kies ‘\(source.name)’ onder Bronnen om deze scène op te halen.")
                            continue
                        }
                        file = try await store.localFile(archive)
                    } else {
                    guard run.host == StudioSync.nodeID, let connection, let host = connection.baseURL.host,
                          ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host) else {
                        pending.append("Wacht op de Mac met de oorspronkelijke bron.")
                        continue
                    }
                    let client = NativGenerationClient(modality: ref.modality, connection: connection.bound(to: ref.storeID))
                    let job = try await client.job(id: ref.jobID)
                    try Task.checkCancellation()
                    guard job.jobID == ref.jobID, job.sessionID == ref.sessionID,
                          job.storeID == ref.storeID, job.modality == ref.modality else {
                        throw StudioProblem("Deze opdracht hoort bij een andere bibliotheek.")
                    }
                    guard job.state == .succeeded, let assetID = job.assetID else {
                        pending.append(source.name + " · " + GenerationPresentation.status(job))
                        if [.queued, .preparing, .running, .finalizing, .cancelRequested].contains(job.state) { retry = true }
                        continue
                    }
                    let media = try await client.asset(id: assetID)
                    guard !media.trashed, media.jobID == job.jobID, media.assetID == assetID,
                          media.modality == job.modality, media.storeID == ref.storeID else {
                        throw StudioProblem("Het bronbestand is verwijderd of gewijzigd.")
                    }
                    file = try await GenerationMediaCache.shared.acquire(asset: media, client: client)
                    }
                    let audio = ref.modality == .music
                    let clip = try await StudioMontageClip.read(file, audio: audio, title: source.name, job: key)
                    try Task.checkCancellation()
                    if exportJob != nil { retry = true; continue }
                    if audio {
                        if document.music == nil || document.music?.sourceJob == key || requestedSource == key {
                            document.music = clip
                        }
                    } else if document.clips.contains(where: { $0.sourceJob == key }) {
                        for item in document.clips where item.sourceJob == key {
                            document.replace(item.id, with: clip)
                        }
                    } else {
                        // Jobs can finish out of order. Insert before the first
                        // later scene, without reordering earlier user edits.
                        let preceding = Set(sources.prefix { $0.key != key }.map(\.key))
                        let index = document.clips.firstIndex { item in
                            item.sourceJob.map { !preceding.contains($0) } ?? false
                        } ?? document.clips.count
                        var initial = clip
                        if let duration = source.initialDuration { initial.duration = min(duration, clip.sourceDuration) }
                        document.clips.insert(initial, at: index)
                    }
                    if requestedSource == key { requestedSource = nil }
                    document.imported.insert(key)
                } catch {
                    if Task.isCancelled { return }
                    pending.append(source.name + " · " + error.localizedDescription)
                }
            }
            status = pending
            if !retry { return }
            try? await Task.sleep(for: .seconds(4))
        }
    }
}

#if DEBUG
private extension View {
    @ViewBuilder func montageControl(_ selector: String?) -> some View {
        if let selector { accessibilityIdentifier(selector) }
        else { self }
    }
}

extension StudioMontageQualification {
    func editor(using store: StudioStore) -> some View {
        // A private editing session with no generation jobs, networking or
        // publication. All clips have already been checked on this Mac.
        let version = StudioVersion(graph: StudioGraph(), reason: "Offline hermontage")
        let run = StudioRun(team: UUID(), version: version, input: "Noordzee",
                            host: StudioSync.nodeID, simulated: false)
        return StudioMontageEditor(run: run, store: store, connection: nil, trial: self)
    }
}
#endif

private struct StudioMontageTile: View {
    let clip: StudioMontageClip
    let active: Bool
    @State private var preview: CGImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ZStack(alignment: .bottomTrailing) {
                Color.black
                if let preview { Image(decorative: preview, scale: 1).resizable().scaledToFit() }
                Text("\(clip.duration, specifier: "%.1f") s")
                    .font(.caption.monospacedDigit()).padding(3).foregroundStyle(.white)
                    .background(.black.opacity(0.65)).padding(4)
            }.frame(width: 122, height: 68).clipShape(.rect(cornerRadius: 5))
            Text(clip.name).font(.caption).lineLimit(1).truncationMode(.middle)
        }
        .frame(width: 122).padding(4)
        .background(active ? Color.accentColor.opacity(0.15) : Color.secondary.opacity(0.07), in: .rect(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(active ? Color.accentColor : Color.clear, lineWidth: 2))
        .task(id: clip.file) {
            preview = nil
            guard let asset = try? StudioMontageClip.asset(clip.file) else { return }
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = .init(width: 280, height: 160)
            let frame = try? await generator.image(at: .zero)
            if !Task.isCancelled { preview = frame?.image }
        }
    }
}
