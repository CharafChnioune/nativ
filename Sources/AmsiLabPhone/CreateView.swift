import AVKit
import Photos
import PhotosUI
import SwiftUI

/// Pictures, music and video on the Mac, and pictures on the iPad itself.
struct CreateView: View {
    private enum Kind { case image, music, video }
    @State private var kind = Kind.image
    @State private var onDevice = false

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
                    case .image: ImageMaker(onDevice: $onDevice)
                    case .music: MediaMaker(modality: .music).id(GenerationModality.music)
                    case .video: MediaMaker(modality: .video).id(GenerationModality.video)
                    }
                }
                .padding()
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Theme.background)
            .safeAreaInset(edge: .bottom) { if kind != .image || !onDevice { Offline() } }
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

/// A photo from the library, scaled down as a chat photo is. It can be taken away again.
private struct PhotoField: View {
    let title: LocalizedStringKey
    @Binding var photo: Data?
    @State private var picking = false
    @State private var picked: PhotosPickerItem?

    var body: some View {
        HStack {
            if let photo, let image = UIImage(data: photo) {
                Image(uiImage: image).resizable().scaledToFill().frame(width: 64, height: 64).clipShape(RoundedRectangle(cornerRadius: 10))
                Button("Remove photo", systemImage: "xmark.circle") { self.photo = nil }
            } else {
                Button(title, systemImage: "photo") { picking = true }
            }
        }
        .buttonStyle(.bordered)
        .photosPicker(isPresented: $picking, selection: $picked, matching: .images)
        .onChange(of: picked) {
            guard let picked else { return }
            Task {
                if let data = try? await picked.loadTransferable(type: Data.self) { photo = UIImage(data: data)?.jpeg() }
                self.picked = nil
            }
        }
    }
}

private struct ImageMaker: View {
    @Binding var onDevice: Bool
    @Environment(Mac.self) private var mac
    @Environment(Local.self) private var local
    @Environment(\.scenePhase) private var phase
    @State private var model = ""
    /// The photo to change, as JPEG. Without one the page makes a new picture.
    @State private var photo: Data?
    @State private var shape = 0
    @State private var side = 1024
    /// 0 leaves the number of steps to the model.
    @State private var steps = 0
    @State private var prompt = ""
    @State private var made: UIImage?
    @State private var drawing: Task<Void, Never>?
    @State private var problem = ""
    @State private var saved = false
    @State private var saving = false

    /// True when the chosen model can change a picture it is given.
    private var edits: Bool { !onDevice && mac.pictures.first(where: { $0.id == model })?.edits == true }
    /// The photo to change, for a model that can.
    private var source: Data? { edits ? photo : nil }
    private var canDrawHere: Bool { Local.Kind.offered.contains(.picture) && local.ready.contains(.picture) }
    private var canDrawOnMac: Bool { mac.online == true && !mac.pictures.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if canDrawHere || onDevice {
                Picker("Draw on", selection: $onDevice) {
                    Text("This iPad").tag(true)
                    Text("Mac").tag(false)
                }
                .pickerStyle(.segmented)
                .disabled(drawing != nil)
                .onChange(of: onDevice) { problem = "" }
            }
            if !canDrawHere && Local.possible && Local.Kind.offered.contains(.picture) {
                Text("Get Bonsai in More → Settings → Models to make pictures on this iPad.").font(.footnote).foregroundStyle(.secondary)
            }
            if onDevice {
                Text("Bonsai trial · 512 × 512 · 4 steps").foregroundStyle(.secondary)
            } else if !mac.paired {
                Text("Connect a Mac to use its image models.").foregroundStyle(.secondary)
            } else if mac.pictures.isEmpty {
                if mac.online == true {
                    Text("No image model is installed on the Mac. Install one in Amsi Lab on the Mac, under Models.").foregroundStyle(.secondary)
                } else if mac.online == nil {
                    ProgressView()
                }
            } else {
                macOptions.disabled(drawing != nil)
            }
            if onDevice || !mac.pictures.isEmpty {
                PromptField(title: source == nil ? "Describe the picture" : "Describe what should change", text: $prompt)
                    .disabled(drawing != nil)
                HStack {
                    Button {
                        drawing = Task { await make() }
                    } label: {
                        if drawing != nil { ProgressView() } else if source == nil { Text("Make picture") } else { Text("Change photo") }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(drawing != nil || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !(onDevice ? canDrawHere : canDrawOnMac))
                    if let drawing, onDevice {
                        Button("Stop", role: .destructive) { drawing.cancel() }.buttonStyle(.bordered)
                    }
                }
            }
            if drawing != nil {
                Text(onDevice ? "This iPad is drawing. Keep the app open." : "The Mac is drawing. Keep the app open.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if !problem.isEmpty { Text(problem).font(.footnote).foregroundStyle(.red) }
            if let made {
                Image(uiImage: made).resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: 12))
                HStack {
                    Button(saved ? "Saved" : "Save to Photos", systemImage: saved ? "checkmark" : "square.and.arrow.down") {
                        Task { await save(made) }
                    }
                    .disabled(saved || saving)
                    ShareLink(item: Image(uiImage: made), preview: SharePreview(prompt, image: Image(uiImage: made)))
                }
                .buttonStyle(.bordered)
            }
        }
        // A local draft stays here when a Mac comes back or the model is removed. Only the user can choose the Mac.
        .onChange(of: canDrawHere && !canDrawOnMac, initial: true) {
            if canDrawHere && !canDrawOnMac && drawing == nil && prompt.isEmpty && photo == nil { onDevice = true }
        }
        .onChange(of: phase) { if phase == .background && onDevice { drawing?.cancel() } }
        .onDisappear { if onDevice { drawing?.cancel() } }
    }

