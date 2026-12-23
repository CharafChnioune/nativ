import AVKit
import SwiftUI

/// Pictures, music and video, made by the models on the Mac.
struct CreateView: View {
    private enum Kind { case image, music, video }
    @State private var kind = Kind.image

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Picker("Kind", selection: $kind) {
                        Text("Image").tag(Kind.image)
                        Text("Music").tag(Kind.music)
                        Text("Video").tag(Kind.video)
                    }
                    .pickerStyle(.segmented)
                    switch kind {
                    case .image: ImageMaker()
                    case .music: MediaMaker(modality: .music).id(GenerationModality.music)
                    case .video: MediaMaker(modality: .video).id(GenerationModality.video)
                    }
                }
                .padding()
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Theme.background)
            .safeAreaInset(edge: .bottom) { Offline() }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .principal) { Wordmark() } }
        }
    }
}

private struct PromptField: View {
    let title: LocalizedStringKey
    @Binding var text: String

    var body: some View {
        TextField(title, text: $text, axis: .vertical).lineLimit(3...8).padding(12).panel()
    }
}

private struct ImageMaker: View {
    @Environment(Mac.self) private var mac
    @State private var model = ""
    @State private var shape = 0
    @State private var prompt = ""
    @State private var made: UIImage?
    @State private var working = false
    @State private var problem = ""
    @State private var saved = false

