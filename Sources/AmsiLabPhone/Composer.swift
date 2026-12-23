import PhotosUI
import SwiftUI

/// A file the user picked to send along.
struct PickedFile: Identifiable, Equatable {
    let id = UUID()
    let name: String
    let data: Data
}

/// The Mac app's composer in a phone's width: the field in a rounded box, with a photo, the microphone and the
/// round send button.
struct Composer: View {
    @Binding var text: String
    @Binding var photo: Data?
    /// Files to send along, on a page that takes them: a chat of the Mac.
    var files: Binding<[PickedFile]>?
    let placeholder: LocalizedStringKey
    let busy: Bool
    /// The keyboard goes away after a send: for a task, where the screen is what the user watches next.
    var closes = false
    var deviceOnly = false
    /// What the microphone recorded, as WAV. The page decides what the Mac does with it.
    let said: (Data) async -> Void
    let send: () -> Void
    let stop: () -> Void

    @Environment(Workspace.self) private var workspace
    @Environment(Mac.self) private var mac
    @Environment(\.composerWidth) private var width
    private var wide: Bool { width >= 800 }
    @Environment(Player.self) private var player
    @State private var recorder = Recorder()
    @State private var listening = false
    @State private var picking = false
    @State private var picked: PhotosPickerItem?
    @State private var camera = false
    @State private var denied = false
    @State private var browsing = false
    @State private var refused = ""
    @FocusState private var typing: Bool