    private func save(_ image: UIImage) async {
        guard !saving else { return }
        saving = true
        defer { saving = false }
        do {
            guard await PHPhotoLibrary.requestAuthorization(for: .addOnly) == .authorized else { throw PHPhotosError(.accessUserDenied) }
            try await PHPhotoLibrary.shared().performChanges { _ = PHAssetChangeRequest.creationRequestForAsset(from: image) }
            if made === image { saved = true }
        } catch {
            problem = error.localizedDescription
        }
    }

    @ViewBuilder private var macOptions: some View {
        Picker("Model", selection: $model) { ForEach(mac.pictures) { Text($0.name).tag($0.id) } }
            .onChange(of: mac.pictures, initial: true) {
                if !mac.pictures.contains(where: { $0.id == model }) {
                    model = mac.pictures.first { $0.id == mac.picture }?.id ?? mac.pictures.first?.id ?? ""
                }
            }
        Picker("Shape", selection: $shape) {
            Text("Square").tag(0)
            Text("Portrait").tag(1)
            Text("Landscape").tag(2)
        }
        .pickerStyle(.segmented)
        Picker("Size", selection: $side) { ForEach([512, 768, 1024, 1536, 2048], id: \.self) { Text(verbatim: "\($0) px").tag($0) } }
            .pickerStyle(.segmented)
        Stepper(value: $steps, in: 0...100) {
            if steps == 0 { Text("Steps: automatic") } else { Text("Steps: \(steps)") }
        }
        if edits { PhotoField(title: "Add a photo", photo: $photo) }
    }

