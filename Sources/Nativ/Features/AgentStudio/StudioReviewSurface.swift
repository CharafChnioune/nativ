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
    // Stay on the main actor. SwiftUI's virtual AX elements do not all conform
    // to NSAccessibilityProtocol, so query the same tree as external clients.
    struct ButtonInfo {
        let element: AXUIElement
        let identifier: String
        let titles: [String]
    }

    static func buttons(in root: NSView, sheet: Bool = false) -> [ButtonInfo] {
        guard NSApp.isActive, root.window?.isVisible == true, !root.isHiddenOrHasHiddenAncestor,
              root.window === NSApp.keyWindow || (sheet && root.window?.sheetParent != nil) else { return [] }
        let app = AXUIElementCreateApplication(getpid())
        func get(_ item: AXUIElement, _ key: String) -> CFTypeRef? {
            var value: CFTypeRef?
            AXUIElementCopyAttributeValue(item, key as CFString, &value)
            return value
        }
        guard let focused = get(app, kAXFocusedWindowAttribute),
              CFGetTypeID(focused) == AXUIElementGetTypeID() else { return [] }
        var pending = [focused as! AXUIElement]
        var visited = Set<AXUIElement>()
        var result: [ButtonInfo] = []
        var prompt = false
        while let item = pending.popLast() {
            guard visited.insert(item).inserted else { continue }
            guard visited.count <= 3500 else { return [] }
            let role = get(item, kAXRoleAttribute) as? String
            if role == kAXButtonRole, get(item, kAXEnabledAttribute) as? Bool == true {
                let titles = [kAXTitleAttribute, kAXDescriptionAttribute].compactMap { get(item, $0) as? String }
                result.append(ButtonInfo(element: item, identifier: get(item, kAXIdentifierAttribute) as? String ?? "", titles: titles))
            }
            if sheet && role == kAXStaticTextRole && get(item, kAXValueAttribute) as? String == "Vorige teamversie herstellen?" {
                prompt = true
            }
            pending += get(item, kAXChildrenAttribute) as? [AXUIElement] ?? []
        }
        guard (!sheet || prompt), let current = get(app, kAXFocusedWindowAttribute), CFEqual(current, focused) else { return [] }
        return result
    }

    fileprivate static func performPress(_ identifier: String, in root: NSView, sheet: Bool = false) throws -> Bool {
        let matches = buttons(in: root, sheet: sheet).filter {
            $0.identifier == identifier || (sheet && $0.titles.contains("Herstel"))
        }
        guard matches.count == 1, let button = matches.first else { return false }
        guard AXUIElementPerformAction(button.element, kAXPressAction as CFString) == .success else {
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
