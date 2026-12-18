@preconcurrency import ApplicationServices
import Foundation

/// AX messaging can block on another process. Keep all references on this executor.
actor ComputerAccessibility {
    private let queue = DispatchSerialQueue(label: "io.github.charafchnioune.nativ.computer.accessibility", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private struct Target {
        let element: AXUIElement
        let identity: [String]
        let origin: AXUIElement
        let bar: Bool
        let scrollPosition: Double?
        let selection: Int?
    }

    private var targets: [String: Target] = [:]
    private var originalWindow: AXUIElement?
    private var originalPage: Int?
    private var originalPID: pid_t?

    private static let attributes = [
        "AXRole", "AXSubrole", "AXTitle", "AXDescription", "AXPlaceholderValue", "AXIdentifier",
        "AXEnabled", "AXHidden", "AXProtectedContent", "AXChildren", "AXSelected", "AXVisibleChildren",
    ]

    private struct Node {
        let identity: [String]
        let enabled, hidden, protected, selected: Bool
        let children, visible: [AXUIElement]
        var role: String { identity[0] }
        var label: String { identity[2...4].first(where: { !$0.isEmpty }) ?? "" }
        var blocked: Bool { protected || identity[1] == "AXSecureTextField" || ComputerSafety.sensitive(identity.joined(separator: " ")) }
    }

    private func read(_ element: AXUIElement) -> Node? {
        AXUIElementSetMessagingTimeout(element, 0.15)
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, Self.attributes as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &values) == .success,
              let list = values as? [AnyObject], list.count == Self.attributes.count else { return nil }
        func children(_ index: Int) -> [AXUIElement] {
            guard let objects = list[index] as? [AnyObject] else { return [] }
            return objects.prefix(80).compactMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
        }
        let identity = list[0...5].map { $0 as? String ?? "" }
        guard !identity[0].isEmpty else { return nil }
        return Node(identity: identity, enabled: list[6] as? Bool != false, hidden: list[7] as? Bool == true,
                    protected: list[8] as? Bool == true, selected: list[10] as? Bool == true,
                    children: children(9), visible: children(11))
    }

    private func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
        return result
    }

    private func child(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = attribute(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private func writable(_ element: AXUIElement, _ name: String) -> Bool {
        var result = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, name as CFString, &result) == .success && result.boolValue
    }

    private func foreground(_ pid: pid_t) throws -> AXUIElement {
        try Task.checkCancellation()
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        guard attribute(app, kAXFrontmostAttribute) as? Bool == true else { throw ComputerActionError.stale }
        return app
    }

    // Bind before recording. Retain the AX identity and a local fingerprint
    // for document/tab switches. No controls or pixels are read at this stage.
    private func page(_ window: AXUIElement?) -> Int? {
        guard let window else { return nil }
        AXUIElementSetMessagingTimeout(window, 0.15)
        var fingerprint = Hasher()
        fingerprint.combine(attribute(window, kAXTitleAttribute) as? String)
        fingerprint.combine(attribute(window, kAXDocumentAttribute) as? String)
        return fingerprint.finalize()
    }

    func bind(pid: pid_t) throws {
        guard originalPID == nil else { throw ComputerActionError.stale }
        let app = try foreground(pid)
        originalWindow = child(app, kAXFocusedWindowAttribute)
        originalPage = page(originalWindow)
        originalPID = pid
    }

    func validate(pid: pid_t) throws { _ = try checkedApplication(pid) }

    private func checkedApplication(_ pid: pid_t) throws -> AXUIElement {
        let app = try foreground(pid)
        guard pid == originalPID, originalWindow == child(app, kAXFocusedWindowAttribute),
              originalPage == page(originalWindow) else { throw ComputerActionError.stale }
        return app
    }

    private func application(_ pid: pid_t) throws -> AXUIElement {
        let app = try checkedApplication(pid)
        if let field = child(app, kAXFocusedUIElementAttribute), let node = read(field), node.blocked {
            throw ComputerActionError.blocked
        }
        return app
    }

    private func offered(_ node: Node, element: AXUIElement) -> [String] {
        switch node.role {
        case "AXTextField", "AXTextArea", "AXComboBox":
            var actions: [String] = []
            if writable(element, kAXFocusedAttribute) { actions.append("focus") }
            // Never replace a draft, send Return or use the system pasteboard.
            if writable(element, kAXValueAttribute), attribute(element, kAXNumberOfCharactersAttribute) as? Int == 0 {
                actions.append("type")
            }
            return actions
        case "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuBarItem", "AXMenuItem", "AXDisclosureTriangle":
            return node.label.isEmpty ? [] : ["press"]
        case "AXScrollArea":
            guard let bar = child(element, kAXVerticalScrollBarAttribute), writable(bar, kAXValueAttribute),
                  let position = attribute(bar, kAXValueAttribute) as? Double, (0...1).contains(position) else { return [] }
            return (position > 0 ? ["scroll_up"] : []) + (position < 1 ? ["scroll_down"] : [])
        default:
            return []
        }
    }

    private func selection(_ node: Node, element: AXUIElement) -> Int? {
        guard node.role == "AXCheckBox" || node.role == "AXRadioButton" else { return nil }
        return attribute(element, kAXValueAttribute) as? Int
    }

    func observe(pid: pid_t, title: String) throws -> ComputerScene {
        let app = try application(pid)
        targets.removeAll()
        let windowTitle = originalWindow.flatMap { attribute($0, kAXTitleAttribute) as? String } ?? ""
        guard !ComputerSafety.sensitive(windowTitle) else { throw ComputerActionError.blocked }
        var scene = ComputerScene(title: "Mac · " + title)
        let start = ContinuousClock.now
        var pending: [(AXUIElement, AXUIElement, Bool)] = []
        if let bar = child(app, kAXMenuBarAttribute) { pending.append((bar, bar, true)) }
        if let window = originalWindow { pending.append((window, window, false)) }
        var cursor = 0
        var screenshotSafe = true
        while cursor < pending.count, cursor < 280, scene.controls.count < 64, start.duration(to: .now) < .seconds(1) {
            try Task.checkCancellation()
            let (element, origin, bar) = pending[cursor]
            cursor += 1
            guard let node = read(element) else { screenshotSafe = false; continue }
            if node.hidden { continue }
            if node.protected || node.identity[1] == "AXSecureTextField" || node.role == "AXSecureTextField" || node.role == "AXSheet" {
                throw ComputerActionError.blocked
            }
            if node.blocked || node.role == "AXWebArea" {
                screenshotSafe = false
                continue
            }
            if node.role == "AXTextField" || node.role == "AXTextArea" || node.role == "AXComboBox" {
                screenshotSafe = false
            }
            if node.enabled, node.label.isEmpty || ComputerSafety.plain(node.label, limit: 130) {
                let actions = offered(node, element: element)
                if !actions.isEmpty {
                    let id = "a\(scene.controls.count + 1)"
                    let position = node.role == "AXScrollArea" ? child(element, kAXVerticalScrollBarAttribute)
                        .flatMap { attribute($0, kAXValueAttribute) as? Double } : nil
                    let selection = selection(node, element: element)
                    let state = selection.map { $0 == 0 ? " (off)" : $0 == 1 ? " (on)" : " (mixed)" } ?? ""
                    targets[id] = Target(element: element, identity: node.identity, origin: origin, bar: bar,
                                         scrollPosition: position, selection: selection)
                    scene.controls.append(ComputerControl(id: id, label: "\(node.role) \(node.label)\(state)", actions: actions))
                }
            }
            if node.role == "AXMenuBarItem" || node.role == "AXMenuItem" {
                // A closed menu can expose a whole tree of hidden commands.
                guard node.selected || !node.visible.isEmpty else { continue }
            }
            let children = node.visible.isEmpty ? node.children : node.visible
            if children.count >= 80 { screenshotSafe = false }
            pending.append(contentsOf: children.prefix(max(0, 360 - pending.count)).map { ($0, origin, bar) })
        }
        if screenshotSafe, cursor == pending.count, let window = originalWindow {
            scene.windowID = windowID(for: window, pid: pid)
        }
        return scene
    }

    func perform(_ command: ComputerCommand, pid: pid_t) throws {
        defer { targets.removeAll() }
        let app = try application(pid)
        guard let id = command.target, let target = targets[id],
              let origin = child(app, target.bar ? kAXMenuBarAttribute : kAXFocusedWindowAttribute),
              CFEqual(origin, target.origin) else { throw ComputerActionError.stale }
        var ancestor = target.element
        for _ in 0..<32 {
            if CFEqual(ancestor, origin) { break }
            guard let parent = child(ancestor, kAXParentAttribute), let node = read(parent), !node.hidden,
                  !node.blocked, node.role != "AXWebArea", node.role != "AXSheet" else { throw ComputerActionError.stale }
            if node.role == "AXMenuBarItem" || node.role == "AXMenuItem" {
                guard node.selected || !node.visible.isEmpty else { throw ComputerActionError.stale }
            }
            ancestor = parent
        }
        let element = target.element
        guard CFEqual(ancestor, origin), let node = read(element), node.identity == target.identity,
              !node.blocked, !node.hidden, node.enabled, offered(node, element: element).contains(command.action),
              selection(node, element: element) == target.selection else { throw ComputerActionError.stale }
        try validate(pid: pid)
        try Task.checkCancellation()
        let result: AXError
        switch command.action {
        case "press":
            result = AXUIElementPerformAction(element, kAXPressAction as CFString)
        case "focus":
            result = AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        case "type":
            guard let text = command.text else { throw ComputerActionError.invalid }
            result = AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, text as CFString)
        case "scroll_down", "scroll_up":
            guard let bar = child(element, kAXVerticalScrollBarAttribute),
                  let old = target.scrollPosition, old == attribute(bar, kAXValueAttribute) as? Double else {
                throw ComputerActionError.stale
            }
            let position = max(0, min(1, old + (command.action == "scroll_down" ? 0.2 : -0.2)))
            result = AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, NSNumber(value: position))
        default: throw ComputerActionError.invalid
        }
        guard result == .success else { throw ComputerActionError.failed }
    }

    private func windowID(for window: AXUIElement, pid: pid_t) -> CGWindowID? {
        guard let p = attribute(window, kAXPositionAttribute), let s = attribute(window, kAXSizeAttribute),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID(),
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return nil }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &origin), AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
        let matches = list.compactMap { info -> CGWindowID? in
            guard info[kCGWindowOwnerPID as String] as? pid_t == pid, info[kCGWindowLayer as String] as? Int == 0,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  CGRect(dictionaryRepresentation: bounds as CFDictionary) == CGRect(origin: origin, size: size) else { return nil }
            return info[kCGWindowNumber as String] as? CGWindowID
        }
        return matches.count == 1 ? matches.first : nil
    }
}
