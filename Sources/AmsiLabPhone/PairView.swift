import AVFoundation
import SwiftUI
import VisionKit

/// The first page, and the sheet for a fresh code: scan the image that Amsi Lab shows on the Mac.
struct PairView: View {
    @Environment(Mac.self) private var mac
    @State private var camera = false
    @State private var link = ""
    @State private var working = false
    @State private var problem = ""
    /// Called after a pairing that worked.
    var done: () -> Void = {}
    var skip: (() -> Void)?

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Brand(size: 44).padding(.top, 28)
                Text("On your Mac, open the Amsi Lab menu in the menu bar and choose Connect Phone. Scan the code it shows.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                if camera {
                    Scanner { found in Task { await pair(found) } }
                        .aspectRatio(1, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                        .overlay { if working { ProgressView().controlSize(.large).tint(.white) } }
                } else {
                    // No camera to scan with (an iPad without one, a simulator, or the user said no): the link by hand.
                    TextField("Link from the Mac", text: $link, axis: .vertical)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .padding(12)
                        .panel()
                    Button("Connect") { Task { await pair(link) } }
                        .buttonStyle(.borderedProminent)
                        .disabled(link.isEmpty || working)
                }
                if let skip {
                    Button("Use without a Mac", action: skip).buttonStyle(.bordered).disabled(working)
                }
                if !problem.isEmpty { Text(problem).font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center) }
                Text("Your phone and your Mac must be on the same Tailscale network. Nothing leaves your own devices.")
                    .font(.footnote)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
            }
            .padding(24)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.background)
        .task {
            // A device that cannot scan is not asked for its camera. One that may not use it gets the field for the link.
            guard DataScannerViewController.isSupported, await AVCaptureDevice.requestAccess(for: .video) else { return }
            camera = DataScannerViewController.isAvailable
        }
    }

    private func pair(_ text: String) async {
        guard !working else { return }
        working = true
        defer { working = false }
        do {
            try await mac.pair(text)
            problem = ""
            done()
        } catch {
            problem = error.localizedDescription
        }
    }
}

private struct Scanner: UIViewControllerRepresentable {
    let found: (String) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        try? scanner.startScanning()
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(found: found) }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let found: (String) -> Void
        init(found: @escaping (String) -> Void) { self.found = found }

        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            for case .barcode(let code) in addedItems {
                if let text = code.payloadStringValue { found(text) }
            }
        }
    }
}
