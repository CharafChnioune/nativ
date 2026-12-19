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
            let pressed = await Task.detached {
                Self.pressSelf(identifier, confirm: confirm)
            }.value
            if pressed {
                try await Task.sleep(for: .milliseconds(500))
                return
            }
        }
        throw StudioProblem("De knop \(identifier) is niet uniek gevonden of uitgeschakeld.")
    }

    // AX talks to our own app. Run off the main actor so AppKit can answer.
    private nonisolated static func pressSelf(_ identifier: String, confirm: Bool) -> Bool {
        let app = AXUIElementCreateApplication(getpid())
        func get(_ item: AXUIElement, _ key: String) -> CFTypeRef? {
            var value: CFTypeRef?
            AXUIElementCopyAttributeValue(item, key as CFString, &value)
            return value
        }
        guard let focused = get(app, kAXFocusedWindowAttribute),
              CFGetTypeID(focused) == AXUIElementGetTypeID() else { return false }
        let window = focused as! AXUIElement
        var matches: [AXUIElement] = []
        var queue = [window]
        var visited = 0
        while let item = queue.popLast() {
            visited += 1
            if visited > 2500 { return false }
            if get(item, kAXRoleAttribute) as? String == kAXButtonRole,
               get(item, kAXIdentifierAttribute) as? String == identifier,
               get(item, kAXEnabledAttribute) as? Bool == true { matches.append(item) }
            queue += get(item, kAXChildrenAttribute) as? [AXUIElement] ?? []
        }
        guard matches.count == 1, let button = matches.first,
              let current = get(app, kAXFocusedWindowAttribute), CFEqual(current, focused),
              get(button, kAXIdentifierAttribute) as? String == identifier else { return false }
        return AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
    }
}
#endif
