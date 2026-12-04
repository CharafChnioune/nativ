import Foundation

/// A plain copy of one element of another app's accessibility tree. Parsers work
/// on these values only, so they can be tested from saved trees.
struct MeetingAXNode: Codable, Equatable, Sendable {
    var role: String
    var subrole: String?
    var title: String?
    /// The accessibility description (a web page's `aria-label`).
    var label: String?
    var value: String?
    /// The DOM id of a web element.
    var id: String?
    /// Host and first path component of a web area's address; never the full URL.
    var url: String?
    /// DOM classes of a web element. `nil` means the app does not expose them.
    var classes: [String]?
    var children: [MeetingAXNode]?

    init(role: String, subrole: String? = nil, title: String? = nil, label: String? = nil, value: String? = nil,
         id: String? = nil, url: String? = nil, classes: [String]? = nil, children: [MeetingAXNode]? = nil) {
        self.role = role
        self.subrole = subrole
        self.title = title
        self.label = label
        self.value = value
        self.id = id
        self.url = url
        self.classes = classes
        self.children = children
    }

    /// The element's own readable text.
    var text: String? {
        [label, title, value].lazy.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
    }

    var isText: Bool { role == "AXStaticText" }

    func hasClass(_ name: String) -> Bool { classes?.contains(name) == true }

    func hasClass(containing fragment: String) -> Bool {
        classes?.contains { $0.localizedCaseInsensitiveContains(fragment) } == true
    }

    /// Depth-first walk of this element and everything below it. Return `false` to skip an element's children.
    func walk(_ visit: (MeetingAXNode) -> Bool) {
        var stack = [self]
        while let node = stack.popLast() {
            if visit(node), let children = node.children { stack.append(contentsOf: children.reversed()) }
        }
    }

    func first(where matches: (MeetingAXNode) -> Bool) -> MeetingAXNode? {
        var found: MeetingAXNode?
        walk { node in
            if found != nil { return false }
            if matches(node) {
                found = node
                return false
            }
            return true
        }
        return found
    }

    func all(where matches: (MeetingAXNode) -> Bool) -> [MeetingAXNode] {
        var found: [MeetingAXNode] = []
        walk { node in
            if matches(node) { found.append(node) }
            return true
        }
        return found
    }

    /// Text runs below this element, in reading order.
    var texts: [String] {
        var result: [String] = []
        walk { node in
            if node.isText, let text = node.value ?? node.title ?? node.label {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { result.append(trimmed) }
                return false
            }
            return true
        }
        return result
    }

    var count: Int {
        var total = 0
        walk { _ in
            total += 1
            return true
        }
        return total
    }

    /// Child indexes from this element down to the smallest element containing every match.
    func pathToCommonAncestor(of matches: (MeetingAXNode) -> Bool) -> [Int]? {
        func paths(_ node: MeetingAXNode, _ prefix: [Int], into result: inout [[Int]]) {
            if matches(node) { result.append(prefix) }
            for (index, child) in (node.children ?? []).enumerated() { paths(child, prefix + [index], into: &result) }
        }
        var found: [[Int]] = []
        paths(self, [], into: &found)
        guard var common = found.first else { return nil }
        for path in found.dropFirst() {
            var shared = 0
            while shared < common.count, shared < path.count, common[shared] == path[shared] { shared += 1 }
            common = Array(common.prefix(shared))
        }
        // A single match: read its parent, so siblings that appear later are seen too.
        return found.count == 1 ? Array(common.dropLast()) : common
    }

    func node(at path: [Int]) -> MeetingAXNode? {
        var node = self
        for index in path {
            guard let children = node.children, children.indices.contains(index) else { return nil }
            node = children[index]
        }
        return node
    }

    /// The same tree with every letter and digit replaced, for sharing a snapshot
    /// without names. Roles, ids and classes stay: they are what parsers key on.
    func maskingText() -> MeetingAXNode {
        func mask(_ text: String?) -> String? {
            text.map { String($0.map { $0.isUppercase ? "X" : $0.isLetter ? "x" : $0.isNumber ? "0" : $0 }) }
        }
        var copy = self
        copy.title = mask(title)
        copy.label = mask(label)
        copy.value = mask(value)
        copy.children = children?.map { $0.maskingText() }
        return copy
    }
}

/// What a provider understood from one look at the meeting window.
struct MeetingReading: Equatable, Sendable {
    /// The window shows a call in progress (not a lobby, a chat or another page).
    var inMeeting = false
    /// Participant labels exactly as shown.
    var roster: [String] = []
    var selfName: String?
    /// Labels currently marked as speaking.
    var speaking: [String] = []
    /// False when participants were readable but this app or language gives no speaking marker.
    var hasSpeakingMarker = true
    /// Visible caption lines, oldest first.
    var captions: [Caption] = []

    struct Caption: Equatable, Sendable {
        var name: String
        var text: String
    }
}

/// A saved look at a meeting window: the diagnostics export and the test-fixture format.
struct MeetingUISnapshot: Codable, Equatable, Sendable {
    var bundleID: String?
    var appVersion: String?
    var systemVersion: String?
    var locales: [String]?
    var host: String?
    var provider: String?
    /// Which attribute was set to make the web content readable, if any.
    var webAccessibility: String?
    var nodeCount: Int?
    var truncated: Bool?
    var seconds: Double?
    var masked: Bool?
    var tree: MeetingAXNode
}
