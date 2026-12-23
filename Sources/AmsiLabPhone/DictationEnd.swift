import Foundation
import MLX
import MLXAudioVAD

/// Feed the already bundled Silero weights the recorder's 16 kHz mono PCM, one 32 ms frame at a time.
/// The recorder still owns the file. The WAV lengths are final only after Stop, so follow the bytes written.
actor DictationEnd {
    private let file: URL
    private let folder: URL
    private var detector: SileroVAD?
    private var state: SileroVADStreamingState?
    private var offset: Int?
    private var speech = 0
    private var silence = 0

    init(file: URL, folder: URL) {
        self.file = file
        self.folder = folder
    }

    static func pcmOffset(_ bytes: Data) -> Int? {
        guard bytes.starts(with: "RIFF".utf8), bytes.dropFirst(8).starts(with: "WAVE".utf8) else { return nil }
        var index = 12
        while index + 8 <= bytes.count {
            if bytes[index..<(index + 4)].elementsEqual("data".utf8) { return index + 8 }
            let size = bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: index + 4, as: UInt32.self) }
            index += 8 + Int(size.littleEndian) + Int(size & 1)
        }
        return nil
    }

    func finished() throws -> Bool {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        if offset == nil { offset = Self.pcmOffset(try handle.read(upToCount: 65_536) ?? Data()) }
        guard var position = offset else { return false }
        try handle.seek(toOffset: UInt64(position))
        let frame = 512 * MemoryLayout<Int16>.stride
        guard let data = try handle.readToEnd(), data.count >= frame else { return false }
        if detector == nil { detector = try SileroVAD.fromModelDirectory(folder) }
        guard let detector else { return false }
        for start in stride(from: 0, through: data.count - frame, by: frame) {
            try Task.checkCancellation()
            let samples = data.withUnsafeBytes { buffer in
                (0..<512).map { index in
                    Float(buffer.loadUnaligned(fromByteOffset: start + index * 2, as: Int16.self).littleEndian) / 32_768
                }
            }
            let (score, next) = try detector.feed(chunk: MLXArray(samples), state: state)
            state = next
            position += frame
            let probability = score.item(Float.self)
            if probability >= 0.5 {
                speech += 1
                silence = 0
            } else if probability < 0.35 {
                silence += 1
                if speech < 4, silence > 4 { speech = 0 }
            }
        }
        offset = position
        // At least 128 ms of speech followed by just over a second of quiet. Silence alone never submits.
        return speech >= 4 && silence >= 32
    }
}
