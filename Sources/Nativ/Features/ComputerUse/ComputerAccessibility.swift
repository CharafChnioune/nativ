@preconcurrency import ApplicationServices
import Foundation

/// AX messaging can block on another process. Keep all references on this executor.
actor ComputerAccessibility {
    // Buttons may synchronously export a file before answering AX. Give only
    // the action a longer reply deadline. A lost reply never permits a repeat.
    nonisolated static func pressOnce(setTimeout: (Float) -> Void, dispatch: () -> AXError) -> AXError {
        setTimeout(2)
        defer { setTimeout(0.15) }
        return dispatch()
    }

    private let queue = DispatchSerialQueue(label: "io.github.charafchnioune.nativ.computer.accessibility", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private struct Target {
        let element: AXUIElement
        let identity: [String]
        let origin: AXUIElement
        let bar: Bool
        let scrollPosition: Double?
        let selection: Int?
        let editing: Editing?
    }

    private struct Editing: Equatable {
        let length: Int
        let digest: Int
        let range: NSRange?
    }

    private var targets: [String: Target] = [:]
    private var originalWindow: AXUIElement?
    private var originalPage: Int?
    private var originalPID: pid_t?
    private var expandedMenu: Target?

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
        var field: Bool { role == "AXTextField" || role == "AXTextArea" || role == "AXComboBox" }
        var menu: Bool { role == "AXMenuBarItem" || role == "AXMenuItem" }
        var blocked: Bool {
            protected || role == "AXSecureTextField" || identity[1] == "AXSecureTextField" ||
            ComputerSafety.sensitive(identity.joined(separator: " "))
        }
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

    func isFrontmost(pid: pid_t) -> Bool {
        (try? applicationElement(pid, allowingChat: false)) != nil
    }

    private func applicationElement(_ pid: pid_t, allowingChat: Bool) throws -> AXUIElement {
        try Task.checkCancellation()
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        guard allowingChat || attribute(app, kAXFrontmostAttribute) as? Bool == true else { throw ComputerActionError.stale }
        return app
    }

    // Keep the AX identity and a local fingerprint for document/tab switches.
    private func page(_ window: AXUIElement?) -> Int? {
        guard let window else { return nil }
        AXUIElementSetMessagingTimeout(window, 0.15)
        var fingerprint = Hasher()
        fingerprint.combine(attribute(window, kAXTitleAttribute) as? String)
        fingerprint.combine(attribute(window, kAXDocumentAttribute) as? String)
        return fingerprint.finalize()
    }

    func bind(pid: pid_t) async throws {
        guard originalPID == nil else { throw ComputerActionError.stale }
        // LaunchServices can report an active process before its first window exists.
        var app = try applicationElement(pid, allowingChat: false)
        let deadline = ContinuousClock.now + .seconds(1)
        while child(app, kAXFocusedWindowAttribute) == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
            app = try applicationElement(pid, allowingChat: false)
        }
        originalWindow = child(app, kAXFocusedWindowAttribute)
        originalPage = page(originalWindow)
        originalPID = pid
    }

    func validate(pid: pid_t, allowingChat: Bool = false) throws { _ = try checkedApplication(pid, allowingChat: allowingChat) }

    private func checkedApplication(_ pid: pid_t, allowingChat: Bool) throws -> AXUIElement {
        let app = try applicationElement(pid, allowingChat: allowingChat)
        var window = child(app, kAXFocusedWindowAttribute)
        if window == nil, allowingChat {
            window = child(app, kAXMainWindowAttribute)
            // Some apps report no focused or main window after chat becomes key.
            // Only a sole remaining window can disambiguate that case.
            if window == nil, let list = attribute(app, kAXWindowsAttribute) as? [AnyObject],
               list.count == 1, let first = list.first, CFGetTypeID(first) == AXUIElementGetTypeID() {
                window = (first as! AXUIElement)
            }
        }
        guard pid == originalPID, originalWindow == window,
              originalPage == page(originalWindow) else { throw ComputerActionError.stale }
        if let window {
            guard attribute(window, kAXMinimizedAttribute) as? Bool != true else { throw ComputerActionError.stale }
            if let sheets = attribute(window, "AXSheets") as? [AnyObject], !sheets.isEmpty { throw ComputerActionError.blocked }
        }
        return app
    }

    private func application(_ pid: pid_t, allowingChat: Bool) throws -> AXUIElement {
        let app = try checkedApplication(pid, allowingChat: allowingChat)
        if let field = child(app, kAXFocusedUIElementAttribute), let node = read(field), node.blocked {
            throw ComputerActionError.blocked
        }
        return app
    }

    /// Only keep a fingerprint and selection. Never send text field contents to a model.
    private func editing(_ node: Node, element: AXUIElement) -> Editing? {
        guard node.field, !node.blocked else { return nil }
        let count = attribute(element, kAXNumberOfCharactersAttribute) as? Int
        guard count ?? 0 <= 32_768 else { return nil }
        var range: NSRange?
        if let raw = attribute(element, kAXSelectedTextRangeAttribute), CFGetTypeID(raw) == AXValueGetTypeID() {
            var selection = CFRange()
            if AXValueGetValue(raw as! AXValue, .cfRange, &selection) {
                range = NSRange(location: selection.location, length: selection.length)
            }
        }
        if count == 0 { return Editing(length: 0, digest: 0, range: nil) }
        guard let value = attribute(element, kAXValueAttribute) as? String, value.utf16.count <= 32_768 else { return nil }
        return Editing(length: value.utf16.count, digest: value.hashValue, range: range)
    }

    private func keys(_ element: AXUIElement, editing: Editing?) -> [String] {
        guard let editing else { return [] }
        var keys: [String] = []
        if let range = editing.range, range.length == 0, range.location <= editing.length,
           writable(element, kAXSelectedTextRangeAttribute) {
            if range.location > 0 { keys += ["left", "home"] }
            if range.location < editing.length { keys += ["right", "end"] }
        }
        var names: CFArray?
        if AXUIElementCopyActionNames(element, &names) == .success, let names = names as? [String],
           names.contains(kAXConfirmAction) { keys.append("enter") }
        return keys
    }

    private func offered(_ node: Node, element: AXUIElement, editing: Editing?, keys: [String]) -> [String] {
        switch node.role {
        case "AXTextField", "AXTextArea", "AXComboBox":
            var actions: [String] = []
            if writable(element, kAXFocusedAttribute) { actions.append("focus") }
            if let editing, editing.length == 0 ? writable(element, kAXValueAttribute) :
                (editing.range?.length == 0 && writable(element, kAXSelectedTextAttribute)) {
                actions.append("type")
            }
            if !keys.isEmpty { actions.append("key") }
            return actions
        case "AXMenuBarItem", "AXMenuItem":
            guard !node.label.isEmpty, ComputerSafety.allowedMenu(node.label) else { return [] }
            return node.role == "AXMenuBarItem" || !node.children.isEmpty ? ["menu"] : ["press"]
        case "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXDisclosureTriangle":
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

    func observe(pid: pid_t, title: String, allowingChat: Bool = false) throws -> ComputerScene {
        let app = try application(pid, allowingChat: allowingChat)
        targets.removeAll()
        let windowTitle = originalWindow.flatMap { attribute($0, kAXTitleAttribute) as? String } ?? ""
        guard !ComputerSafety.sensitive(windowTitle) else { throw ComputerActionError.blocked }
        var scene = ComputerScene(title: "Mac · " + title)
        let token = String(UUID().uuidString.prefix(6))
        let start = ContinuousClock.now
        var pending: [(AXUIElement, AXUIElement, Bool)] = []
        if let bar = child(app, kAXMenuBarAttribute) {
            if let menu = expandedMenu, let node = read(menu.element), node.identity == menu.identity,
               CFEqual(menu.origin, bar), !node.blocked, node.enabled {
                scene.title += " · " + node.label
                // Menu containers may be marked hidden while the menu is closed.
                // Never activate the menu just to obtain labels for the next turn.
                for child in node.children {
                    if let submenu = read(child), submenu.role == "AXMenu" {
                        pending.append(contentsOf: submenu.children.map { ($0, bar, true) })
                    } else {
                        pending.append((child, bar, true))
                    }
                }
            }
            pending.append((bar, bar, true))
        }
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
                let editing = editing(node, element: element)
                let keys = keys(element, editing: editing)
                let actions = offered(node, element: element, editing: editing, keys: keys)
                if !actions.isEmpty {
                    let id = "a\(token)-\(scene.controls.count + 1)"
                    let position = node.role == "AXScrollArea" ? child(element, kAXVerticalScrollBarAttribute)
                        .flatMap { attribute($0, kAXValueAttribute) as? Double } : nil
                    let selection = selection(node, element: element)
                    let state = selection.map { $0 == 0 ? " (off)" : $0 == 1 ? " (on)" : " (mixed)" } ?? ""
                    targets[id] = Target(element: element, identity: node.identity, origin: origin, bar: bar,
                                         scrollPosition: position, selection: selection, editing: editing)
                    scene.controls.append(ComputerControl(id: id, label: "\(node.role) \(node.label)\(state)", actions: actions, keys: keys))
                }
            }
            if node.menu { continue }
            let children = node.visible.isEmpty ? node.children : node.visible
            if children.count >= 80 { screenshotSafe = false }
            pending.append(contentsOf: children.prefix(max(0, 360 - pending.count)).map { ($0, origin, bar) })
        }
        if screenshotSafe, cursor == pending.count, let window = originalWindow {
            scene.windowID = windowID(for: window, pid: pid)
        }
        return scene
    }

    func checkTarget(_ command: ComputerCommand, pid: pid_t, allowingChat: Bool) throws {
        let app = try application(pid, allowingChat: allowingChat)
        guard let id = command.target, let target = targets[id] else { throw ComputerActionError.stale }
        // While chat owns the menu bar, an inactive app may withdraw its menus.
        // The app and window are checked above. perform rechecks the full menu
        // hierarchy with the target active before dispatching any AX action.
        if target.bar && allowingChat { return }
        guard let origin = target.bar ? child(app, kAXMenuBarAttribute) : originalWindow,
              CFEqual(origin, target.origin) else { throw ComputerActionError.stale }
        var ancestor = target.element
        var inMenu = false
        for _ in 0..<32 {
            if CFEqual(ancestor, origin) { break }
            guard let parent = child(ancestor, kAXParentAttribute), let node = read(parent),
                  !node.hidden || (target.bar && node.role == "AXMenu"),
                  !node.blocked, node.role != "AXWebArea", node.role != "AXSheet" else { throw ComputerActionError.stale }
            if node.menu {
                guard target.bar, ComputerSafety.allowedMenu(node.label) else { throw ComputerActionError.blocked }
                if let menu = expandedMenu, CFEqual(parent, menu.element), node.identity == menu.identity { inMenu = true }
            }
            ancestor = parent
        }
        let element = target.element
        guard CFEqual(ancestor, origin), let node = read(element), node.identity == target.identity,
              !node.blocked, !node.hidden, node.enabled, node.role != "AXMenuItem" || inMenu,
              editing(node, element: element) == target.editing,
              selection(node, element: element) == target.selection else { throw ComputerActionError.stale }
        let keys = keys(element, editing: target.editing)
        guard offered(node, element: element, editing: target.editing, keys: keys).contains(command.action),
              command.action != "key" || keys.contains(command.text ?? "") else { throw ComputerActionError.stale }
    }

    func perform(_ command: ComputerCommand, pid: pid_t) throws {
        defer { targets.removeAll() }
        try checkTarget(command, pid: pid, allowingChat: false)
        guard let id = command.target, let target = targets[id] else { throw ComputerActionError.stale }
        let element = target.element
        try validate(pid: pid)
        try Task.checkCancellation()
        expandedMenu = nil
        let result: AXError
        switch command.action {
        case "menu":
            // Opening a real menu loses it again when the user returns to chat to approve.
            // Inspect its children directly and bind the chosen item to this menu.
            expandedMenu = target
            return
        case "press":
            result = Self.pressOnce(setTimeout: { _ = AXUIElementSetMessagingTimeout(element, $0) }) {
                AXUIElementPerformAction(element, kAXPressAction as CFString)
            }
        case "focus":
            result = AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        case "type":
            guard let text = command.text, let editing = target.editing else { throw ComputerActionError.invalid }
            let attribute = editing.length == 0 ? kAXValueAttribute : kAXSelectedTextAttribute
            result = AXUIElementSetAttributeValue(element, attribute as CFString, text as CFString)
        case "key":
            if command.text == "enter" {
                result = AXUIElementPerformAction(element, kAXConfirmAction as CFString)
            } else {
                guard let editing = target.editing, let range = editing.range, let key = command.text,
                      let value = attribute(element, kAXValueAttribute) as? String, value.hashValue == editing.digest,
                      let next = Self.caret(in: value, from: range, key: key) else { throw ComputerActionError.stale }
                var location = CFRange(location: next, length: 0)
                guard let updated = AXValueCreate(.cfRange, &location) else { throw ComputerActionError.failed }
                result = AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, updated)
            }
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

    nonisolated static func caret(in text: String, from range: NSRange, key: String) -> Int? {
        let string = text as NSString
        guard range.length == 0, range.location >= 0, range.location <= string.length else { return nil }
        switch key {
        case "home": return 0
        case "end": return string.length
        case "left" where range.location > 0: return string.rangeOfComposedCharacterSequence(at: range.location - 1).location
        case "right" where range.location < string.length: return NSMaxRange(string.rangeOfComposedCharacterSequence(at: range.location))
        default: return nil
        }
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
