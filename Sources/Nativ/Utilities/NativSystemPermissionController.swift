import AppKit
@preconcurrency import ApplicationServices
import AVFoundation

enum NativSystemPermissionController {
    @MainActor
    static func requestMicrophone() async -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        if status == .notDetermined {
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
        return await resolveMicrophoneAccess(status: status) {
            await AVCaptureDevice.requestAccess(for: .audio)
        }
    }

    @MainActor
    static func resolveMicrophoneAccess(
        status: AVAuthorizationStatus,
        requestAccess: @MainActor () async -> Bool
    ) async -> Bool {
        switch status {
        case .authorized:
            return true
        case .notDetermined:
            return await requestAccess()
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    static func hasInsertTextAccess() -> Bool {
        // macOS can authorize synthesized paste events through either the
        // dedicated Post Event service or the broader Accessibility grant
        // exposed in System Settings. Accept both forms of authorization.
        CGPreflightPostEventAccess() || AXIsProcessTrusted()
    }

    static func hasAccessibilityAccess() -> Bool {
        AXIsProcessTrusted()
    }

    static func hasScreenCaptureAccess() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    @MainActor
    @discardableResult
    static func requestScreenCaptureAccess() -> Bool {
        if CGPreflightScreenCaptureAccess() {
            return true
        }
        NSApplication.shared.activate(ignoringOtherApps: true)
        return CGRequestScreenCaptureAccess()
    }

    @discardableResult
    static func requestInsertTextAccess() -> Bool {
        if hasInsertTextAccess() {
            return true
        }

        // Posting the paste shortcut is covered by the Post Event service on
        // newer macOS releases, while Accessibility is still the permission
        // surfaced in System Settings and used on older releases. Request both
        // so a fresh or re-signed development build receives the native macOS
        // prompt instead of only being sent to a stale Settings entry.
        let postEventAccess = CGRequestPostEventAccess()
        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let accessibilityAccess = AXIsProcessTrustedWithOptions(
            [promptKey: true] as CFDictionary
        )
        return postEventAccess || accessibilityAccess || hasInsertTextAccess()
    }

    @MainActor
    static func openAccessibilitySettings() {
        openPrivacyPane("Privacy_Accessibility")
    }

    @MainActor
    static func openMicrophoneSettings() {
        openPrivacyPane("Privacy_Microphone")
    }

    @MainActor
    static func openScreenCaptureSettings() {
        openPrivacyPane("Privacy_ScreenCapture")
    }

    @MainActor
    static func openSettings(for permission: NativPermission) {
        switch permission {
        case .microphone:
            openMicrophoneSettings()
        case .accessibility:
            openAccessibilitySettings()
        case .screenRecording:
            openScreenCaptureSettings()
        }
    }

    @MainActor
    private static func openPrivacyPane(_ anchor: String) {
        guard let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)"
        ) else {
            return
        }
        NSWorkspace.shared.open(url)
    }
}

enum NativPermissionStatus: Equatable {
    case granted
    case notRequested
    case needsAttention
}

enum NativPermission: String, CaseIterable, Identifiable {
    case microphone
    case accessibility
    case screenRecording

    var id: String { rawValue }

    var title: String {
        switch self {
        case .microphone:
            String(localized: "Microphone")
        case .accessibility:
            String(localized: "Accessibility")
        case .screenRecording:
            String(localized: "Screen Recording")
        }
    }

    var summary: String {
        switch self {
        case .microphone:
            String(localized: "Record your voice for dictation, voice notes, and meeting capture.")
        case .accessibility:
            String(localized: "Trigger the global dictation shortcut, insert transcripts at your cursor, and, if enabled, read participant names from your meeting window.")
        case .screenRecording:
            String(localized: "Capture system audio, attach screenshots to a chat, and, if enabled, read participant names from the meeting window on screen.")
        }
    }

    var systemImage: String {
        switch self {
        case .microphone:
            "mic.fill"
        case .accessibility:
            "accessibility"
        case .screenRecording:
            "record.circle"
        }
    }
}

