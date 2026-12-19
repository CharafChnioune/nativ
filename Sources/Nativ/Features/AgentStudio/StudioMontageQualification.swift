#if DEBUG
import AppKit
import AVFoundation
import SwiftUI

/// The explicit offline trial hosts the same editor inside Amsi's existing
/// window. It substitutes only the open/save destinations. The preview,
/// replacement and both renders are triggered by the real editor buttons.
@MainActor
final class StudioMontageQualification {
    let original: StudioMontageProject
    let replacement: StudioMontageClip
    private let first: URL
    private let second: URL
    private let output: URL
    private let id: String
    private var trace: [String] = []

    var project: StudioMontageProject?
    var selected: UUID?
    var choosing: UUID?
    weak var player: AVPlayer?
    var issue: String?
    var exports: [URL] = []
    var target: UUID { original.clips[2].id }

    init(original: StudioMontageProject, replacement: StudioMontageClip, first: URL, second: URL) {
        self.original = original
        self.replacement = replacement
        self.first = first
        self.second = second
        output = first.deletingLastPathComponent()
        id = output.deletingLastPathComponent().lastPathComponent
    }

    private var alternative: StudioMontageProject {
        var copy = original
        copy.replace(target, with: replacement)
        return copy
    }

    func selector(_ action: String) -> String { "studio.montage.\(id).\(action)" }
    func clipSelector(_ clip: UUID) -> String? { clip == target ? selector("scene3") : nil }

    func destination(for snapshot: StudioMontageProject) throws -> URL {
        let file: URL
        if exports.isEmpty, snapshot == original { file = first }
        else if exports == [first], snapshot == alternative { file = second }
        else { throw StudioProblem("De montage wijkt af van het afgesproken proefproject.") }
        guard !FileManager.default.fileExists(atPath: file.path) else {
            throw StudioProblem("De film is al opgeslagen. Er wordt niets overschreven.")
        }
        return file
    }

    func run(using store: StudioStore) async throws -> StudioMontageProject {
        let root = store.url.deletingLastPathComponent().appending(path: "Qualification")
        let folder = root.appending(path: id).appending(path: "creative")
        guard CommandLine.arguments.contains("--amsi-studio-offline-edit"),
              id.range(of: #"\A[0-9A-F]{8}\z"#, options: .regularExpression) != nil,
              output.resolvingSymlinksInPath().path == folder.standardizedFileURL.path,
              first.path == folder.appending(path: "Noordzee.mp4").path,
              second.path == folder.appending(path: "Noordzee-alternatief.mp4").path,
              original.clips.count == 6, original.seconds == 30, original.music != nil,
              replacement.file.path == root.appending(path: "CreativeSource/scene7.mp4").path,
              NativSystemPermissionController.hasAccessibilityAccess(),
              let window = NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }),
              window.attachedSheet == nil, let content = window.contentView,
              content.bounds.width >= 580, content.bounds.height >= 480 else {
            throw StudioProblem("Controleer de bronset, de proefmap, Toegankelijkheid en de grootte van het Amsi-venster.")
        }
        try await StudioQualification.foreground(window)
        let isolated = StudioStore(url: output.appending(path: "offline-edit.json"))
        let view = NSHostingView(rootView: editor(using: isolated)
            .padding(24).padding(.top, 18)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(.background))
        view.frame = content.bounds
        view.autoresizingMask = [.width, .height]
        content.addSubview(view, positioned: .above, relativeTo: nil)
        defer { player?.pause(); view.removeFromSuperview() }
        func ensureVisible() throws {
            guard view.window === window, window.isKeyWindow, window.isVisible, window.attachedSheet == nil,
                  !view.isHiddenOrHasHiddenAncestor,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier
            else { throw ComputerActionError.stale }
            if let issue { throw StudioProblem(issue) }
        }
        func record(_ event: String) throws {
            trace.append(Date.now.ISO8601Format() + " · " + event)
            try JSONEncoder().encode(trace).write(to: output.appending(path: "editor.json"), options: .atomic)
        }
        func press(_ action: String) async throws {
            try ensureVisible()
            try await StudioQualification.press(selector(action), in: view)
            try record("AXPress · " + selector(action))
        }
        func wait(_ description: String, seconds: Int = 10, until ready: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(seconds)
            repeat {
                try await Task.sleep(for: .milliseconds(150))
                try ensureVisible()
                if ready() { return }
            } while .now < deadline
            throw StudioProblem("Montage reageerde niet op \(description).")
        }
        func previewAndExport(_ file: URL) async throws {
            try await press("preview")
            try await wait("voorvertoning van scène 3", seconds: 45) {
                guard let player, player.currentItem?.status == .readyToPlay, player.timeControlStatus == .playing else {
                    return false
                }
                return (10.3..<15).contains(player.currentTime().seconds)
            }
            guard let player else { throw ComputerActionError.stale }
            try record("AVPlayer · \(player.currentTime().seconds) s · \(file.lastPathComponent)")
            try await press("preview")
            try await wait("sluiten van de voorvertoning") { self.player == nil && player.rate == 0 }
            try await press("export")
            try await wait("export van \(file.lastPathComponent)", seconds: 180) {
                exports.last == file && FileManager.default.fileExists(atPath: file.path)
            }
            try record("Export gereed · \(file.lastPathComponent)")
        }
        try await wait("openen van zes lokale scènes") { project == original }
        try await previewAndExport(first)
        try await press("scene3")
        try await wait("selectie van scène 3") { selected == target }
        try await press("replace")
        try await wait("openen van de bronkeuze") { choosing == target }
        try await press("scene7")
        try await wait("vervanging met scène 7") { project == alternative && choosing == nil }
        try await previewAndExport(second)
        guard exports == [first, second], let project, project == alternative else {
            throw StudioProblem("De beide montages zijn niet vanuit het proefproject geëxporteerd.")
        }
        return project
    }
}
#endif
