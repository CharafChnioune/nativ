import AppKit
@preconcurrency import ApplicationServices

struct AmsiError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Input aimed at one app, so the user's pointer, keyboard and front app stay theirs.
/// Accessibility calls can block on another process: keep them on this actor, off the main thread.
actor AmsiHands {
    struct Hit: Sendable {
        let pid: pid_t
        let app: String
        let window: String
        let role: String
        let label: String
        let secure: Bool
    }

    struct Control: Sendable {
        let point: CGPoint
        let role: String
        let label: String
    }

    enum Click: String, Sendable {
        case single = "click", double = "double_click", right = "right_click"
    }

    private static let fields: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]
    private static let listed: Set<String> = fields.union([
        "AXButton", "AXLink", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXDisclosureTriangle",
        "AXSlider", "AXIncrementor", "AXTabGroup", "AXCell",
    ])
    private let own = ProcessInfo.processInfo.processIdentifier
    private var prepared: Set<pid_t> = []
    /// The browsers this asked for the accessibility tree of their pages: see `application`.
    private var asked: Set<pid_t> = []
    /// The field of a page that the keys are meant for, and the address bar of its window: see `page`.
    private var aimed: (field: AXUIElement, bar: AXUIElement)?

    // MARK: Accessibility helpers

    private func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
        return result
    }

    private func text(_ element: AXUIElement, _ name: String) -> String { value(element, name) as? String ?? "" }

    private func child(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = value(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private func children(_ element: AXUIElement, _ name: String = kAXChildrenAttribute) -> [AXUIElement] {
        (value(element, name) as? [AnyObject] ?? []).compactMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
    }

    private func frame(_ element: AXUIElement) -> CGRect? {
        guard let position = value(element, kAXPositionAttribute), let size = value(element, kAXSizeAttribute),
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero
        var extent = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &origin), AXValueGetValue(size as! AXValue, .cgSize, &extent) else { return nil }
        return CGRect(origin: origin, size: extent)
    }

    private func actions(_ element: AXUIElement) -> [String] {
        var names: CFArray?
        AXUIElementCopyActionNames(element, &names)
        return names as? [String] ?? []
    }

    private func label(_ element: AXUIElement) -> String {
        for name in [kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute, kAXHelpAttribute] {
            let found = text(element, name)
            if !found.isEmpty { return String(found.prefix(80)) }
        }
        let found = text(element, kAXValueAttribute)
        if !found.isEmpty, found.count <= 80 { return found }
        // A window's close, minimise and zoom buttons carry no text, only a kind.
        return String(text(element, kAXSubroleAttribute).dropFirst(2))
    }

    private func secure(_ element: AXUIElement) -> Bool {
        text(element, kAXRoleAttribute) == "AXSecureTextField" || text(element, kAXSubroleAttribute) == "AXSecureTextField"
    }

    private func application(_ pid: pid_t) -> AXUIElement {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        // Chromium browsers and Electron build the accessibility tree of a page only after a client asks, each by an
        // attribute of its own: Chrome refuses Electron's and gave no fields of a page (measured 2026-12-23).
        if Self.chromium(NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "") {
            // Asked until it is on: a browser that is still starting does not take it.
            if value(app, "AXEnhancedUserInterface") as? Bool != true {
                AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
                asked.insert(pid)
            }
        } else if prepared.insert(pid).inserted {
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }
        return app
    }

    private static func chromium(_ identifier: String) -> Bool {
        identifier.lowercased().contains("chrom") || identifier.contains("brave") || identifier.contains("edgemac")
    }

    private func locate(_ point: CGPoint) -> (element: AXUIElement, pid: pid_t)? {
        var found: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &found) == .success,
              let found else { return nil }
        var pid: pid_t = 0
        guard AXUIElementGetPid(found, &pid) == .success, pid != own else { return nil }
        _ = application(pid)
        return (found, pid)
    }

    /// The element itself or the nearest ancestor that offers one of the actions.
    private func actionable(_ element: AXUIElement, _ wanted: [String]) -> (element: AXUIElement, action: String)? {
        var current = element
        for _ in 0..<6 {
            let offered = actions(current)
            if let action = wanted.first(where: offered.contains) { return (current, action) }
            guard let parent = child(current, kAXParentAttribute) else { return nil }
            current = parent
        }
        return nil
    }

    private func window(of element: AXUIElement) -> AXUIElement? {
        text(element, kAXRoleAttribute) == "AXWindow" ? element : child(element, kAXWindowAttribute)
    }

    private static func name(_ pid: pid_t) -> String {
        NSRunningApplication(processIdentifier: pid)?.localizedName.map(ComputerSafety.appName) ?? ""
    }

    private func frontWindow(_ pid: pid_t) -> AXUIElement? {
        let app = application(pid)
        return child(app, kAXFocusedWindowAttribute) ?? child(app, kAXMainWindowAttribute) ?? children(app, kAXWindowsAttribute).first
    }

    // MARK: Looking

    /// What a click at this point would reach. Used for the brake before anything is pressed.
    func inspect(_ point: CGPoint) -> Hit? {
        guard let (element, pid) = locate(point) else { return nil }
        let target = actionable(element, [kAXPressAction, "AXOpen", kAXShowMenuAction])?.element ?? element
        let labels = [label(target), label(element)].filter { !$0.isEmpty }
        return Hit(pid: pid, app: Self.name(pid), window: window(of: element).map { text($0, kAXTitleAttribute) } ?? "",
                   role: text(target, kAXRoleAttribute), label: labels.first ?? "", secure: secure(element) || secure(target))
    }

    func focus(_ pid: pid_t) -> Hit? {
        let app = application(pid)
        let element = child(app, kAXFocusedUIElementAttribute)
        return Hit(pid: pid, app: Self.name(pid), window: frontWindow(pid).map { text($0, kAXTitleAttribute) } ?? "",
                   role: element.map { text($0, kAXRoleAttribute) } ?? "", label: element.map(label) ?? "",
                   secure: element.map(secure) ?? false)
    }

    /// Closes this app's windows on Amsi's screen by their own close button: a key for it could reach a window of the user.
    func closeWindows(_ pid: pid_t, in area: CGRect) {
        for window in windows(pid) where inside(window, area) {
            if let button = child(window, kAXCloseButtonAttribute) { AXUIElementPerformAction(button, kAXPressAction as CFString) }
        }
        // The browser stops paying for the tree of its pages, unless it was on before Amsi asked (VoiceOver).
        if asked.remove(pid) != nil {
            AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), "AXEnhancedUserInterface" as CFString, kCFBooleanFalse)
        }
    }

    /// Whether this app's keys now go to a field of the browser itself, such as the address bar, and not to the page.
    /// Text typed there would be sent to a search engine.
    func typesIntoBrowserField(_ pid: pid_t) -> Bool {
        var element = child(application(pid), kAXFocusedUIElementAttribute)
        guard let focused = element, [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(text(focused, kAXRoleAttribute)) else {
            return false
        }
        for _ in 0..<60 {
            guard let current = element else { return true }
            if text(current, kAXRoleAttribute) == "AXWebArea" { return false }
            element = child(current, kAXParentAttribute)
        }
        return true
    }

    /// Selects all the text of a field of a page, and says whether the field then reports all of it as selected.
    /// With the text markers of web content first: a character range on a text in paragraphs is taken without an
    /// error and selects nothing, so the new text landed behind the old one (trial of 2026-12-23).
    private func selectAll(_ field: AXUIElement, holding text: String) -> Bool {
        func bare(_ text: String) -> String { text.filter { !$0.isWhitespace } }
        // The browser applies a selection a moment after it takes it.
        func whole() -> Bool {
            (0..<12).contains { _ in
                if bare(self.text(field, kAXSelectedTextAttribute)) == bare(text) { return true }
                usleep(50_000)
                return false
            }
        }
        var markers: CFTypeRef?
        if AXUIElementCopyParameterizedAttributeValue(field, "AXTextMarkerRangeForUIElement" as CFString, field, &markers) == .success,
           let markers, AXUIElementSetAttributeValue(field, "AXSelectedTextMarkerRange" as CFString, markers) == .success, whole() {
            return true
        }
        var all = CFRange(location: 0, length: (text as NSString).length)
        guard let range = AXValueCreate(.cfRange, &all) else { return false }
        return AXUIElementSetAttributeValue(field, kAXSelectedTextRangeAttribute as CFString, range) == .success && whole()
    }

    /// The first page, in this app's windows on Amsi's screen from the front, that passes `fits` with what its text
    /// fields hold, in the order of the page, and what its address bar shows. `focus` raises that window, puts the
    /// cursor in that field and selects what stands in it; `aimedHasKeys` then watches that field. `front`: only the
    /// front window on that screen, which is the one `open` just made: an older window can hold the same text.
    func page(
        _ pid: pid_t, in area: CGRect, front: Bool = false, focus: Int? = nil,
        where fits: @Sendable (_ fields: [String], _ bar: String) -> Bool
    ) -> (fields: [String], address: String)? {
        aimed = nil
        for window in windows(pid).filter({ inside($0, area) }).prefix(front ? 1 : .max) {
            var fields: [AXUIElement] = [], address = "", bar: AXUIElement?, left = 3_000
            func walk(_ element: AXUIElement, page: Bool) {
                guard left > 0 else { return }
                left -= 1
                let role = text(element, kAXRoleAttribute)
                if Self.fields.contains(role) {
                    // A password field of a page is never read and never aimed at.
                    if page {
                        if !secure(element) { fields.append(element) }
                    } else if bar == nil {
                        bar = element
                        address = value(element, kAXValueAttribute) as? String ?? ""
                    }
                    return
                }
                for next in children(element) { walk(next, page: page || role == "AXWebArea") }
            }
            walk(window, page: false)
            let texts = fields.map { value($0, kAXValueAttribute) as? String ?? "" }
            guard fits(texts, address) else { continue }
            if let focus {
                // With the user at work in this app, its key window is theirs: taking it would take their typing along.
                guard fields.indices.contains(focus), NSRunningApplication(processIdentifier: pid)?.isActive != true else { return nil }
                // Raised inside the app, so its keys reach this window. The user's front app does not change.
                AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
                guard AXUIElementSetAttributeValue(fields[focus], kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success else { return nil }
                // What is typed next takes the place of what stands there. Selected here and not with Command+A:
                // that key does not reach a browser in the background.
                guard texts[focus].isEmpty || selectAll(fields[focus], holding: texts[focus]) else { return nil }
                guard let bar else { return nil }
                aimed = (fields[focus], bar)
            }
            return (texts, address)
        }
        return nil
    }

    /// Whether this app's keys still go to the field of the page that `page` put the cursor in, and the address bar
    /// of that window still passes `on`. Anywhere else on a page a letter can be a shortcut, such as the one that
    /// deletes the selected message in a mail list; and a page that went elsewhere is not the form any more.
    func aimedHasKeys(_ pid: pid_t, on fits: @Sendable (_ bar: String) -> Bool) -> Bool {
        guard let aimed, let focused = child(application(pid), kAXFocusedUIElementAttribute), CFEqual(aimed.field, focused) else { return false }
        return fits(value(aimed.bar, kAXValueAttribute) as? String ?? "")
    }

    /// The controls a model can aim at inside a screen area, front window first.
    func controls(in area: CGRect) -> (windows: [String], controls: [Control]) {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var pids: [pid_t] = []
        var titles: [String] = []
        for info in list where info[kCGWindowLayer as String] as? Int == 0 {
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != own,
                  let bounds = (info[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0 as CFDictionary) }),
                  bounds.intersects(area) else { continue }
            if !pids.contains(pid) { pids.append(pid) }
            let title = info[kCGWindowName as String] as? String ?? ""
            titles.append(Self.name(pid) + (title.isEmpty ? "" : " — " + ComputerSafety.appName(String(title.prefix(60)))))
        }
        var found: [Control] = []
        let deadline = ContinuousClock.now + .milliseconds(1500)
        for pid in pids.prefix(4) {
            var queue = children(application(pid), kAXWindowsAttribute).filter { frame($0)?.intersects(area) == true }
            var cursor = 0
            while cursor < queue.count, cursor < 700, found.count < 70, ContinuousClock.now < deadline {
                let element = queue[cursor]
                cursor += 1
                let role = text(element, kAXRoleAttribute)
                let subrole = text(element, kAXSubroleAttribute)
                if (Self.listed.contains(role) || Self.listed.contains(subrole)), value(element, kAXEnabledAttribute) as? Bool != false,
                   let box = frame(element), box.width > 2, box.height > 2, area.contains(CGPoint(x: box.midX, y: box.midY)) {
                    let name = secure(element) ? "password field" : label(element)
                    let point = CGPoint(x: box.midX, y: box.midY)
                    // A control under another window is not what a click at that point reaches.
                    if !(role == "AXCell" && name.isEmpty), locate(point)?.pid == pid {
                        found.append(Control(point: point, role: String(role.dropFirst(2)), label: name))
                    }
                }
                if role != "AXMenuBar" { queue.append(contentsOf: children(element).prefix(120)) }
            }
        }
        return (titles, found)
    }

    // MARK: Acting

    /// `own`: the point is on Amsi's screen. The menu bar there belongs to the user's front app, and the desktop and
    /// Dock only answer to the real pointer, so nothing outside an app's window or menu is clicked there.
    func click(_ point: CGPoint, kind: Click, own: Bool = false) async throws -> (pid: pid_t?, result: String) {
        guard let (element, pid) = locate(point) else {
            guard !own else { throw AmsiError("There is nothing to click at that point.") }
            try await borrow(point, kind: kind)
            return (nil, "clicked with the pointer; no control was reported there")
        }
        if own, window(of: element) == nil {
            let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
            var current = element, bar = false
            for _ in 0..<8 where !bar {
                bar = text(current, kAXRoleAttribute) == "AXMenuBar"
                guard let parent = child(current, kAXParentAttribute) else { break }
                current = parent
            }
            if bar || ["com.apple.dock", "com.apple.finder"].contains(bundle) {
                throw AmsiError("There is no app window at that point. Open an app here first; choose menus with the menu op.")
            }
        }
        guard !secure(element) else { throw AmsiError("That is a password field. Only the user types there.") }
        if let window = window(of: element) {
            // Raise inside the app so its keys reach this window. The user's front app does not change.
            AXUIElementPerformAction(window, kAXRaiseAction as CFString)
            AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        }
        let role = text(element, kAXRoleAttribute)
        let wanted: [String]
        switch kind {
        case .single: wanted = [kAXPressAction]
        case .double: wanted = ["AXOpen"]
        case .right: wanted = [kAXShowMenuAction]
        }
        // The point may be on a picture or text inside the real control: take the nearest field or control around it.
        var current = element
        for _ in 0..<6 {
            let roles = [text(current, kAXRoleAttribute), text(current, kAXSubroleAttribute)]
            if wanted == [kAXPressAction], roles.contains(where: Self.fields.contains) {
                guard AXUIElementSetAttributeValue(current, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success else { break }
                return (pid, "focused \(roles[0].dropFirst(2)) \"\(label(current))\"")
            }
            if let action = wanted.first(where: actions(current).contains) {
                let status = ComputerAccessibility.pressOnce(setTimeout: { _ = AXUIElementSetMessagingTimeout(current, $0) }) {
                    AXUIElementPerformAction(current, action as CFString)
                }
                // A button that opens a dialog may answer late. Never repeat it: the next image shows what happened.
                guard status == .success || status == .cannotComplete else { throw ComputerActionError.failed }
                return (pid, "\(wanted == [kAXPressAction] ? "pressed" : kind.rawValue) \(roles[0].dropFirst(2)) \"\(label(current))\"")
            }
            guard let parent = child(current, kAXParentAttribute) else { break }
            current = parent
        }
        try await borrow(point, kind: kind)
        return (pid, "clicked with the pointer on \(role.dropFirst(2)) \"\(label(element))\"")
    }

    /// Some targets have no accessibility action (a canvas, a custom web control). Use the real pointer
    /// for a moment, only while the user is not using it, then give pointer and front app back.
    private func borrow(_ point: CGPoint, to end: CGPoint? = nil, kind: Click) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: CGEventType(rawValue: ~0)!) < 0.4 {
            guard ContinuousClock.now < deadline else {
                throw AmsiError("The user is using the pointer. This target needs the real pointer: try again in a moment.")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        let saved = CGEvent(source: nil)?.location
        let front = await MainActor.run { NSWorkspace.shared.frontmostApplication }
        let button: CGMouseButton = kind == .right ? .right : .left
        let down: CGEventType = kind == .right ? .rightMouseDown : .leftMouseDown
        let up: CGEventType = kind == .right ? .rightMouseUp : .leftMouseUp
        func post(_ type: CGEventType, _ at: CGPoint, state: Int64) {
            guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: at, mouseButton: button) else { return }
            event.setIntegerValueField(.mouseEventClickState, value: state)
            event.post(tap: .cghidEventTap)
            usleep(30_000)
        }
        post(.mouseMoved, point, state: 0)
        for state in 1...(kind == .double ? 2 : 1) {
            post(down, point, state: Int64(state))
            if let end {
                for step in 1...8 {
                    let t = CGFloat(step) / 8
                    post(.leftMouseDragged, CGPoint(x: point.x + (end.x - point.x) * t, y: point.y + (end.y - point.y) * t), state: 1)
                }
            }
            post(up, end ?? point, state: Int64(state))
        }
        if let saved { CGWarpMouseCursorPosition(saved) }
        await MainActor.run { Self.giveFront(front) }
    }

    func drag(from start: CGPoint, to end: CGPoint) async throws {
        try await borrow(start, to: end, kind: .single)
    }

    private func post(_ code: CGKeyCode, flags: CGEventFlags = [], unicode: [UniChar] = [], pid: pid_t) {
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { continue }
            event.flags = flags
            if !unicode.isEmpty { event.keyboardSetUnicodeString(stringLength: unicode.count, unicodeString: unicode) }
            event.postToPid(pid)
            usleep(4_000)
        }
    }

    /// Keys and menu choices act on the app's key window. Make that a window on the screen Amsi works on, so they never
    /// land in a window the user has open in the same app.
    func aimKeys(_ pid: pid_t, in area: CGRect) throws {
        func inside(_ window: AXUIElement) -> Bool { self.inside(window, area) }
        let all = windows(pid)
        let app = application(pid)
        if all.isEmpty || (child(app, kAXFocusedWindowAttribute) ?? child(app, kAXMainWindowAttribute)).map(inside) == true { return }
        guard let window = all.first(where: inside) else {
            throw AmsiError("That app has no window on this screen. Open one here or move one here first.")
        }
        // The key window is the user's and they are in this app now: taking it would send their typing to Amsi's window.
        guard NSRunningApplication(processIdentifier: pid)?.isActive != true else {
            throw AmsiError("The user is working in that app right now. Use another app, or wait until they have left it.")
        }
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
    }

    func type(_ text: String, pid: pid_t) throws {
        guard focus(pid)?.secure != true else { throw AmsiError("That is a password field. Only the user types there.") }
        for character in text {
            try Task.checkCancellation()
            switch character {
            case "\n": post(36, pid: pid)
            case "\t": post(48, pid: pid)
            default: post(0, unicode: Array(String(character).utf16), pid: pid)
            }
        }
    }

    static func stroke(_ combo: String) -> (code: CGKeyCode, flags: CGEventFlags)? {
        let named: [String: CGKeyCode] = [
            "return": 36, "enter": 36, "tab": 48, "space": 49, "delete": 51, "backspace": 51, "escape": 53, "esc": 53,
            "forwarddelete": 117, "left": 123, "right": 124, "down": 125, "up": 126, "home": 115, "end": 119,
            "pageup": 116, "pagedown": 121,
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14,
            "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27,
            "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41,
            "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "`": 50,
        ]
        let modifiers: [String: CGEventFlags] = [
            "cmd": .maskCommand, "command": .maskCommand, "shift": .maskShift, "alt": .maskAlternate, "option": .maskAlternate,
            "opt": .maskAlternate, "ctrl": .maskControl, "control": .maskControl,
        ]
        var flags: CGEventFlags = []
        var code: CGKeyCode?
        for part in combo.lowercased().split(separator: "+").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            if let modifier = modifiers[part] {
                flags.insert(modifier)
            } else if let key = named[part], code == nil {
                code = key
            } else {
                return nil
            }
        }
        return code.map { ($0, flags) }
    }

    func key(_ combo: String, pid: pid_t) throws {
        guard let stroke = Self.stroke(combo) else {
            throw AmsiError("Unknown key. Use names such as return, tab, escape, pagedown, cmd+l, cmd+shift+t.")
        }
        post(stroke.code, flags: stroke.flags, pid: pid)
    }

    func scroll(_ point: CGPoint, down: Bool) throws -> (pid: pid_t, result: String) {
        guard let (element, pid) = locate(point) else { throw AmsiError("Nothing to scroll at that point.") }
        var current = element
        for _ in 0..<12 {
            if text(current, kAXRoleAttribute) == "AXScrollArea", let bar = child(current, kAXVerticalScrollBarAttribute),
               let position = value(bar, kAXValueAttribute) as? Double {
                let next = max(0, min(1, position + (down ? 0.25 : -0.25)))
                if AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, NSNumber(value: next)) == .success {
                    return (pid, "scrolled to \(Int(next * 100))%")
                }
            }
            guard let parent = child(current, kAXParentAttribute) else { break }
            current = parent
        }
        post(down ? 121 : 116, pid: pid)
        return (pid, "sent page \(down ? "down" : "up")")
    }

    /// The menu bar on screen belongs to the user's front app. Reach another app's menus through accessibility.
    func menu(_ path: [String], pid: pid_t) throws -> String {
        guard var current = child(application(pid), kAXMenuBarAttribute), !path.isEmpty else { throw AmsiError("This app has no menu bar.") }
        for (index, name) in path.enumerated() {
            let items = children(current).flatMap { text($0, kAXRoleAttribute) == "AXMenu" ? children($0) : [$0] }
            guard let item = items.first(where: { text($0, kAXTitleAttribute).caseInsensitiveCompare(name) == .orderedSame }) else {
                let offered = items.map { text($0, kAXTitleAttribute) }.filter { !$0.isEmpty }.prefix(30).joined(separator: ", ")
                throw AmsiError("No menu item \"\(name)\". Available: \(offered)")
            }
            if index == path.count - 1 {
                guard AXUIElementPerformAction(item, kAXPressAction as CFString) == .success else { throw ComputerActionError.failed }
            }
            current = item
        }
        return "chose " + path.joined(separator: " > ")
    }

    // MARK: Apps and windows

    private func place(_ window: AXUIElement, in bounds: CGRect) {
        var origin = CGPoint(x: bounds.minX + 40, y: bounds.minY + 40)
        guard let position = AXValueCreate(.cgPoint, &origin) else { return }
        AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, position)
        if let current = frame(window), current.width > bounds.width - 80 || current.height > bounds.height - 80 {
            var size = CGSize(width: min(current.width, bounds.width - 80), height: min(current.height, bounds.height - 80))
            if let value = AXValueCreate(.cgSize, &size) { AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, value) }
        }
    }

    /// Moves a window from the other screen, never one that is already there: the front one when it qualifies.
    func moveFrontWindow(_ pid: pid_t, into bounds: CGRect, amsi: CGRect) throws {
        // The main window, not the focused one: with a sheet open the focused one is the sheet, and a sheet cannot move.
        let window = ([child(application(pid), kAXMainWindowAttribute)].compactMap { $0 } + windows(pid)).first { inside($0, amsi) != (bounds == amsi) }
        guard let window else { throw AmsiError("That app has no window on the other screen.") }
        place(window, in: bounds)
        guard inside(window, amsi) == (bounds == amsi) else { throw AmsiError("That window did not move.") }
    }

    private func windows(_ pid: pid_t) -> [AXUIElement] { children(application(pid), kAXWindowsAttribute) }

    /// Puts an app in front. Not with activate(): from an app in the background macOS ignores that (it returned false,
    /// measured 2026-12-20), and Amsi Lab is in the background while the user works elsewhere.
    nonisolated static func giveFront(_ app: NSRunningApplication?) {
        guard let app, NSWorkspace.shared.frontmostApplication != app, let url = app.bundleURL else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    private var before: (pid: pid_t, windows: [AXUIElement])?

    /// Call before an action, so a dialog that the action opens can be told from the ones the user has open.
    func remember(_ pid: pid_t) { before = (pid, windows(pid)) }

    /// An app shows its question ("Delete?") on the main screen. Bring the ones the last action opened to Amsi's screen,
    /// where Amsi sees them. Never a system dialog: that one is for the user.
    func adoptDialogs(_ pid: pid_t, into bounds: CGRect) {
        guard let before, before.pid == pid else { return }
        self.before = nil
        for window in windows(pid) where text(window, kAXSubroleAttribute) == "AXDialog"
            && !inside(window, bounds) && !before.windows.contains(where: { CFEqual($0, window) }) {
            place(window, in: bounds)
        }
    }

    /// Wait for a window that was not there before, and put it on Amsi's screen.
    private func adopt(_ pid: pid_t, known: [AXUIElement], bounds: CGRect, seconds: Int) async throws -> Bool {
        for _ in 0..<(seconds * 5) {
            let fresh = windows(pid).filter { window in !known.contains(where: { CFEqual($0, window) }) }
            if !fresh.isEmpty {
                fresh.forEach { place($0, in: bounds) }
                return true
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        return false
    }

    private func inside(_ window: AXUIElement, _ area: CGRect) -> Bool {
        frame(window).map { area.contains(CGPoint(x: $0.midX, y: $0.midY)) } ?? false
    }

    /// Chooses the app's own "New Window" menu item, which works while the app is in the background.
    private func newWindow(_ pid: pid_t) -> Bool {
        let names = ["New Window", "Nieuw venster", "New Finder Window", "Nieuw Finder-venster"]
        guard let bar = child(application(pid), kAXMenuBarAttribute) else { return false }
        for menu in children(bar).dropFirst().prefix(4) {
            for item in children(menu).flatMap({ children($0) }) where names.contains(text(item, kAXTitleAttribute)) && children(item).isEmpty {
                return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
            }
        }
        return false
    }

    /// Start or reach an app without activating it. A new app opens on Amsi's screen; a running one stays where the user has it.
    /// `fresh`: the address gets a window of its own on Amsi's screen, beside the ones that are there. `halted`:
    /// asked before the window opens and before each piece of the address; when it says yes, nothing more is done.
    func open(
        _ url: URL, document: URL? = nil, into bounds: CGRect, fresh: Bool = false, halted: (@Sendable () async -> Bool)? = nil
    ) async throws -> (pid: pid_t, result: String) {
        if let halted, await halted() { throw AmsiError("Stopped.") }
        let identifier = Bundle(url: url)?.bundleIdentifier ?? ""
        let front = await MainActor.run { NSWorkspace.shared.frontmostApplication }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: identifier).first { !$0.isTerminated }
        let known = running.map { windows($0.processIdentifier) } ?? []
        // A running app without a window gets one from the reopen request below; with windows it keeps them where they are.
        if let running, document == nil, !known.isEmpty {
            let pid = running.processIdentifier
            if known.contains(where: { inside($0, bounds) }) { return (pid, "already open on this screen") }
            // Its windows are the user's: ask the app for a window of Amsi's own.
            if newWindow(pid), try await adopt(pid, known: known, bounds: bounds, seconds: 3) {
                await MainActor.run { if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { Self.giveFront(front) } }
                return (pid, "already running; opened a new window of it on this screen")
            }
            return (pid, "already running, its windows are on the user's screen. {\"op\":\"move_window\",\"text\":\"amsi\"} brings its front window here.")
        }
        // A running browser gets the address typed into a window of Amsi's own: asked to open it, a browser takes the front.
        if let running, let document {
            let pid = running.processIdentifier
            var mine = !fresh && known.contains { inside($0, bounds) }
            if !mine, newWindow(pid) { mine = try await adopt(pid, known: known, bounds: bounds, seconds: 3) }
            if mine, !AmsiSafety.runsCommands(app: Self.name(pid), bundle: identifier) {
                try await Task.sleep(for: .milliseconds(400))
                try aimKeys(pid, in: bounds)
                try key("cmd+l", pid: pid)
                try await Task.sleep(for: .milliseconds(300))
                // Only an address field gets the text: typed anywhere else, an address could run as a command.
                if let field = child(application(pid), kAXFocusedUIElementAttribute), text(field, kAXRoleAttribute) == kAXTextFieldRole as String,
                   window(of: field).map({ inside($0, bounds) }) == true {
                    // In pieces, each only while that field of Amsi's own window still has the keys: after a click in
                    // another window of this browser the rest of the address, and the Return, would go there.
                    func holds() -> Bool { child(application(pid), kAXFocusedUIElementAttribute).map { CFEqual($0, field) } == true }
                    var rest = Substring(document.absoluteString)
                    while !rest.isEmpty {
                        if let halted, await halted() { throw AmsiError("Stopped.") }
                        guard holds() else { throw AmsiError("The address field lost the keys. Nothing more was typed.") }
                        try type(String(rest.prefix(24)), pid: pid)
                        rest = rest.dropFirst(24)
                    }
                    guard holds() else { throw AmsiError("The address field lost the keys. Nothing more was typed.") }
                    // Drops an ending the browser added from its history.
                    try key("forwarddelete", pid: pid)
                    try key("return", pid: pid)
                    await MainActor.run { if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { Self.giveFront(front) } }
                    return (pid, "opened on this screen")
                }
            }
        }
        let app: NSRunningApplication
        if let running, let document, Self.chromium(identifier) {
            // An address that carries text of its own, such as a mail, never goes on a command line: other processes can read it there.
            guard !fresh else { throw AmsiError("The browser gave no window on this screen to type the address into.") }
            // A running Chromium browser only opens a separate window when asked on its command line.
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            process.arguments = ["-g", "-n", "-a", url.path, "--args", "--new-window", document.absoluteString]
            try process.run()
            app = running
        } else {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            configuration.addsToRecentItems = false
            if let document {
                app = try await NSWorkspace.shared.open([document], withApplicationAt: url, configuration: configuration)
            } else {
                app = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
            }
        }
        let pid = app.processIdentifier
        let adopted = try await adopt(pid, known: known, bounds: bounds, seconds: running == nil ? 10 : 3)
        // Some apps take the front when they start, whatever was asked.
        await MainActor.run { if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { Self.giveFront(front) } }
        if adopted { return (pid, "opened on this screen") }
        if document == nil { return (pid, "running, but no window appeared yet. Open one from its menu, then look again.") }
        return (pid, "opened in the browser window on the user's screen. {\"op\":\"move_window\",\"text\":\"amsi\"} brings that window here.")
    }
}
