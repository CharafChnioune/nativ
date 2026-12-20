import AppKit
import ScreenCaptureKit

/// Amsi's own screen: a virtual display, so Amsi works beside the user instead of on their screen.
@MainActor
final class AmsiDisplay {
    static let shared = AmsiDisplay()
    /// One point is one pixel, so a model's image coordinates are screen points on this display.
    static let size = CGSize(width: 1280, height: 800)

    struct Shot {
        let jpeg: Data
        /// The captured area in global screen points.
        let frame: CGRect
        let size: CGSize
    }

    private var display: AnyObject?
    private(set) var id: CGDirectDisplayID?

    var bounds: CGRect? { id.map { CGDisplayBounds($0) } }
    static var userBounds: CGRect { CGDisplayBounds(CGMainDisplayID()) }

    /// macOS has no public API for an extra display. These are the classes its own screen sharing uses, reached through the runtime.
    func open() async throws -> CGRect {
        if let bounds { return bounds }
        guard let descriptorClass = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
              let settingsClass = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
              let displayClass: AnyClass = NSClassFromString("CGVirtualDisplay"),
              let modeClass: AnyClass = NSClassFromString("CGVirtualDisplayMode"),
              let send = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "objc_msgSend") else { throw ComputerActionError.unavailable }
        typealias Alloc = @convention(c) (AnyClass, Selector) -> Unmanaged<AnyObject>
        typealias InitObject = @convention(c) (AnyObject, Selector, AnyObject) -> Unmanaged<AnyObject>?
        typealias InitMode = @convention(c) (AnyObject, Selector, UInt, UInt, Double) -> Unmanaged<AnyObject>?
        typealias Apply = @convention(c) (AnyObject, Selector, AnyObject) -> Bool
        let descriptor = descriptorClass.init()
        descriptor.setValue("Amsi", forKey: "name")
        descriptor.setValue(Int(Self.size.width), forKey: "maxPixelsWide")
        descriptor.setValue(Int(Self.size.height), forKey: "maxPixelsHigh")
        descriptor.setValue(NSValue(size: CGSize(width: 345, height: 216)), forKey: "sizeInMillimeters")
        descriptor.setValue(0xA351, forKey: "productID")
        descriptor.setValue(0xA351, forKey: "vendorID")
        // A new serial number every time: macOS puts windows back on a display it knows, so with a fixed number the
        // windows Amsi left behind would vanish from the user's screen again at the next start.
        descriptor.setValue(UInt32.random(in: 2...UInt32.max), forKey: "serialNum")
        descriptor.setValue(DispatchQueue.main, forKey: "queue")
        let alloc = unsafeBitCast(send, to: Alloc.self)
        let rawDisplay = alloc(displayClass, NSSelectorFromString("alloc")).takeUnretainedValue()
        let rawMode = alloc(modeClass, NSSelectorFromString("alloc")).takeUnretainedValue()
        guard let created = unsafeBitCast(send, to: InitObject.self)(rawDisplay, NSSelectorFromString("initWithDescriptor:"), descriptor)?.takeRetainedValue(),
              let mode = unsafeBitCast(send, to: InitMode.self)(rawMode, NSSelectorFromString("initWithWidth:height:refreshRate:"),
                                                               UInt(Self.size.width), UInt(Self.size.height), 60)?.takeRetainedValue()
        else { throw ComputerActionError.unavailable }
        let settings = settingsClass.init()
        settings.setValue(0, forKey: "hiDPI")
        settings.setValue([mode], forKey: "modes")
        guard unsafeBitCast(send, to: Apply.self)(created, NSSelectorFromString("applySettings:"), settings),
              let number = (created as? NSObject)?.value(forKey: "displayID") as? UInt32, number != 0 else {
            throw ComputerActionError.unavailable
        }
        display = created
        id = number
        // The display server needs a moment before the new display has its size.
        for _ in 0..<40 where CGDisplayBounds(number).size != Self.size {
            try await Task.sleep(for: .milliseconds(50))
        }
        // Touch the user's screen at one corner only, so their pointer does not slide onto a screen they cannot see:
        // the bottom left one, because people throw the pointer into the top corners for the menu bar.
        let user = Self.userBounds
        var configuration: CGDisplayConfigRef?
        if CGBeginDisplayConfiguration(&configuration) == .success {
            CGConfigureDisplayOrigin(configuration, number, Int32(user.minX - Self.size.width), Int32(user.maxY))
            CGCompleteDisplayConfiguration(configuration, .forSession)
        }
        try await Task.sleep(for: .milliseconds(300))
        return CGDisplayBounds(number)
    }

    /// macOS moves the windows that are left back to the user's screen.
    func close() {
        display = nil
        id = nil
    }

    func shot(user: Bool) async throws -> Shot {
        guard NativSystemPermissionController.hasScreenCaptureAccess() else { throw ComputerActionError.blocked }
        let target = user ? CGMainDisplayID() : id
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let target, let display = content.displays.first(where: { $0.displayID == target }) else {
            throw ComputerActionError.unavailable
        }
        let frame = CGDisplayBounds(target)
        let scale = min(1, Self.size.width / max(frame.width, frame.height))
        let configuration = SCStreamConfiguration()
        configuration.width = Int(frame.width * scale)
        configuration.height = Int(frame.height * scale)
        configuration.showsCursor = user
        let image = try await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(display: display, excludingWindows: []), configuration: configuration)
        guard let jpeg = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.7]) else {
            throw ComputerActionError.failed
        }
        return Shot(jpeg: jpeg, frame: frame, size: CGSize(width: image.width, height: image.height))
    }
}
