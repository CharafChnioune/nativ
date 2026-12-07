import Combine
import Foundation

enum VoiceCaptureAnimationStyle: String, CaseIterable, Codable, Identifiable, Sendable {
    case cursorWaveform
    case gradientIsland
    case notchShelf
    case verticalRecorder

    var id: String { rawValue }

    var title: String {
        switch self {
        case .cursorWaveform:
            String(localized: "Cursor Waveform")
        case .gradientIsland:
            String(localized: "Gradient Island")
        case .notchShelf:
            String(localized: "Wide Notch")
        case .verticalRecorder:
            String(localized: "Vertical Recorder")
        }
    }

    var subtitle: String {
        switch self {
        case .cursorWaveform:
            String(localized: "A live waveform that follows your pointer.")
        case .gradientIsland:
            String(localized: "A liquid-glass listening orb with start and finish cues.")
        case .notchShelf:
            String(localized: "Widens the MacBook notch sideways without making it taller.")
        case .verticalRecorder:
            String(localized: "A movable recording meter for the side of your screen.")
        }
    }

    var locationLabel: String {
        switch self {
        case .cursorWaveform:
            String(localized: "At pointer")
        case .gradientIsland:
            String(localized: "Beside camera")
        case .notchShelf:
            String(localized: "Around camera")
        case .verticalRecorder:
            String(localized: "Right side")
        }
    }
}

@MainActor
final class VoiceAnimationPreferences: ObservableObject {
    static let shared = VoiceAnimationPreferences()

    static let recordingStyles: [VoiceCaptureAnimationStyle] = [
        .verticalRecorder,
        .gradientIsland,
        .notchShelf,
    ]

    static let dictationStyles: [VoiceCaptureAnimationStyle] = [
        .cursorWaveform,
        .gradientIsland,
        .notchShelf,
    ]

    @Published var selectedStyle: VoiceCaptureAnimationStyle {
        didSet {
            defaults.set(selectedStyle.rawValue, forKey: storageKey)
        }
    }

    @Published var recordingStyle: VoiceCaptureAnimationStyle {
        didSet {
            defaults.set(recordingStyle.rawValue, forKey: recordingStorageKey)
        }
    }

    private let defaults: UserDefaults
    private let storageKey: String
    private let recordingStorageKey: String

    init(
        defaults: UserDefaults = .standard,
        storageKey: String = "voiceCaptureAnimationStyle",
        recordingStorageKey: String = "audioRecordingAnimationStyle"
    ) {
        self.defaults = defaults
        self.storageKey = storageKey
        self.recordingStorageKey = recordingStorageKey
        selectedStyle = defaults.string(forKey: storageKey)
            .flatMap(VoiceCaptureAnimationStyle.init(rawValue:))
            ?? .cursorWaveform
        recordingStyle = defaults.string(forKey: recordingStorageKey)
            .flatMap(VoiceCaptureAnimationStyle.init(rawValue:))
            .flatMap { Self.recordingStyles.contains($0) ? $0 : nil }
            ?? .gradientIsland
    }
}

enum VoiceCaptureSoundStyle: String, CaseIterable, Codable, Identifiable, Sendable {
    case nativChime
    case minimalPlay
    case none

    var id: String { rawValue }

    var title: String {
        switch self {
        case .nativChime:
            String(localized: "Amsi Nativ Chime")
        case .minimalPlay:
            String(localized: "Minimal Play")
        case .none:
            String(localized: "No Sound")
        }
    }

    var subtitle: String {
        switch self {
        case .nativChime:
            String(localized: "The original spacious Amsi Nativ start and finish chimes.")
        case .minimalPlay:
            String(localized: "A short, neutral UI SFX cue with a crisp start and stop.")
        case .none:
            String(localized: "Keep visual feedback while muting capture cues.")
        }
    }

    var systemImage: String {
        switch self {
        case .nativChime:
            "sparkles"
        case .minimalPlay:
            "play.fill"
        case .none:
            "speaker.slash.fill"
        }
    }
}

@MainActor
final class VoiceSoundPreferences: ObservableObject {
    static let shared = VoiceSoundPreferences()

    @Published var selectedStyle: VoiceCaptureSoundStyle {
        didSet {
            defaults.set(selectedStyle.rawValue, forKey: storageKey)
        }
    }

    private let defaults: UserDefaults
    private let storageKey: String

    init(
        defaults: UserDefaults = .standard,
        storageKey: String = "voiceCaptureSoundStyle",
        legacyRecordingStorageKey: String = "audioRecordingSoundStyle"
    ) {
        self.defaults = defaults
        self.storageKey = storageKey
        selectedStyle = defaults.string(forKey: storageKey)
            .flatMap(VoiceCaptureSoundStyle.init(rawValue:))
            ?? defaults.string(forKey: legacyRecordingStorageKey)
                .flatMap(VoiceCaptureSoundStyle.init(rawValue:))
            ?? .nativChime
    }
}
