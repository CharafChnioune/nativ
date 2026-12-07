import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Developer card for the speaker-name readers. Meeting apps change their windows
/// between versions and languages; a saved window is what a reader is corrected from.
struct MeetingSnapshotPanel: View {
    @State private var countdown: Int?
    @State private var masksText = true
    @State private var status: String?
    @State private var evidence = MeetingObservationSession.lastEvidence

    private let reader = MeetingAXReader()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Meeting window", systemImage: "person.wave.2.fill").font(.headline)
            Text("Saves what Amsi Nativ can read of the frontmost window as a JSON file, so the readers for speaker names can be corrected for your version and language of Teams, Meet or Zoom. The file contains everything visible in that window.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Toggle("Mask letters and digits (keeps the structure, hides names and text)", isOn: $masksText)
            HStack(spacing: 10) {
                Button {
                    capture()
                } label: {
                    if let countdown {
                        Text("Capturing in \(countdown) s…")
                    } else {
                        Text("Capture the frontmost window in 5 s")
                    }
                }
                .disabled(countdown != nil)
                if let status {
                    Text(status).font(.caption).foregroundStyle(.secondary)
                }
            }

            Divider()
            if let evidence {
                Text("Last recording: \(evidence.sources.map { "\($0.appName) (\($0.provider))" }.joined(separator: ", ")) · \(evidence.roster.count) names · \(evidence.speaking.count) speaking moments · \(evidence.captions.count) caption lines\(evidence.notes.isEmpty ? "" : " · " + evidence.notes.map(\.rawValue).joined(separator: ", "))")
                    .font(.caption).foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Button("Copy last evidence as JSON") { copy(evidence) }
                    .controlSize(.small)
            } else {
                Text("No meeting window has been read during a recording since Amsi Nativ started.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(nsColor: .separatorColor), lineWidth: 0.5))
        .onAppear { evidence = MeetingObservationSession.lastEvidence }
    }

    private func copy(_ evidence: MeetingEvidence) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(evidence), let text = String(data: data, encoding: .utf8) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func capture() {
        Task { @MainActor in
            for remaining in (1...5).reversed() {
                countdown = remaining
                try? await Task.sleep(for: .seconds(1))
            }
            countdown = nil
            guard MeetingAccessibilityAccess.isGranted else {
                status = String(localized: "Allow Amsi Nativ under Accessibility first.")
                return
            }
            guard let application = NSWorkspace.shared.frontmostApplication,
                  application.processIdentifier != ProcessInfo.processInfo.processIdentifier,
                  let bundleID = application.bundleIdentifier else {
                status = String(localized: "Bring the meeting window to the front during the countdown.")
                return
            }
            status = String(localized: "Reading \(application.localizedName ?? bundleID)…")
            let engine = MeetingHost.app(bundleID: bundleID)?.engine ?? .native
            var attribute: String?
            if engine == .chromium || engine == .electron {
                attribute = await reader.enableWebAccessibility(processID: application.processIdentifier, engine: engine)
                // Browsers build the page's tree a moment after being asked.
                try? await Task.sleep(for: .seconds(2.5))
            }
            let scan = await reader.scan(processID: application.processIdentifier, windowTitle: nil, path: nil, limits: .snapshot)
            await reader.restoreWebAccessibility(keepForAssistiveTechnology: NSWorkspace.shared.isVoiceOverEnabled)
            guard let tree = scan.tree else {
                status = String(localized: "The window could not be read.")
                return
            }
            let address = tree.first { $0.role == "AXWebArea" && $0.url != nil }?.url
            let candidate = MeetingWindowCandidate(processID: application.processIdentifier, bundleID: bundleID,
                                                   title: tree.title, address: address, usesMicrophone: true)
            let target = MeetingLocator.target(for: candidate, overrides: MeetingNamingPreferences.debugProviderOverride)
            let reading = target.flatMap { MeetingProvider.named($0.provider) }?.parse(tree)
            let version = Bundle(url: application.bundleURL ?? URL(fileURLWithPath: "/"))?
                .infoDictionary?["CFBundleShortVersionString"] as? String
            let snapshot = MeetingUISnapshot(
                bundleID: bundleID, appVersion: version, systemVersion: ProcessInfo.processInfo.operatingSystemVersionString,
                locales: Array(Locale.preferredLanguages.prefix(3)), host: target?.host ?? address, provider: target?.provider,
                webAccessibility: attribute, nodeCount: scan.nodes, truncated: scan.truncated, seconds: scan.seconds,
                masked: masksText, tree: masksText ? tree.maskingText() : tree)
            save(snapshot, summary: reading)
        }
    }

    private func save(_ snapshot: MeetingUISnapshot, summary reading: MeetingReading?) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "meeting-window-\(snapshot.provider ?? "unknown").json"
        guard panel.runModal() == .OK, let url = panel.url else {
            status = nil
            return
        }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(snapshot).write(to: url, options: .atomic)
            let seen = reading.map {
                String(localized: "The \(snapshot.provider ?? "generic") reader saw \($0.roster.count) participants, \($0.speaking.count) speaking, \($0.captions.count) caption lines.")
            } ?? String(localized: "No reader recognised this window as a meeting.")
            status = String(localized: "Saved \(snapshot.nodeCount ?? 0) elements. \(seen)")
        } catch {
            status = error.localizedDescription
        }
    }
}
