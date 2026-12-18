import AppKit
import SwiftUI

/// A local monitor sees only the composer's key window. No system-wide shortcut or keyboard permission.
struct ComputerHotKey: NSViewRepresentable {
    let hold: @MainActor (Bool) -> Void
    let cancel: @MainActor () -> Bool

    func makeNSView(context: Context) -> KeyView { KeyView() }
    func updateNSView(_ view: KeyView, context: Context) {
        view.hold = hold
        view.cancel = cancel
    }

    final class KeyView: NSView {
        var hold: (@MainActor (Bool) -> Void)?
        var cancel: (@MainActor () -> Bool)?
        private var monitor: Any?
        private var held = false

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            NotificationCenter.default.removeObserver(self)
            held = false
            guard let window else { return }
            NotificationCenter.default.addObserver(self, selector: #selector(stop(_:)),
                name: NSWindow.didResignKeyNotification, object: window)
            NotificationCenter.default.addObserver(self, selector: #selector(stop(_:)),
                name: NSWindow.willCloseNotification, object: window)
            NotificationCenter.default.addObserver(self, selector: #selector(visibilityChanged(_:)),
                name: NSWindow.didChangeOcclusionStateNotification, object: window)
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
                let handled = MainActor.assumeIsolated { self?.consume(event) == true }
                return handled ? nil : event
            }
        }

        isolated deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }

        @objc private func stop(_ notification: Notification) {
            held = false
            _ = cancel?()
        }

        @objc private func visibilityChanged(_ notification: Notification) {
            if window?.occlusionState.contains(.visible) != true { stop(notification) }
        }

        private func consume(_ event: NSEvent) -> Bool {
            guard let window, window.isKeyWindow, NSApp.isActive, window.isVisible, !window.isMiniaturized,
                  window.occlusionState.contains(.visible), !isHiddenOrHasHiddenAncestor, !visibleRect.isEmpty,
                  event.window == nil || event.window === window else { return false }
            if event.type == .keyDown, event.keyCode == 53 {
                held = false
                return cancel?() == true
            }
            let chord = event.modifierFlags.intersection([.command, .option, .control, .shift]) == [.command, .option]
            if held && ((event.type == .keyUp && event.keyCode == 15) || (event.type == .flagsChanged && !chord)) {
                held = false
                hold?(false)
                return event.type == .keyUp
            }
            guard event.type == .keyDown, event.keyCode == 15, chord else { return false }
            if !held && !event.isARepeat {
                held = true
                hold?(true)
            }
            return true
        }
    }
}
