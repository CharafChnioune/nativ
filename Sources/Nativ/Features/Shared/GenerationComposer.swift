import AppKit
import NativServerKit
import SwiftUI

struct GenerationComposer: View {
    @ObservedObject var viewModel: GenerationWorkspaceModel
    /// Why Generate is unavailable, named with its next step.
    let blocker: String?
    let onSetup: () -> Void
    @State private var advanced = false
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Menu {
                    ForEach(viewModel.library.profiles) { profile in
                        Button { viewModel.selectProfile(profile.id) } label: {
                            Text("\(profile.localizedName) · \(profile.deploymentLabel) · \(profile.readinessLabel)")
                        }
                    }
                    Divider()
                    Button("Manage providers and runtimes…", action: onSetup)
                } label: {
                    Text(viewModel.profile?.localizedName ?? String(localized: "Choose a model")).lineLimit(1)
                }
                Spacer()
                if let profile = viewModel.profile { Text(profile.deploymentLabel).font(.caption).foregroundStyle(.secondary) }
            }
            TextField(viewModel.modality == .music ? "Describe the music…" : "Describe the video…", text: $viewModel.prompt, axis: .vertical)
                .textFieldStyle(.plain).lineLimit(3...7).font(.body)
                .accessibilityLabel("Generation description")
            if viewModel.modality == .music { musicControls } else { videoControls }
            if let profile = viewModel.profile, profile.deployment != "local" {
                Toggle(viewModel.firstFrame == nil ? "Send this request to \(profile.deploymentLabel). Account charges may apply." : "Send this request and reference images to \(profile.deploymentLabel). Account charges may apply.", isOn: $viewModel.allowRemote)
                    .font(.caption)
            }
            // Selectable label text leaves the disclosure triangle without a name for VoiceOver.
            DisclosureGroup("Advanced", isExpanded: $advanced) { advancedControls.padding(.top, 8) }
                .font(.caption).textSelection(.disabled)
            HStack {
                // The composer stays on screen, so the reason Generate is unavailable is always findable.
                if let blocker {
                    Label { Text(blocker) } icon: { Image(systemName: "exclamationmark.circle").accessibilityHidden(true) }
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Button("Set up models and providers…", action: onSetup).font(.caption)
                }
                Spacer()
                Button { Task { await viewModel.submit() } } label: {
                    HStack(spacing: 7) {
                        if viewModel.isSubmitting { ProgressView().controlSize(.mini) }
                        Text(viewModel.isSubmitting ? "Submitting…" : "Generate")
                        Image(systemName: "arrow.up")
                    }
                }
                .buttonStyle(.borderedProminent).disabled(!viewModel.canSubmit)
                .keyboardShortcut(.return, modifiers: .command)
            }
        }
        .padding(16)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color(nsColor: .separatorColor), lineWidth: 0.5))
    }
    @ViewBuilder private var musicControls: some View {
        if viewModel.profile?.capabilities["vocals"]?.boolValue == true {
            Toggle(viewModel.profile?.capabilities["instrumental_semantics"]?.stringValue == "prompt_hint" ? "Instrumental preference (prompt hint)" : "Instrumental", isOn: $viewModel.instrumental).font(.callout)
            if !viewModel.instrumental, viewModel.profile?.capabilities["lyrics"]?.boolValue == true {
                TextField("Your lyrics", text: $viewModel.lyrics, axis: .vertical)
                    .textFieldStyle(.roundedBorder).lineLimit(3...8).accessibilityLabel("Manual lyrics, preserved exactly")
            }
        }
    }
    private var videoControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Picker("Operation", selection: $viewModel.operation) {
                    ForEach(viewModel.profile?.stringList("operations") ?? ["text_to_video", "image_to_video"], id: \.self) { operation in
                        Text(operation == "image_to_video" ? "Image to Video" : "Text to Video").tag(operation)
                    }
                }.labelsHidden()
                if viewModel.profile != nil {
                Picker("Preset", selection: $viewModel.outputPreset) {
                    ForEach(viewModel.availableOutputPresets, id: \.self) { preset in
                        Text(preset.replacingOccurrences(of: "-", with: " ").capitalized.uiLocalized).tag(preset)
                    }
                }.labelsHidden()
                Picker("Audio", selection: $viewModel.audioMode) {
                    ForEach(viewModel.profile?.stringList("audio_modes") ?? ["silent"], id: \.self) { mode in
                        Text(mode == "silent" ? "Silent" : "Native audio").tag(mode)
                    }
                }.labelsHidden()
                }
            }
            if let preset = viewModel.profile?.capabilities["presets"]?.objectValue?[viewModel.outputPreset]?.objectValue {
                Text(GenerationPresetDescription.label(preset)).font(.caption).foregroundStyle(.secondary)
                if viewModel.profile?.defaults["duration"] != nil { Text("Requested duration: \(viewModel.duration.formatted()) seconds").font(.caption).foregroundStyle(.secondary) }
            }
            if viewModel.operation == "image_to_video" {
                HStack(spacing: 10) {
                    reference(viewModel.firstFrame, label: String(localized: "First frame"), last: false)
                    if viewModel.profile?.stringList("input_roles").contains("last_frame") == true { reference(viewModel.lastFrame, label: String(localized: "Last frame"), last: true) }
                    Picker("Image fit", selection: $viewModel.fitPolicy) {
                        Text("Contain · black background").tag("contain")
                        Text("Crop · centered fill").tag("crop")
                    }.font(.caption)
                }
                Text("Prepare References uploads a private snapshot to your Amsi Nativ server and shows its exact provider-bound preview. Contain preserves the full image with black padding; Crop fills the frame with a centered crop. Neither stretches the image.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button(viewModel.isPreparingReferences ? "Preparing…" : viewModel.referencesArePrepared ? "Prepare References Again" : "Prepare References") {
                        Task { await viewModel.prepareReferences() }
                    }.disabled(viewModel.isPreparingReferences || viewModel.firstFrame == nil || viewModel.profile == nil || !viewModel.library.isConnected)
                    if viewModel.referencesArePrepared { Label("Canonical preview ready", systemImage: "checkmark.circle").font(.caption).foregroundStyle(.secondary) }
                }
            }
        }
    }
    private var previewAspect: Double {
        let values = viewModel.profile?.capabilities["presets"]?.objectValue?[viewModel.outputPreset]?.objectValue
        let width = values?["width"]?.numberValue ?? 1
        let height = values?["height"]?.numberValue ?? 1
        return width / max(1, height)
    }
    private func reference(_ url: URL?, label: String, last: Bool) -> some View {
        Button { viewModel.chooseImage(last: last) } label: {
            VStack(spacing: 4) {
                if let url {
                    GenerationInputPreview(url: viewModel.preparedReferences[last ? "last_frame" : "first_frame"]?.previewURL ?? url, aspect: previewAspect)
                } else { Image(systemName: "photo.badge.plus").frame(width: 80, height: 60) }
                Text(viewModel.preparedReferences[last ? "last_frame" : "first_frame"] == nil ? label : String(localized: "\(label) · Canonical")).font(.caption)
            }
        }.buttonStyle(.bordered)
    }
    @ViewBuilder private var advancedControls: some View {
        if viewModel.profile == nil && viewModel.library.profiles.isEmpty {
            Text("No models are available. Check the server connection and set up a provider to see advanced options.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button("Manage providers and runtimes…", action: onSetup)
        } else if viewModel.profile == nil {
            Text(viewModel.modality == .music
                 ? "Choose a model in the menu above to see the options it supports, such as duration, seed or tempo."
                 : "Choose a model in the menu above to see the options it supports, such as duration or seed.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        if let profile = viewModel.profile {
            if viewModel.modality == .music, let duration = profile.capabilities["duration"]?.objectValue, duration["semantics"]?.stringValue != "prompt_only" {
                HStack {
                    Text(duration["semantics"]?.stringValue == "exact" ? "Exact duration" : duration["semantics"]?.stringValue == "ceiling" ? "Maximum duration" : "Target duration")
                    TextField("Seconds", value: $viewModel.duration, format: .number).frame(width: 72)
                        .accessibilityLabel("Duration in seconds")
                    Text("seconds")
                }
            } else if viewModel.modality == .video, profile.defaults["duration"] != nil {
                if !viewModel.availableDurations.isEmpty {
                    Picker("Duration", selection: Binding(get: { Int64(exactly: viewModel.duration) ?? viewModel.availableDurations.first ?? 1 }, set: { viewModel.duration = Double($0) })) {
                        ForEach(viewModel.availableDurations, id: \.self) { seconds in Text("\(seconds) seconds").tag(seconds) }
                    }
                } else {
                    HStack { Text("Duration"); TextField("Seconds", value: $viewModel.duration, format: .number).frame(width: 72).accessibilityLabel("Duration in seconds"); Text("seconds") }
                }
            }
            if profile.capabilities["seed"]?.boolValue == true {
                HStack { Text("Seed"); TextField("Random", text: $viewModel.seedText).frame(width: 140).accessibilityLabel("Seed") }
            }
            if viewModel.modality == .music {
                let options = profile.stringList("options")
                if options.contains("bpm") {
                    HStack { Text("Tempo hint"); TextField("Automatic", text: $viewModel.bpmText).frame(width: 90).accessibilityLabel("Tempo hint in BPM"); Text("BPM · 30–300") }
                }
                if options.contains("key") {
                    HStack { Text("Key hint"); TextField("Automatic · e.g. C major", text: $viewModel.musicalKey).accessibilityLabel("Key hint") }
                }
                if options.contains("time_signature") {
                    Picker("Time signature hint", selection: $viewModel.timeSignature) {
                        Text("Automatic").tag("")
                        ForEach(["2", "3", "4", "6"], id: \.self) { value in Text(value).tag(value) }
                    }
                }
                if options.contains(where: { ["bpm", "key", "time_signature"].contains($0) }) {
                    Text("Musical hints guide generation; the resulting tempo, key and meter can vary.").foregroundStyle(.secondary)
                }
            }
            Text("Qualification: \(profile.qualification.uiLocalized). Requested settings and measured output are recorded separately.")
                .foregroundStyle(.secondary)
        }
    }
}

enum GenerationPresetDescription {
    static func label(_ preset: [String: GenerationJSONValue]) -> String {
        let width = preset["width"]?.numberValue.map { String(Int($0)) } ?? "?"
        let height = preset["height"]?.numberValue.map { String(Int($0)) } ?? "?"
        guard let frames = preset["frame_count"]?.numberValue, let fps = preset["fps"]?.numberValue, fps > 0 else { return String(localized: "\(width) × \(height) · timing determined by provider") }
        return String(localized: "\(width) × \(height) · \(Int(frames)) frames at \(Int(fps)) fps · approximately \(String(format: "%.2f", frames / fps)) seconds")
    }
}

/// Music manifests name each license; video manifests describe the component, its license and where to read it.
enum GenerationLicenseDescription {
    static func label(_ license: GenerationJSONValue) -> String? {
        if let name = license.stringValue { return name }
        guard let fields = license.objectValue,
              let name = (fields["component"] ?? fields["name"] ?? fields["id"])?.stringValue else { return nil }
        return [name, fields["spdx"]?.stringValue].compactMap { $0 }.joined(separator: " · ")
    }

    /// Only an https page is linked: the manifest comes from the server, which can be a remote one.
    static func source(_ license: GenerationJSONValue) -> URL? {
        guard let url = license.objectValue?["source"]?.stringValue.flatMap(URL.init(string:)), url.scheme == "https" else { return nil }
        return url
    }
}
