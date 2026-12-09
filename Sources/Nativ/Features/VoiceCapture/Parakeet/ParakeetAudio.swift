import AVFoundation
import Foundation

enum ParakeetError: LocalizedError {
    case invalidAudio

    var errorDescription: String? {
        String(localized: "The recording could not be read as finite PCM audio.")
    }
}

/// Reads recordings at Parakeet's 16 kHz mono for meeting analysis; transcription itself runs on the server.
struct ParakeetAudio {
    static let sampleRate = 16000

    /// Downmix by channel mean, then use AVAudioConverter's band-limited resampler.
    /// Bounded buffers let meeting processing spool long recordings to disk.
    static func readBuffers(
        contentsOf url: URL,
        checkCancellation: () throws -> Void = { try Task.checkCancellation() },
        consume: (UnsafeBufferPointer<Float>) throws -> Void
    ) throws {
        try checkCancellation()
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        guard format.channelCount > 0, format.sampleRate > 0,
              let mono = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: 1),
              let target = AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: 1),
              let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096),
              let mixed = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: 4096),
              let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 4096),
              let converter = AVAudioConverter(from: mono, to: target)
        else { throw ParakeetError.invalidAudio }
        var readError: Error?
        while true {
            try checkCancellation()
            var conversionError: NSError?
            let status = converter.convert(to: output, error: &conversionError) { requested, state in
                do {
                    let remaining = file.length - file.framePosition
                    guard remaining > 0 else { state.pointee = .endOfStream; return nil }
                    try file.read(into: input, frameCount: min(requested, input.frameCapacity, AVAudioFrameCount(min(remaining, 4096))))
                    guard input.frameLength > 0 else { state.pointee = .endOfStream; return nil }
                    mixed.frameLength = input.frameLength
                    let channels = input.floatChannelData!
                    let destination = mixed.floatChannelData![0]
                    for frame in 0..<Int(input.frameLength) {
                        var sum: Float = 0
                        for channel in 0..<Int(format.channelCount) { sum += channels[channel][frame] }
                        destination[frame] = sum / Float(format.channelCount)
                    }
                    state.pointee = .haveData
                    return mixed
                } catch {
                    readError = error
                    state.pointee = .endOfStream
                    return nil
                }
            }
            if let readError { throw readError }
            if let conversionError { throw conversionError }
            guard status != .error else { throw ParakeetError.invalidAudio }
            try consume(UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength)))
            if status == .endOfStream { break }
            guard output.frameLength > 0 else { throw ParakeetError.invalidAudio }
        }
    }
}