    private var empty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && photo == nil && files?.wrappedValue.isEmpty != false }

    var body: some View {
        VStack(spacing: -6) {
            if !closes {
                HStack(spacing: 8) {
                    if deviceOnly {
                        Label("On this device", systemImage: "cpu")
                        Spacer(minLength: 4)
                        Text(verbatim: "Qwen3.5 2B")
                    } else {
                        Label(workspace.project.isEmpty ? String(localized: "No project") : workspace.project, systemImage: "folder")
                            .frame(maxWidth: 180, alignment: .leading)
                        Spacer(minLength: 4)
                        if !wide { ModelMenu() }
                    }
                }
                .font(.footnote.weight(.medium))
                .lineLimit(1)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14)
                .frame(minHeight: 40)
                .padding(.bottom, 6)
                .background(Theme.panel, in: RoundedRectangle(cornerRadius: 12))
                .frame(maxWidth: 648)
                .padding(.horizontal, 12)
            }
            field
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .frame(maxWidth: 894)
        .frame(maxWidth: .infinity)
        .onDisappear { _ = recorder.stop() }
        .photosPicker(isPresented: $picking, selection: $picked, matching: .images)
        .onChange(of: picked) {
            guard let picked else { return }
            Task {
                if let data = try? await picked.loadTransferable(type: Data.self) { photo = UIImage(data: data)?.jpeg() }
                self.picked = nil
            }
        }
        .fullScreenCover(isPresented: $camera) {
            Camera { image in
                camera = false
                if let image { photo = image.jpeg() }
            }
            .ignoresSafeArea()
        }
        .alert("Allow the microphone for Amsi Lab in Settings to speak.", isPresented: $denied) { Button("OK") {} }
        .fileImporter(isPresented: $browsing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard let files, case .success(let urls) = result else { return }
            // One request to the Mac holds 32 MB, and base64 makes every file a third larger. The Mac takes eight files.
            @MainActor func fits(_ bytes: Int) -> Bool {
                files.wrappedValue.count + (photo == nil ? 0 : 1) < 8 && files.wrappedValue.reduce(bytes) { $0 + $1.data.count } <= 20_000_000
            }
            for url in urls {
                let allowed = url.startAccessingSecurityScopedResource()
                defer { if allowed { url.stopAccessingSecurityScopedResource() } }
                // The size first: reading a film of gigabytes to find it too large would stall the app.
                guard fits((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) else {
                    refused = url.lastPathComponent
                    continue
                }
                guard let data = try? Data(contentsOf: url) else { continue }
                guard fits(data.count) else {
                    refused = url.lastPathComponent
                    continue
                }
                files.wrappedValue.append(PickedFile(name: url.lastPathComponent, data: data))
            }
        }
        .alert("“\(refused)” does not fit. A message takes eight files, 20 MB together.", isPresented: Binding(get: { !refused.isEmpty }, set: { if !$0 { refused = "" } })) {
            Button("OK") {}
        }
    }

    private var field: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let photo, let image = UIImage(data: photo) {
                Image(uiImage: image).resizable().scaledToFill().frame(width: 64, height: 64).clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(alignment: .topTrailing) {
                        Button { self.photo = nil } label: { Image(systemName: "xmark.circle.fill").symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.6)) }
                            .accessibilityLabel("Remove photo")
                            .offset(x: 6, y: -6)
                    }
            }
            if let files, !files.wrappedValue.isEmpty {
                ForEach(files.wrappedValue) { file in
                    HStack(spacing: 6) {
                        Image(systemName: "doc").accessibilityHidden(true)
                        Text(verbatim: file.name).lineLimit(1)
                        Button { files.wrappedValue.removeAll { $0.id == file.id } } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                            .accessibilityLabel("Remove \(file.name)")
                    }
                    .font(.footnote)
                }
            }
            TextField(placeholder, text: $text, axis: .vertical)
                .lineLimit(1...6)
                .focused($typing)
                .padding(.horizontal, 10)
                .padding(.top, 8)
                .accessibilityIdentifier("message")
            HStack(spacing: 0) {
                Menu {
                    if UIImagePickerController.isSourceTypeAvailable(.camera) {
                        Button("Take Photo", systemImage: "camera") { camera = true }
                    }
                    Button("Choose Photo", systemImage: "photo.on.rectangle") { picking = true }
                    if files != nil { Button("Choose File", systemImage: "folder") { browsing = true } }
                } label: {
                    Image(systemName: "plus").font(.system(size: 17, weight: .medium)).frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel(files == nil ? "Add a photo" : "Add a photo or a file")
                .foregroundStyle(.primary)
                Button {
                    Task { await talk() }
                } label: {
                    Image(systemName: recorder.recording ? "stop.circle.fill" : "mic").font(.system(size: 17, weight: .medium))
                        .foregroundStyle(recorder.recording ? Color.red : Color.primary).frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .disabled(listening)
                .accessibilityLabel(recorder.recording ? "Stop recording" : "Speak")
                if listening {
                    ProgressView().padding(.horizontal, 8)
                } else if !closes && (mac.paired || Local.Kind.offered.contains(.picture)) {
                    WorkspaceModes(compact: true)
                    if wide && mac.paired {
                        Button { workspace.select(.amsi) } label: {
                            Image(systemName: "hand.raised").frame(width: 44, height: 44)
                        }
                        .accessibilityLabel("Amsi")
                    }
                }
                Spacer(minLength: 4)
                if wide && !deviceOnly && !closes {
                    ModelMenu().font(.footnote.weight(.medium)).frame(maxWidth: 240, alignment: .trailing)
                }
                Button {
                    if busy { stop() } else { send() }
                    if closes { typing = false }
                } label: {
                    Image(systemName: busy ? "stop.fill" : "arrow.up").font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                        .frame(width: 32, height: 32).background(busy || !empty ? Color.accentColor : Color.gray.opacity(0.4), in: Circle())
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .disabled(!busy && empty)
                .accessibilityLabel(busy ? "Stop" : "Send")
            }
        }
        .buttonStyle(.plain)
        .padding(6)
        .background(Theme.panel, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Theme.line, lineWidth: 0.75))
    }

    private func talk() async {
        if recorder.recording {
            guard let wav = recorder.stop() else { return }
            listening = true
            await said(wav)
            listening = false
        } else {
            player.stop()
            let started = closes ? await recorder.start() : await recorder.start(onEnd: { await talk() })
            if !started { denied = true }
        }
    }
}

private struct Camera: UIViewControllerRepresentable {
    let taken: (UIImage?) -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(taken: taken) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let taken: (UIImage?) -> Void
        init(taken: @escaping (UIImage?) -> Void) { self.taken = taken }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            taken(info[.originalImage] as? UIImage)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { taken(nil) }
    }
}

extension UIImage {
    /// A JPEG of at most 1280 points on its long side and under 2 MB: what the Mac's door takes as a photo.
    func jpeg() -> Data? {
        let scale = min(1, 1280 / max(size.width, size.height, 1))
        let target = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let drawn = UIGraphicsImageRenderer(size: target, format: format).image { _ in draw(in: CGRect(origin: .zero, size: target)) }
        return [0.8, 0.6, 0.4, 0.2].lazy.compactMap { drawn.jpegData(compressionQuality: $0) }.first { $0.count < 2_000_000 }
    }
}