    var body: some View {
        if mac.pictures.isEmpty {
            Text("No image model is installed on the Mac. Install one in Amsi Lab on the Mac, under Models.").foregroundStyle(.secondary)
        } else {
            Picker("Model", selection: $model) { ForEach(mac.pictures) { Text($0.name).tag($0.id) } }
                .onAppear { if !mac.pictures.contains(where: { $0.id == model }) { model = mac.pictures.first { $0.id == mac.picture }?.id ?? mac.pictures[0].id } }
            Picker("Shape", selection: $shape) {
                Text("Square").tag(0)
                Text("Portrait").tag(1)
                Text("Landscape").tag(2)
            }
            .pickerStyle(.segmented)
            PromptField(title: "Describe the picture", text: $prompt)
            Button {
                Task { await make() }
            } label: {
                if working { ProgressView() } else { Text("Make picture") }
            }
            .buttonStyle(.borderedProminent)
            .disabled(working || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if working { Text("The Mac is drawing. Keep the app open.").font(.footnote).foregroundStyle(.secondary) }
            if !problem.isEmpty { Text(problem).font(.footnote).foregroundStyle(.red) }
            if let made {
                Image(uiImage: made).resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: 12))
                HStack {
                    Button(saved ? "Saved" : "Save to Photos", systemImage: saved ? "checkmark" : "square.and.arrow.down") {
                        UIImageWriteToSavedPhotosAlbum(made, nil, nil, nil)
                        saved = true
                    }
                    .disabled(saved)
                    ShareLink(item: Image(uiImage: made), preview: SharePreview(prompt, image: Image(uiImage: made)))
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private func make() async {
        working = true
        defer { working = false }
        let size = [(1024, 1024), (768, 1024), (1024, 768)][shape]
        do {
            let answer = try await mac.picture(MLXImageGenerationRequest(model: model, prompt: prompt, width: size.0, height: size.1))
            guard let image = answer.flatMap(UIImage.init) else {
                throw MacError(status: 0, message: String(localized: "The Mac sent no picture."))
            }
            (made, saved, problem) = (image, false, "")
        } catch {
            problem = error.localizedDescription
        }
    }
}

/// Music or video: a job on the Mac's own list, followed until its file can be fetched.
private struct MediaMaker: View {
    let modality: GenerationModality
    @Environment(Mac.self) private var mac
    @State private var profiles: [GenerationProfile] = []
    @State private var profile = ""
    @State private var store: String?
    @State private var prompt = ""
    @State private var lyrics = ""
    @State private var job: GenerationJob?
    @State private var player: AVPlayer?
    @State private var file: URL?
    @State private var working = false
    @State private var loaded = false
    @State private var problem = ""

    private var chosen: GenerationProfile? { profiles.first { $0.id == profile } }

    var body: some View {
        Group {
            if profiles.isEmpty {
                if loaded {
                    Text(modality == .music ? "No music model is ready on the Mac. Set one up in Amsi Lab on the Mac, under Music."
                                            : "No video model is ready on the Mac. Set one up in Amsi Lab on the Mac, under Video.")
                        .foregroundStyle(.secondary)
                } else if problem.isEmpty {
                    ProgressView()
                }
            } else {
                Picker("Model", selection: $profile) { ForEach(profiles) { Text($0.displayName).tag($0.id) } }
                PromptField(title: modality == .music ? "Describe the music" : "Describe the film", text: $prompt)
                if modality == .music, chosen?.capabilities["lyrics"]?.boolValue == true {
                    PromptField(title: "Lyrics (leave empty for music without a voice)", text: $lyrics)
                }
                HStack {
                    Button {
                        Task { await make() }
                    } label: {
                        if working { ProgressView() } else { Text(modality == .music ? "Make music" : "Make film") }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(working || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if working, let job {
                        Button("Stop", role: .destructive) { Task { _ = try? await mac.generation(modality, store: store)?.cancel(jobID: job.jobID) } }
                            .buttonStyle(.bordered)
                    }
                }
                if working, let job {
                    ProgressView(value: min(max(job.progress ?? 0, 0), 1)) { Text(job.stage).font(.footnote).foregroundStyle(.secondary) }
                    Text("The Mac goes on when you leave this page. The result is also in Amsi Lab on the Mac.").font(.footnote).foregroundStyle(.secondary)
                }
            }
            if !problem.isEmpty { Text(problem).font(.footnote).foregroundStyle(.red) }
            if let player, let file {
                VideoPlayer(player: player).frame(height: modality == .music ? 90 : 240).clipShape(RoundedRectangle(cornerRadius: 12))
                ShareLink(item: file).buttonStyle(.bordered)
            }
        }
        .task(id: mac.online) { await load() }
    }

    private func load() async {
        guard mac.online == true, let client = mac.generation(modality) else { return }
        do {
            store = try await client.info().storeID
            profiles = try await client.models().filter { $0.readiness == "ready" }
            if chosen == nil { profile = profiles.first?.id ?? "" }
            (loaded, problem) = (true, "")
        } catch {
            problem = error.localizedDescription
        }
    }

    private func make() async {
        guard let store, let client = mac.generation(modality, store: store), let chosen else { return }
        working = true
        defer { working = false }
        (problem, player, file) = ("", nil, nil)
        // The fields the Mac's own page sends, with the model's defaults for what this page does not ask.
        var request: [String: GenerationJSONValue] = ["model": .string(chosen.id), "prompt": .string(prompt), "allow_remote": .bool(false)]
        if modality == .music {
            let sung = chosen.capabilities["lyrics"]?.boolValue == true && !lyrics.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            request["instrumental"] = .bool(!sung)
            if sung { request["lyrics"] = .string(lyrics) }
            if let semantics = chosen.capabilities["duration"]?.objectValue?["semantics"]?.stringValue, semantics != "prompt_only" {
                request["duration_seconds"] = .number(chosen.defaults["duration_seconds"]?.numberValue ?? 30)
            }
            if let format = chosen.defaults["output_format"] { request["output_format"] = format }
        } else {
            request["operation"] = .string("text_to_video")
            request["output_preset"] = .string(chosen.defaults["output_preset"]?.stringValue ?? "")
            request["audio_mode"] = .string(chosen.defaults["audio_mode"]?.stringValue ?? "silent")
            if let duration = chosen.defaults["duration"]?.numberValue { request["duration"] = .integer(Int64(duration)) }
        }
        do {
            var current = try await client.submit(request, idempotencyKey: UUID().uuidString)
            job = current
            while !current.state.isTerminal {
                try await Task.sleep(for: .seconds(2))
                current = try await client.job(id: current.jobID)
                job = current
            }
            guard current.state == .succeeded, let asset = current.assetID else {
                throw MacError(status: 0, message: current.error?.message ?? String(localized: "The Mac did not finish it."))
            }
            // The Mac's name for the file is no path on this phone: only its ending is used, when it is a known one.
            let named = (try await client.asset(id: asset).filename as NSString).pathExtension.lowercased()
            let ending = ["mp3", "wav", "flac", "m4a", "ogg", "mp4", "mov"].contains(named) ? named : modality == .music ? "wav" : "mp4"
            let made = try await client.download(assetID: asset, to: URL.cachesDirectory.appendingPathComponent("Made").appendingPathComponent(UUID().uuidString + "." + ending))
            (file, player) = (made, AVPlayer(url: made))
        } catch {
            problem = error.localizedDescription
        }
    }
}
