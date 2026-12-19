#if DEBUG
import AppKit
import SwiftUI

/// The signed trial hosts the production view in the main window, backed by an
/// isolated team. Only that team's UI identifiers can be pressed.
@MainActor
final class StudioReviewSurface {
    private struct Review: View {
        let store: StudioStore
        var body: some View {
            if let team = store.selectedTeam {
                StudioLearningView(store: store, team: team)
                    .padding(12)
                    .background(Color(nsColor: .windowBackgroundColor))
            }
        }
    }

    private let view: NSView
    private let window: NSWindow
    private let team: UUID

    init(store: StudioStore, team: UUID) async throws {
        guard store !== StudioStore.shared, store.selectedTeam?.id == team,
              store.selectedTeam?.pendingReview != nil,
              let window = NSApp.mainWindow ?? NSApp.windows.first(where: { $0.canBecomeMain && $0.isVisible }),
              let content = window.contentView, window.attachedSheet == nil else {
            throw StudioProblem("Geen vrij Amsi-venster voor de proefbeoordeling.")
        }
        try await StudioQualification.foreground(window)
        self.window = window
        self.team = team
        view = NSHostingView(rootView: Review(store: store))
        view.frame = content.bounds.insetBy(dx: 20, dy: 20)
        view.autoresizingMask = [.width, .height]
        content.addSubview(view, positioned: .above, relativeTo: nil)
    }

    func close() { view.removeFromSuperview() }

    func press(_ prefix: String, confirm: Bool = false) async throws {
        guard ["studio.review.apply.", "studio.restore.", "studio.restore.confirm."].contains(prefix),
              confirm == (prefix == "studio.restore.confirm.") else { throw ComputerActionError.stale }
        let identifier = prefix + team.uuidString
        for _ in 0..<24 {
            try await Task.sleep(for: .milliseconds(200))
            guard view.window === window, NSApp.isActive, window.isVisible else { throw ComputerActionError.stale }
            if confirm && window.attachedSheet == nil { continue }
            if !confirm && !window.isKeyWindow { throw ComputerActionError.stale }
            guard let root = confirm ? window.attachedSheet?.contentView : view else { continue }
            let pressed = try Self.performPress(identifier, in: root, sheet: confirm)
            if pressed {
                try await Task.sleep(for: .milliseconds(500))
                return
            }
        }
        throw StudioProblem("De knop \(identifier) is niet uniek gevonden of uitgeschakeld.")
    }

    // In-process AX calls synchronously render SwiftUI on the calling thread.
    // Stay on the main actor and search only this trial's view or its own sheet.
    fileprivate static func performPress(_ identifier: String, in root: NSView, sheet: Bool = false) throws -> Bool {
        guard root.window?.isVisible == true, !root.isHiddenOrHasHiddenAncestor else { return false }
        var pending = root.accessibilityChildren() ?? []
        var visited = Set<ObjectIdentifier>()
        var matches: [any NSAccessibilityProtocol] = []
        var labels = Set<String>()
        while let child = pending.popLast() {
            guard let item = child as? any NSAccessibilityProtocol,
                  visited.insert(ObjectIdentifier(item as AnyObject)).inserted else { continue }
            guard visited.count <= 2500 else { return false }
            let titles = [item.accessibilityLabel(), item.accessibilityTitle(), item.accessibilityValue() as? String].compactMap { $0 }
            if sheet { labels.formUnion(titles) }
            if item.accessibilityRole() == .button, item.isAccessibilityEnabled(),
               item.accessibilityIdentifier() == identifier || (sheet && titles.contains("Herstel")) {
                matches.append(item)
            }
            pending.append(contentsOf: item.accessibilityChildren() ?? [])
        }
        // NSAlert sometimes drops the SwiftUI identifier. Require the exact
        // restore prompt on our attached sheet before accepting the button.
        if sheet && !labels.contains("Vorige teamversie herstellen?") { return false }
        guard matches.count == 1, let button = matches.first else { return false }
        guard button.accessibilityPerformPress() else {
            throw StudioProblem("Toegankelijkheid kon de handeling niet bevestigen. Controleer het proefvenster.")
        }
        return true
    }
}

extension StudioQualification {
    static func press(_ identifier: String, in view: NSView) async throws {
        guard identifier.range(of: #"^studio\.montage\.[0-9A-F]{8}\.(preview|export|scene3|replace|scene7)$"#,
                               options: .regularExpression) != nil else { throw ComputerActionError.stale }
        for _ in 0..<24 {
            try await Task.sleep(for: .milliseconds(200))
            guard NSApp.isActive, NSApp.keyWindow?.isVisible == true else { throw ComputerActionError.stale }
            if try StudioReviewSurface.performPress(identifier, in: view) {
                try await Task.sleep(for: .milliseconds(500))
                return
            }
        }
        throw StudioProblem("De montageknop \(identifier) is niet gevonden.")
    }
}
#endif
