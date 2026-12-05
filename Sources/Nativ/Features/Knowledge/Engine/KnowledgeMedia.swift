import AppKit
import AVFoundation
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers
import Vision

/// Pictures, scanned pages, video frames and sound: everything that needs a system framework to read.
enum KnowledgeMedia {
    /// The longest side of a stored photo or video frame, in pixels.
    static let pictureSide = 768
    /// Pictures that are mostly text, such as a scanned page, keep more detail.
    static let pageSide = 1_280
    /// The sound of a recording is sent to the speech model in pieces of this many seconds.
    static let audioWindow = 300.0
    static let sampleRate = 16_000

    // MARK: - Pictures

    /// A picture scaled down to `side`, upright. Reads every format the system reads, HEIC and RAW included.
    static func image(at url: URL, side: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: side,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// The model server reads JPEG, so every stored picture is one. Transparent parts become white:
    /// a diagram with dark lines would otherwise turn into a black rectangle.
    static func writeJPEG(_ image: CGImage, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var opaque = image
        if ![.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo),
           let context = CGContext(
               data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
               space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
           ) {
            let frame = CGRect(x: 0, y: 0, width: image.width, height: image.height)
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(frame)
            context.draw(image, in: frame)
            opaque = context.makeImage() ?? image
        }
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.8]
        CGImageDestinationAddImage(destination, opaque, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
    }

    /// The text in a picture, top to bottom. Empty when there is none.
    static func recognizeText(in image: CGImage) async -> String {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        request.recognitionLanguages = [Locale.Language(identifier: "nl-NL"), Locale.Language(identifier: "en-US")]
        guard let observations = try? await request.perform(on: image) else { return "" }
        return observations.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }

    /// One page of a PDF as a picture, upright on a white background.
    static func render(_ page: PDFPage, side: Int) -> CGImage? {
        let bounds = page.bounds(for: .mediaBox)
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let scale = CGFloat(side) / max(bounds.width, bounds.height)
        let size = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
        return page.thumbnail(of: size, for: .mediaBox).cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    // MARK: - Video

    /// Still pictures from a video: one per `max(10 s, duration / limit)`, skipping a frame that looks
    /// like the one before it, as a talking head or a slide that stays up does.
    static func frames(ofVideoAt url: URL, limit: Int = 120, side: Int = pictureSide) async throws -> [(time: Double, image: CGImage)] {
        let asset = AVURLAsset(url: url)
        guard try await !asset.loadTracks(withMediaType: .video).isEmpty else { return [] }
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0 else { return [] }
        let step = max(10, duration / Double(limit))
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: side, height: side)
        // Any frame near the wanted moment will do, which lets the decoder stop at a key frame.
        generator.requestedTimeToleranceBefore = CMTime(seconds: step / 2, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: step / 2, preferredTimescale: 600)

        var frames: [(time: Double, image: CGImage)] = []
        var previous: UInt64?
        let times = stride(from: min(step / 2, duration / 2), to: duration, by: step).map { CMTime(seconds: $0, preferredTimescale: 600) }
        for await result in generator.images(for: times) {
            try Task.checkCancellation()
            guard let image = try? result.image, let time = try? result.actualTime.seconds else { continue }
            let hash = averageHash(of: image)
            if let previous, (previous ^ hash).nonzeroBitCount <= 4 { continue }
            previous = hash
            frames.append((time, image))
        }
        return frames
    }

    /// 64 bits that are the same for pictures that look the same: each bit says whether one cell of an
    /// 8 by 8 grid is lighter than the picture's average.
    static func averageHash(of image: CGImage) -> UInt64 {
        var pixels = [UInt8](repeating: 0, count: 64)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 8,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: 8, height: 8))
            return true
        }
        guard drawn else { return 0 }
        let mean = pixels.reduce(0) { $0 + Int($1) } / 64
        return pixels.enumerated().reduce(UInt64(0)) { Int($1.element) > mean ? $0 | (1 << UInt64($1.offset)) : $0 }
    }

    // MARK: - Sound

    static func hasSound(_ url: URL) async -> Bool {
        !((try? await AVURLAsset(url: url).loadTracks(withMediaType: .audio)) ?? []).isEmpty
    }

    /// Hands over the sound of an audio or video file as WAV pieces of `audioWindow` seconds, in order.
    /// Returns `false` when the file has no sound. Only one piece is in memory at a time.
    static func forEachAudioWindow(
        ofFileAt url: URL, _ body: (_ start: Double, _ wav: Data) async throws -> Void
    ) async throws -> Bool {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else { return false }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        guard reader.canAdd(output) else { throw CocoaError(.fileReadCorruptFile) }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadCorruptFile) }

        let windowBytes = Int(audioWindow) * sampleRate * 2
        var samples = Data()
        var start = 0.0
        while let buffer = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            guard length > 0 else { continue }
            var piece = Data(count: length)
            let copied = piece.withUnsafeMutableBytes {
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!)
            }
            guard copied == kCMBlockBufferNoErr else { continue }
            samples.append(piece)
            while samples.count >= windowBytes {
                try await body(start, wav(from: samples.prefix(windowBytes)))
                samples.removeFirst(windowBytes)
                start += audioWindow
            }
        }
        if reader.status == .failed { throw reader.error ?? CocoaError(.fileReadCorruptFile) }
        // Less than a second of sound at the end carries no words.
        if samples.count > sampleRate * 2 { try await body(start, wav(from: samples)) }
        return true
    }

    /// 16-bit mono samples with the 44-byte header that makes them a WAV file.
    static func wav(from samples: Data) -> Data {
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8))
        append(UInt32(36 + samples.count))
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(1))
        append(UInt32(sampleRate))
        append(UInt32(sampleRate * 2))
        append(UInt16(2))
        append(UInt16(16))
        data.append(contentsOf: Array("data".utf8))
        append(UInt32(samples.count))
        data.append(samples)
        return data
    }
}
