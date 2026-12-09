import AVFoundation
import XCTest

final class ParakeetTests: XCTestCase {
    func testDownmixResamplingAndEOF() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("parakeet-audio-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48001))
        buffer.frameLength = 48001
        for index in 0..<48001 {
            buffer.floatChannelData![0][index] = 0.25
            buffer.floatChannelData![1][index] = -0.25
        }
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
        }
        var samples = [Float]()
        try ParakeetAudio.readBuffers(contentsOf: url) { samples.append(contentsOf: $0) }
        XCTAssertEqual(Double(samples.count), 16000, accuracy: 2)
        XCTAssertTrue(samples.allSatisfy { abs($0) < 1e-6 })
    }
}
