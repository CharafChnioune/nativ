import CoreGraphics
import Foundation
@preconcurrency import ScreenCaptureKit
import Vision

/// Looks at the meeting window on screen: the fallback for apps and browsers whose
/// content cannot be read through accessibility. Pictures exist only in memory for
/// the duration of one look; nothing is written anywhere.
actor MeetingWindowOCR {
    struct Look: Sendable {
        /// False when the window is hidden, minimised or mostly covered: apps stop
        /// redrawing then, and a stale picture would be false evidence.
        var isVisible = true
        /// Outlines around highlighted tiles, in unit coordinates from the top left.
        var frames: [CGRect] = []
        /// Present when text was recognised in this look.
        var texts: [MeetingOCRText]?
    }

    private var window: SCWindow?
    private var windowFoundAt = 0.0

    /// Screen Recording permission is required; without it this returns nil.
    func look(processID: pid_t, title: String?, recognizeText: Bool) async -> Look? {
        guard CGPreflightScreenCaptureAccess(), let window = await findWindow(processID: processID, title: title) else {
            return nil
        }
        guard window.isOnScreen, coveredFraction(of: window) < 0.5 else { return Look(isVisible: false) }

        let scale = min(1, 1_280 / max(1, window.frame.width))
        let configuration = SCStreamConfiguration()
        configuration.width = max(64, Int(window.frame.width * scale))
        configuration.height = max(64, Int(window.frame.height * scale))
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        let image: CGImage
        do {
            image = try await SCScreenshotManager.captureImage(
                contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: configuration)
        } catch {
            // The window may have closed; look it up again next time.
            self.window = nil
            return nil
        }
        var look = Look()
        if let bitmap = Self.bitmap(of: image, width: 640) {
            look.frames = MeetingHighlightDetector.frames(in: bitmap)
        }
        if recognizeText { look.texts = await Self.recognizeText(in: image) }
        return look
    }

    private func findWindow(processID: pid_t, title: String?) async -> SCWindow? {
        let now = ProcessInfo.processInfo.systemUptime
        if let window, now - windowFoundAt < 5 { return window }
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else {
            return nil
        }
        let candidates = content.windows.filter {
            $0.owningApplication?.processID == processID && $0.windowLayer == 0 && $0.frame.width >= 200 && $0.frame.height >= 150
        }
        window = candidates.first { title != nil && $0.title == title }
            ?? candidates.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
        windowFoundAt = now
        return window
    }

    /// Share of the window hidden behind windows in front of it.
    private func coveredFraction(of window: SCWindow) -> Double {
        guard let above = CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow, .excludeDesktopElements], window.windowID)
            as? [[String: Any]] else { return 0 }
        let frames = above.compactMap { info -> CGRect? in
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary else { return nil }
            return CGRect(dictionaryRepresentation: bounds as CFDictionary)
        }
        return MeetingWindowGeometry.coveredFraction(of: window.frame, by: frames)
    }

    private static func bitmap(of image: CGImage, width: Int) -> MeetingBitmap? {
        guard image.width > 0, image.height > 0 else { return nil }
        let height = max(1, Int((Double(image.height) / Double(image.width) * Double(width)).rounded()))
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            // Nearest-neighbour keeps a thin outline at full saturation instead of blending it into its surroundings.
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? MeetingBitmap(width: width, height: height, pixels: pixels) : nil
    }

    private static func recognizeText(in image: CGImage) async -> [MeetingOCRText] {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        // Names must be read as written, not "corrected" into dictionary words.
        request.usesLanguageCorrection = false
        request.recognitionLanguages = [Locale.Language(identifier: "nl-NL"), Locale.Language(identifier: "en-US")]
        guard let observations = try? await request.perform(on: image) else { return [] }
        return observations.compactMap { observation in
            guard let text = observation.topCandidates(1).first?.string, !text.isEmpty else { return nil }
            let xs = [observation.topLeft.x, observation.topRight.x, observation.bottomLeft.x, observation.bottomRight.x]
            let ys = [observation.topLeft.y, observation.topRight.y, observation.bottomLeft.y, observation.bottomRight.y]
            guard let left = xs.min(), let right = xs.max(), let low = ys.min(), let high = ys.max() else { return nil }
            // Vision measures from the bottom left; everything else here from the top left.
            return MeetingOCRText(text: text, box: CGRect(x: left, y: 1 - high, width: right - left, height: high - low))
        }
    }
}
