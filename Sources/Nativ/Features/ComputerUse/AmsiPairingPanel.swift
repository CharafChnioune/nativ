import AppKit

/// A pending pairing must leave the main actor free to receive signed events and interruptions.
@MainActor
final class AmsiPairingPanel: NSObject, NSWindowDelegate {
    let window = NSPanel(contentRect: .zero, styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false)
    let deny = NSButton(title: String(localized: "Deny"), target: nil, action: nil)
    let allow = NSButton(title: String(localized: "Allow"), target: nil, action: nil)
    private var completion: ((Bool) -> Void)?

    init(name: String, mark: String, scope: String, warning: String, completion: @escaping (Bool) -> Void) {
        self.completion = completion
        super.init()
        window.title = "Amsi Lab"
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.level = .floating
        window.isFloatingPanel = true
        window.hidesOnDeactivate = false
        window.becomesKeyOnlyIfNeeded = false
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.delegate = self
        let width: CGFloat = 396
        func label(_ text: String, _ font: NSFont, width: CGFloat, secondary: Bool = false) -> NSTextField {
            let field = NSTextField(wrappingLabelWithString: text)
            field.font = font
            field.textColor = secondary ? .secondaryLabelColor : .labelColor
            field.maximumNumberOfLines = 0
            field.preferredMaxLayoutWidth = width
            field.widthAnchor.constraint(equalToConstant: width).isActive = true
            field.setContentCompressionResistancePriority(.required, for: .vertical)
            return field
        }
        let icon = NSImageView(image: NSApp.applicationIconImage)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.widthAnchor.constraint(equalToConstant: 52).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 52).isActive = true
        let heading = NSStackView(views: [
            label(name, .systemFont(ofSize: 21, weight: .semibold), width: width - 64),
            label(String(localized: "Requests access until Amsi Lab quits."), .systemFont(ofSize: 13), width: width - 64, secondary: true)
        ])
        heading.orientation = .vertical
        heading.alignment = .leading
        heading.spacing = 3
        let header = NSStackView(views: [icon, heading])
        header.spacing = 12
        header.alignment = .centerY
        let line = NSBox()
        line.boxType = .separator
        line.widthAnchor.constraint(equalToConstant: width).isActive = true
        let code = label(mark, .monospacedSystemFont(ofSize: 19, weight: .semibold), width: width)
        code.alignment = .center
        let compare = label(String(localized: "Check that the code matches the one in the other app. Only allow an app you trust."),
                            .systemFont(ofSize: 13), width: width, secondary: true)
        compare.alignment = .center
        let access = label(scope, .systemFont(ofSize: 14, weight: .semibold), width: width)
        let details = label(warning, .systemFont(ofSize: 14), width: width)
        for button in [deny, allow] {
            button.bezelStyle = .rounded
            button.controlSize = .large
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: 104).isActive = true
            button.target = self
            button.action = #selector(choose(_:))
        }
        deny.keyEquivalent = "\u{1b}"
        let buttons = NSStackView(views: [NSView(), deny, allow])
        buttons.widthAnchor.constraint(equalToConstant: width).isActive = true
        let content = NSStackView(views: [header, line, access, details, code, compare, buttons])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 16
        content.edgeInsets = NSEdgeInsets(top: 18, left: 24, bottom: 20, right: 24)
        content.setCustomSpacing(6, after: access)
        content.setCustomSpacing(24, after: details)
        content.setCustomSpacing(6, after: code)
        content.setCustomSpacing(22, after: compare)
        window.contentView = content
        window.setContentSize(content.fittingSize)
        content.layoutSubtreeIfNeeded()
    }

    func show() {
        let mouse = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main {
            let visible = screen.visibleFrame
            window.setFrameOrigin(NSPoint(x: (visible.midX - window.frame.width / 2).rounded(),
                                          y: (visible.midY - window.frame.height / 2).rounded()))
        }
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(deny)
        window.displayIfNeeded()
    }

    @objc private func choose(_ button: NSButton) { finish(button === allow) }
    func windowWillClose(_ notification: Notification) { finish(false) }

    func finish(_ accepted: Bool = false) {
        guard let completion else { return }
        self.completion = nil
        window.delegate = nil
        window.orderOut(nil)
        completion(accepted)
    }
}
