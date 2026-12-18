import Foundation

enum CommandRecognizer: String, CaseIterable, Identifiable {
    case cohere = "mlx-community/cohere-transcribe-2.0-8bit"
    case nano = "mlx-community/cohere-transcribe-2.0-nano-8bit"
    case unified = "mlx-community/nemotron-labs-unified-asr-0.6b-8bit"
    case earlybird = "sahilmahendrakar/Earlybird-29M"

    var id: String { rawValue }
    static func preferred(memory: UInt64) -> Self { memory <= 24 * 1024 * 1024 * 1024 ? .nano : .cohere }
    var title: String {
        switch self {
        case .cohere: "NL · Cohere Transcribe 2"
        case .nano: "NL · Cohere Transcribe 2 Nano"
        case .unified: "NL · Nemotron Unified Live"
        case .earlybird: "EN · Earlybird 29M"
        }
    }

    var size: String {
        switch self {
        case .cohere: "2.57 GB"
        case .nano: "565 MB"
        case .unified: "744 MB"
        case .earlybird: "18 MB"
        }
    }
}