@MainActor
final class NativPermissionStore: ObservableObject {
    @Published private(set) var statuses: [NativPermission: NativPermissionStatus] = [:]
    @Published private(set) var pendingPermission: NativPermission?

    private static let promptedDefaultsKey = "systemPermissionsPrompted.v1"

    private let defaults: UserDefaults
    private var promptedPermissions: Set<String>

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        promptedPermissions = Set(
            defaults.stringArray(forKey: Self.promptedDefaultsKey) ?? []
        )
        refresh()
    }

    var outstandingPermissions: [NativPermission] {
        NativPermission.allCases.filter { status(for: $0) != .granted }
    }

    var allGranted: Bool {
        outstandingPermissions.isEmpty
    }

    func status(for permission: NativPermission) -> NativPermissionStatus {
        statuses[permission] ?? .notRequested
    }

    func actionTitle(for permission: NativPermission) -> String {
        switch status(for: permission) {
        case .granted:
            String(localized: "Granted")
        case .notRequested:
            pendingPermission == permission ? String(localized: "Requesting…") : String(localized: "Allow")
        case .needsAttention:
            String(localized: "Open Settings")
        }
    }

    func refresh() {
        statuses = NativPermission.allCases.reduce(into: [:]) { result, permission in
            result[permission] = resolvedStatus(for: permission)
        }
    }

    func resolve(_ permission: NativPermission) {
        switch status(for: permission) {
        case .granted:
            return
        case .needsAttention:
            openSettings(for: permission)
        case .notRequested:
            prompt(permission)
        }
    }

    func openSettings(for permission: NativPermission) {
        NativSystemPermissionController.openSettings(for: permission)
    }

    private func resolvedStatus(for permission: NativPermission) -> NativPermissionStatus {
        switch permission {
        case .microphone:
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized:
                return .granted
            case .notDetermined:
                return .notRequested
            default:
                return .needsAttention
            }
        case .accessibility:
            if NativSystemPermissionController.hasAccessibilityAccess() {
                return .granted
            }
            return hasPrompted(permission) ? .needsAttention : .notRequested
        case .screenRecording:
            if NativSystemPermissionController.hasScreenCaptureAccess() {
                return .granted
            }
            return hasPrompted(permission) ? .needsAttention : .notRequested
        }
    }

    private func prompt(_ permission: NativPermission) {
        guard pendingPermission == nil else { return }
        markPrompted(permission)

        switch permission {
        case .microphone:
            pendingPermission = permission
            Task { [weak self] in
                _ = await NativSystemPermissionController.requestMicrophone()
                self?.pendingPermission = nil
                self?.refresh()
            }
        case .accessibility:
            NativSystemPermissionController.requestInsertTextAccess()
            refresh()
        case .screenRecording:
            NativSystemPermissionController.requestScreenCaptureAccess()
            refresh()
        }
    }

    private func hasPrompted(_ permission: NativPermission) -> Bool {
        promptedPermissions.contains(permission.rawValue)
    }

    private func markPrompted(_ permission: NativPermission) {
        guard promptedPermissions.insert(permission.rawValue).inserted else { return }
        defaults.set(Array(promptedPermissions), forKey: Self.promptedDefaultsKey)
    }
}

enum WelcomePreferences {
    static let completionKey = "hasCompletedWelcome1"

    static var hasCompleted: Bool {
        UserDefaults.standard.bool(forKey: completionKey)
    }

    private static let reviewedKey = "welcomeReviewedPermissions"

    static func unreviewedPermissions(
        statuses: [NativPermission: NativPermissionStatus],
        defaults: UserDefaults = .standard
    ) -> [NativPermission] {
        let reviewed = Set(defaults.stringArray(forKey: reviewedKey) ?? [])
        return NativPermission.allCases.filter { statuses[$0] == .notRequested && !reviewed.contains($0.rawValue) }
    }

    static func markPermissionsReviewed(defaults: UserDefaults = .standard) {
        defaults.set(NativPermission.allCases.map(\.rawValue), forKey: reviewedKey)
    }

    static func markCompleted() {
        markPermissionsReviewed()
        UserDefaults.standard.set(true, forKey: completionKey)
    }
}