    private func make() async {
        problem = ""
        defer { drawing = nil }
        if onDevice {
            do {
                let result = try await local.picture(prompt)
                try Task.checkCancellation()
                guard let image = UIImage(data: result.png) else { throw CocoaError(.fileReadCorruptFile) }
                (made, saved) = (image, false)
            } catch {
                if !Task.isCancelled { problem = error.localizedDescription }
            }
            return
        }
        // The chosen size is the longest side; the other side of a portrait or a landscape is three quarters of it.
        let short = side * 3 / 4
        let size = [(side, side), (short, side), (side, short)][shape]
        do {
            let asked = steps == 0 ? nil : steps
            let answer: Data?
            if let source {
                answer = try await mac.picture(MLXImageEditRequest(model: model, prompt: prompt, image: ["data:image/jpeg;base64," + source.base64EncodedString()],
                                                                   width: size.0, height: size.1, steps: asked))
            } else {
                answer = try await mac.picture(MLXImageGenerationRequest(model: model, prompt: prompt, width: size.0, height: size.1, steps: asked))
            }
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
    /// The length the user chose, in seconds. Nil is the model's own length.
    @State private var seconds: Double?
    /// The photo a film starts from, as JPEG.
    @State private var photo: Data?
    @State private var job: GenerationJob?
    @State private var player: AVPlayer?
    @State private var file: URL?
    @State private var working = false
    @State private var loaded = false
    @State private var problem = ""

    private var chosen: GenerationProfile? { profiles.first { $0.id == profile } }

    /// The lengths the chosen music model takes, in seconds. Nil for a film, and for a model that reads the length from the description.
    private var lengths: ClosedRange<Double>? {
        guard modality == .music, let duration = chosen?.capabilities["duration"]?.objectValue, duration["semantics"]?.stringValue != "prompt_only",
              let least = duration["minimum"]?.numberValue, let most = duration["maximum"]?.numberValue, least <= most else { return nil }
        return least...most
    }

    /// True for a video model that makes a film from a picture.
    private var starts: Bool { modality == .video && chosen?.capabilities["operations"]?.arrayValue?.contains(.string("image_to_video")) == true }

    /// The length to ask for: the user's choice, else the model's own, within what the model takes.
    private var length: Double? {
        guard let lengths else { return nil }
        return min(max(seconds ?? chosen?.defaults["duration_seconds"]?.numberValue ?? 30, lengths.lowerBound), lengths.upperBound)
    }

    var body: some View {
        Group {
            if !mac.paired {
                Text("Connect a Mac to make music and films.").foregroundStyle(.secondary)
            } else if profiles.isEmpty {
                if loaded {
                    Text(modality == .music ? "No music model is ready on the Mac. Set one up in Amsi Lab on the Mac, under Music."
                                            : "No video model is ready on the Mac. Set one up in Amsi Lab on the Mac, under Video.")
                        .foregroundStyle(.secondary)
                } else if problem.isEmpty && mac.online != false {
                    ProgressView()
                }
            } else {
                // Another model starts at its own length, as on the Mac's page.
                Picker("Model", selection: $profile) { ForEach(profiles) { Text($0.displayName).tag($0.id) } }
                    .onChange(of: profile) { seconds = nil }
                PromptField(title: modality == .music ? "Describe the music" : "Describe the film", text: $prompt)
                if modality == .music, chosen?.capabilities["lyrics"]?.boolValue == true {
                    PromptField(title: "Lyrics (leave empty for music without a voice)", text: $lyrics)
                }
                if starts {
                    // The photo is put in the Mac's video library: that takes the phone's signature.
                    PhotoField(title: "Start from a photo", photo: $photo).disabled(!mac.hands)
                    if !mac.hands { Text("A photo is put on the Mac: scan a new code there first.").font(.footnote).foregroundStyle(.secondary) }
                }
                if let lengths, let length {
                    // Steps of five seconds, on the fives, between the model's shortest and longest.
                    Stepper {
                        Text("Length: \(Int(length)) seconds")
                    } onIncrement: {
                        seconds = min(lengths.upperBound, (length / 5).rounded(.down) * 5 + 5)
                    } onDecrement: {
                        seconds = max(lengths.lowerBound, (length / 5).rounded(.up) * 5 - 5)
                    }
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
        let frame = starts ? photo : nil
        // Not a film without the photo that is shown: the user is told what stands in the way.
        guard frame == nil || mac.hands else { return problem = String(localized: "A photo is put on the Mac: scan a new code there first.") }
        // The fields the Mac's own page sends, with the model's defaults for what this page does not ask.
        var request: [String: GenerationJSONValue] = ["model": .string(chosen.id), "prompt": .string(prompt), "allow_remote": .bool(false)]
        if modality == .music {
            let sung = chosen.capabilities["lyrics"]?.boolValue == true && !lyrics.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            request["instrumental"] = .bool(!sung)
            if sung { request["lyrics"] = .string(lyrics) }
            if let length { request["duration_seconds"] = .number(length) }
            if let format = chosen.defaults["output_format"] { request["output_format"] = format }
        } else {
            request["operation"] = .string(frame == nil ? "text_to_video" : "image_to_video")
            request["output_preset"] = .string(chosen.defaults["output_preset"]?.stringValue ?? "")
            request["audio_mode"] = .string(chosen.defaults["audio_mode"]?.stringValue ?? "silent")
            if let duration = chosen.defaults["duration"]?.numberValue { request["duration"] = .integer(Int64(duration)) }
        }
        do {
            if let frame {
                // The Mac takes the photo into its video library and names it; the job carries that name. The photo fills the frame.
                guard let input = try await mac.json("POST", "/mac/video/input", ["data": frame.base64EncodedString()], signed: true)["input"] as? String else {
                    throw MacError(status: 0, message: String(localized: "The Mac did not answer."))
                }
                request["inputs"] = .array([.object(["input_id": .string(input), "role": .string("first_frame"),
                                                     "transform": .object(["version": .integer(1), "fit_policy": .string("crop"), "crop": .null,
                                                                           "background": .string("#000000")])])])
            }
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
