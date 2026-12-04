@preconcurrency import ApplicationServices
import Foundation

/// Reads another app's accessibility tree into plain values. Accessibility calls are
/// blocking messages to the other app, so they all run here, on one queue of their
/// own, and only copies leave this actor.
actor MeetingAXReader {
    struct Limits: Sendable {
        var nodes = 4_000
        var depth = 80
        var childrenPerNode = 400
        var seconds = 0.4

        /// Re-reading only the part of the window that holds participants and captions.
        static let focused = Limits(nodes: 800, depth: 80, childrenPerNode: 400, seconds: 0.12)
        /// A one-off export for diagnostics.
        static let snapshot = Limits(nodes: 20_000, depth: 120, childrenPerNode: 2_000, seconds: 5)
    }

    enum Failure: String, Sendable {
        case noWindow
        /// The app did not answer in time; reading it harder would only make it stutter.
        case unresponsive
    }

    struct Scan: Sendable {
        var tree: MeetingAXNode?
        var failure: Failure?
        /// A budget ran out before the whole window was read.
        var truncated = false
        var nodes = 0
        var seconds = 0.0
    }

    struct Window: Sendable {
        var title: String?
        /// "host/first-path-component" of the page shown, for browser windows.
        var address: String?
        var isMinimized = false
        var isMain = false
    }

    private let queue = DispatchSerialQueue(label: "io.github.charafchnioune.nativ.meeting-observation.ax", qos: .utility)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    /// Per app: the attribute this reader switched on to make web content readable.
    private var enabledWebAccessibility: [pid_t: String] = [:]

    private static let messagingTimeout: Float = 0.25
    private static let textLimit = 400
    private static let attributes = [
        "AXRole", "AXSubrole", "AXTitle", "AXDescription", "AXValue", "AXChildren",
        "AXDOMClassList", "AXDOMIdentifier", "AXURL",
    ]

    // MARK: Windows

    func windows(of processID: pid_t, readAddress: Bool) -> [Window] {
        Self.windowElements(of: processID).map { element in
            var window = Window(title: Self.string(element, kAXTitleAttribute),
                                isMinimized: Self.bool(element, kAXMinimizedAttribute),
                                isMain: Self.bool(element, kAXMainAttribute))
            if readAddress { window.address = Self.address(ofWindow: element) }
            return window
        }
    }

    private static func windowElements(of processID: pid_t) -> [AXUIElement] {
        let application = AXUIElementCreateApplication(processID)
        AXUIElementSetMessagingTimeout(application, messagingTimeout)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &value) == .success else { return [] }
        return elements(value)
    }

    private static func elements(_ value: CFTypeRef?) -> [AXUIElement] {
        guard let items = value as? [AnyObject] else { return [] }
        return items.compactMap { item in
            // The array holds opaque CoreFoundation references; check before treating one as an element.
            CFGetTypeID(item) == AXUIElementGetTypeID() ? (item as! AXUIElement) : nil
        }
    }

    private static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private static func bool(_ element: AXUIElement, _ attribute: String) -> Bool {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return false }
        return (value as? Bool) ?? false
    }

    /// Finds the address of the page in a browser window without reading the page itself:
    /// the window's document, a web area's own address, or the text of the address field.
    private static func address(ofWindow window: AXUIElement) -> String? {
        if let document = string(window, kAXDocumentAttribute), let url = URL(string: document),
           let address = MeetingHost.address(of: url) {
            return address
        }
        var queue = [window]
        var visited = 0
        var fromField: String?
        while !queue.isEmpty, visited < 400 {
            let element = queue.removeFirst()
            visited += 1
            guard let (node, children) = read(element) else { continue }
            if node.role == "AXWebArea" { return node.url ?? fromField }
            if fromField == nil, node.role == "AXTextField", let text = node.value, !text.contains(" "),
               text.contains(".") || text.hasPrefix("localhost"),
               let url = URL(string: text.contains("://") ? text : "https://" + text) {
                fromField = MeetingHost.address(of: url)
            }
            if node.role != "AXMenuBar", node.role != "AXMenu" { queue.append(contentsOf: children.prefix(60)) }
        }
        return fromField
    }

    // MARK: Reading a tree

    /// One round trip to the other app for everything the parsers use.
    private static func read(_ element: AXUIElement) -> (MeetingAXNode, [AXUIElement])? {
        AXUIElementSetMessagingTimeout(element, messagingTimeout)
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, attributes as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &values) == .success,
              let list = values as? [AnyObject], list.count == 9 else { return nil }
        func text(_ index: Int) -> String? {
            guard let value = list[index] as? String, !value.isEmpty else { return nil }
            return String(value.prefix(textLimit))
        }
        let url = (list[8] as? URL) ?? (list[8] as? String).flatMap { URL(string: $0) }
        let address = url.flatMap { MeetingHost.address(of: $0) }
        let node = MeetingAXNode(role: text(0) ?? "", subrole: text(1), title: text(2), label: text(3), value: text(4),
                                 id: text(7), url: address, classes: list[6] as? [String])
        return (node, elements(list[5]))
    }

    /// Reads one window of an app breadth-first, so a large side panel cannot use up the
    /// budget before the participants are reached. With `path`, only the element at those
    /// child indexes (from the window) and what is below it is read.
    func scan(processID: pid_t, windowTitle: String?, path: [Int]?, limits: Limits = .init()) -> Scan {
        let started = DispatchTime.now()
        var scan = Scan()
        let windows = Self.windowElements(of: processID)
        guard var root = windows.first(where: { windowTitle != nil && Self.string($0, kAXTitleAttribute) == windowTitle })
            ?? windows.first(where: { Self.bool($0, kAXMainAttribute) }) ?? windows.first else {
            scan.failure = .noWindow
            return scan
        }
        for index in path ?? [] {
            guard let (_, children) = Self.read(root), children.indices.contains(index) else {
                // The page was rebuilt since the last full read: the caller starts over.
                scan.failure = .noWindow
                return scan
            }
            root = children[index]
        }

        struct Entry {
            var node: MeetingAXNode?
            var children: [Int] = []
        }
        var entries = [Entry()]
        var pending: [(element: AXUIElement, index: Int, depth: Int)] = [(root, 0, 0)]
        var cursor = 0
        var misses = 0
        let deadline = started.uptimeNanoseconds + UInt64(limits.seconds * 1_000_000_000)
        while cursor < pending.count {
            guard DispatchTime.now().uptimeNanoseconds < deadline else {
                scan.truncated = true
                break
            }
            let (element, index, depth) = pending[cursor]
            cursor += 1
            guard let (node, children) = Self.read(element) else {
                misses += 1
                if misses >= 2, scan.nodes == 0 || cursor <= 3 {
                    scan.failure = .unresponsive
                    return scan
                }
                continue
            }
            entries[index].node = node
            scan.nodes += 1
            guard depth < limits.depth else {
                if !children.isEmpty { scan.truncated = true }
                continue
            }
            if children.count > limits.childrenPerNode { scan.truncated = true }
            for child in children.prefix(limits.childrenPerNode) {
                guard entries.count < limits.nodes else {
                    scan.truncated = true
                    break
                }
                entries.append(Entry())
                entries[index].children.append(entries.count - 1)
                pending.append((child, entries.count - 1, depth + 1))
            }
        }
        if cursor < pending.count { scan.truncated = true }

        func assemble(_ index: Int) -> MeetingAXNode? {
            guard var node = entries[index].node else { return nil }
            let children = entries[index].children.compactMap(assemble)
            node.children = children.isEmpty ? nil : children
            return node
        }
        scan.tree = assemble(0)
        if scan.tree == nil { scan.failure = .unresponsive }
        scan.seconds = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000_000
        return scan
    }

    // MARK: Web content

    /// Browsers build the accessibility tree of web pages only when asked. Returns the
    /// attribute that is (now) on, or nil when this kind of app has no such switch.
    func enableWebAccessibility(processID: pid_t, engine: MeetingHost.Engine) -> String? {
        let attribute: String
        switch engine {
        case .chromium: attribute = "AXEnhancedUserInterface"
        case .electron: attribute = "AXManualAccessibility"
        case .webkit, .gecko, .native: return nil
        }
        let application = AXUIElementCreateApplication(processID)
        AXUIElementSetMessagingTimeout(application, Self.messagingTimeout)
        // Already on (VoiceOver, another tool): use it, and leave it alone afterwards.
        if Self.bool(application, attribute) { return attribute }
        guard AXUIElementSetAttributeValue(application, attribute as CFString, kCFBooleanTrue) == .success else { return nil }
        enabledWebAccessibility[processID] = attribute
        return attribute
    }

    /// Switches off what this reader switched on, so browsers stop paying for it.
    func restoreWebAccessibility(keepForAssistiveTechnology: Bool) {
        defer { enabledWebAccessibility = [:] }
        guard !keepForAssistiveTechnology else { return }
        for (processID, attribute) in enabledWebAccessibility {
            let application = AXUIElementCreateApplication(processID)
            AXUIElementSetMessagingTimeout(application, Self.messagingTimeout)
            AXUIElementSetAttributeValue(application, attribute as CFString, kCFBooleanFalse)
        }
    }
}
