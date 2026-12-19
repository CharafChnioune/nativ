import AppKit
import SwiftUI

/// Confines pointer tracking, the responder chain and trackpad gestures to this canvas.
/// All selection and document changes are owned by the SwiftUI view.
struct StudioCanvasInput: NSViewRepresentable {
    let press: (CGPoint, Bool) -> Void
    let move: (CGPoint) -> Void
    let release: (CGPoint) -> Void
    let pan: (CGSize) -> Void
    let magnify: (CGPoint, CGFloat) -> Void
    let key: (NSEvent) -> Bool
    let selectAll: () -> Void

    func makeNSView(context: Context) -> Surface {
        let surface = Surface()
        surface.input = self
        surface.setAccessibilityElement(false)
        return surface
    }

    func updateNSView(_ surface: Surface, context: Context) {
        surface.input = self
    }

    static func dismantleNSView(_ surface: Surface, coordinator: ()) {
        surface.input = nil
    }

    final class Surface: NSView {
        var input: StudioCanvasInput?
        override var isFlipped: Bool { true }
        override var acceptsFirstResponder: Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }

        private func location(_ event: NSEvent) -> CGPoint {
            convert(event.locationInWindow, from: nil)
        }

        override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            let extend = !event.modifierFlags.intersection([.shift, .command]).isEmpty
            input?.press(location(event), extend)
        }

        override func mouseDragged(with event: NSEvent) {
            input?.move(location(event))
        }

        override func mouseUp(with event: NSEvent) {
            input?.release(location(event))
        }

        override func scrollWheel(with event: NSEvent) {
            let unit: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 16
            if event.modifierFlags.contains(.command) {
                input?.magnify(location(event), exp(event.scrollingDeltaY * unit / 180))
            } else {
                input?.pan(CGSize(width: event.scrollingDeltaX * unit, height: event.scrollingDeltaY * unit))
            }
        }

        override func magnify(with event: NSEvent) {
            input?.magnify(location(event), 1 + event.magnification)
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if window?.firstResponder === self, event.modifierFlags.contains(.command),
               input?.key(event) == true { return true }
            return super.performKeyEquivalent(with: event)
        }

        override func keyDown(with event: NSEvent) {
            if input?.key(event) != true { super.keyDown(with: event) }
        }

        override func selectAll(_ sender: Any?) {
            input?.selectAll()
        }
    }
}
