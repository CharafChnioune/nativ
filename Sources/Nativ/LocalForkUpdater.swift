import AppKit
import SwiftUI

/// A certificate-signed development install updates from the owner's fork, on request only.
@MainActor
final class LocalForkUpdater: ObservableObject {
    struct Result: Decodable {
        let sha: String
        let available: Bool
        let release: String
    }

    enum Phase { case checking, current, available, preparing, cancelling, ready, failed }
    @Published private(set) var phase: Phase = .checking
    @Published private(set) var detail = ""
    @Published private(set) var result: Result?
    @Published private(set) var buildLog: URL?
    private var window: NSWindow?
    private var task: Task<Void, Never>?
    private var job: URL?
    private var restartRequested = false
    var isBusy: () -> Bool = { false }
    let installed: String
    let upstream: String
    private let cache = URL.cachesDirectory.appending(path: NativBuildIdentity.namespace + "/LocalUpdates")

    init?(info: [String: Any]?) {
        guard info?["NativLocalUpdates"] as? Bool == true,
              info?["CFBundleIdentifier"] as? String == NativBuildIdentity.namespace,
              info?["NativForkRepository"] as? String == NativBuildIdentity.repository else { return nil }
        installed = info?["NativForkRevision"] as? String ?? "development"
        upstream = info?["NativUpstreamSHA"] as? String ?? "?"
    }

    func started() {
        if ProcessInfo.processInfo.arguments.contains("--amsi-verify-update"),
           Self.validRevision(installed), Bundle.main.bundlePath == "/Applications/Amsi Nativ.app" {
            try? String(getpid()).write(to: cache.appending(path: "ready-" + installed), atomically: true, encoding: .utf8)
        }
        let rollback = cache.appending(path: "rollback")
        if let location = try? String(contentsOf: rollback, encoding: .utf8) {
            try? FileManager.default.removeItem(at: rollback)
            let alert = NSAlert()
            alert.messageText = String(localized: "The update failed. Your previous version is running.")
            alert.informativeText = location
            alert.runModal()
        }
    }

    static func validRevision(_ value: String) -> Bool {
        value.count == 40 && value.allSatisfy { "0123456789abcdef".contains($0) }
    }

    func show() {
        if window == nil {
            let panel = NSWindow(contentViewController: NSHostingController(rootView: ForkUpdateView(updater: self)))
            panel.title = String(localized: "Software Updates")
            panel.styleMask = [.closable, .titled]
            panel.isReleasedWhenClosed = false
            panel.center()
            window = panel
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
        if task == nil && phase != .ready { check() }
    }

    func check() {
        guard task == nil else { return }
        result = nil
        buildLog = nil
        guard Self.validRevision(installed) else {
            fail(String(localized: "This development build has no clean revision to compare."))
            return
        }
        let folder = cache.appending(path: UUID().uuidString)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            job = folder
            start("check", in: folder)
        } catch { fail(error.localizedDescription) }
    }

    func prepare() {
        guard let job, result?.available == true, task == nil, phase == .available else { return }
        guard Bundle.main.bundlePath == "/Applications/Amsi Nativ.app" else {
            fail(String(localized: "Install updates from the copy in Applications."))
            return
        }
        start("prepare", in: job)
    }

    func cancel() {
        switch phase {
        case .preparing, .checking:
            phase = .cancelling
            detail = String(localized: "Cancelling…")
            if let job { try? Data().write(to: job.appending(path: "cancel")) }
        case .cancelling: break
        default:
            if let job { try? FileManager.default.removeItem(at: job) }
            job = nil
            phase = .current
            window?.close()
        }
    }

    func restart() {
        guard phase == .ready else { return }
        guard !isBusy() else {
            detail = String(localized: "Finish active tasks and recordings before restarting.")
            return
        }
        restartRequested = true
        NSApp.terminate(nil)
    }

    func quitCancelled() { restartRequested = false }

    /// The normal termination path has confirmed active generations and stopped downloads.
    func prepareForQuit() throws {
        if restartRequested, let job, let target = result?.sha {
            let process = try helper(["install", job.path, installed, target, String(getpid())], in: job)
            try process.run()
        } else if task != nil {
            cancel()
        }
    }

    static var helperEnvironment: [String: String] {
        // XcodeGen needs the account name even when launched outside a login shell.
        ["HOME": NSHomeDirectory(), "USER": NSUserName(), "LOGNAME": NSUserName(),
         "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
         "TMPDIR": NSTemporaryDirectory(), "LANG": "en_US.UTF-8"]
    }

    private func helper(_ arguments: [String], in job: URL) throws -> Process {
        guard let resource = Bundle.main.url(forResource: "local_update", withExtension: "py") else {
            throw CocoaError(.fileNoSuchFile)
        }
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/python3")
        process.arguments = ["-I", "-B", resource.path] + arguments
        process.environment = Self.helperEnvironment
        process.currentDirectoryURL = job
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let log = job.appending(path: "helper.log")
        try Data().write(to: log)
        process.standardError = try FileHandle(forWritingTo: log)
        return process
    }

    private func start(_ command: String, in job: URL) {
        let checking = command == "check"
        phase = checking ? .checking : .preparing
        detail = checking ? String(localized: "Checking the fork for app changes…") : String(localized: "Downloading the approved revision…")
        task = Task {
            defer { task = nil }
            do {
                var arguments = [command, job.path, installed]
                if let result { arguments.append(result.sha) }
                let process = try helper(arguments, in: job)
                try process.run()
                while process.isRunning {
                    try await Task.sleep(for: .milliseconds(350))
                    if phase == .preparing, let stage = try? String(contentsOf: job.appending(path: "stage"), encoding: .utf8) {
                        detail = Self.progress(stage.trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                }
                if phase == .cancelling {
                    cancelCompleted(job)
                    return
                }
                guard process.terminationStatus == 0 else {
                    let log = job.appending(path: "helper.log")
                    let build = job.appending(path: "build.log")
                    buildLog = FileManager.default.fileExists(atPath: build.path) ? build : log
                    let reason = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").last
                    fail(Self.failure(String(reason ?? "")))
                    return
                }
                if checking {
                    let data = try Data(contentsOf: job.appending(path: "result.json"))
                    let found = try JSONDecoder().decode(Result.self, from: data)
                    guard Self.validRevision(found.sha) else { throw CocoaError(.fileReadCorruptFile) }
                    result = found
                    phase = found.available ? .available : .current
                    detail = found.available
                        ? String(localized: "Build and test this update locally. Installation requires a separate restart.")
                        : String(localized: "Amsi Nativ is up to date. No app changes are available.")
                    if !found.available { try? FileManager.default.removeItem(at: job) }
                } else {
                    phase = .ready
                    detail = String(localized: "Tests and signature checks passed. Restart to install.")
                }
            } catch { fail(error.localizedDescription) }
        }
    }

    private func cancelCompleted(_ job: URL) {
        try? FileManager.default.removeItem(at: job)
        self.job = nil
        phase = .current
        window?.close()
    }

    private func fail(_ message: String) {
        phase = .failed
        detail = message
    }

    private static func progress(_ stage: String) -> String {
        switch stage {
        case "codecs": String(localized: "Preparing media codecs…")
        case "tests": String(localized: "Running Python, Swift and app tests…")
        case "archive": String(localized: "Building the release archive…")
        case "signing": String(localized: "Verifying the bundle and local signature…")
        default: String(localized: "Building Amsi Nativ…")
        }
    }

    static func failure(_ reason: String) -> String {
        switch reason {
        case "diverged", "revision": String(localized: "The installed revision is outside the fork’s main history. Update stopped.")
        case "changed": String(localized: "The fork changed during this check. Check again.")
        case "permission": String(localized: "You need write access to Applications.")
        case "space": String(localized: "Free at least 25 GB for the local build.")
        case "tools": String(localized: "Local updates require Xcode, XcodeGen, CMake and Python.")
        case "identity", "signature": String(localized: "The app identity or signing certificate does not match.")
        case "build": String(localized: "Build or validation failed. Your installed app is unchanged.")
        default: String(localized: "Could not complete the update. Check your connection and the log.")
        }
    }
}

private struct ForkUpdateView: View {
    @ObservedObject var updater: LocalForkUpdater

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Image(nsImage: NativApplicationIcon.image).resizable().frame(width: 56, height: 56)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Amsi Nativ").font(.title2.bold())
                    Text(verbatim: NativBuildIdentity.repository + " · main").foregroundStyle(.secondary)
                }
                Spacer()
                if [.checking, .preparing, .cancelling].contains(updater.phase) { ProgressView().controlSize(.small) }
            }
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
                GridRow { Text("Installed revision"); Text(verbatim: String(updater.installed.prefix(12))).monospaced() }
                GridRow { Text("Integrated upstream"); Text(verbatim: String(updater.upstream.prefix(12))).monospaced() }
                if let result = updater.result {
                    GridRow { Text("Fork on GitHub"); Text(verbatim: String(result.sha.prefix(12))).monospaced() }
                    GridRow {
                        Text("Official Nativ release")
                        Text(result.release.isEmpty ? String(localized: "Unavailable") : result.release)
                    }
                }
            }
            Divider()
            Text(updater.detail).fixedSize(horizontal: false, vertical: true)
            HStack {
                if let log = updater.buildLog {
                    Button("Show log") { NSWorkspace.shared.activateFileViewerSelecting([log]) }
                }
                Spacer()
                if updater.phase == .current {
                    Button("OK") { updater.cancel() }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel") { updater.cancel() }.disabled(updater.phase == .cancelling)
                    switch updater.phase {
                    case .available: Button("Build and Test") { updater.prepare() }
                    case .ready: Button("Restart and Install") { updater.restart() }
                    case .failed: Button("Try Again") { updater.check() }
                    default: EmptyView()
                    }
                }
            }
        }
        .padding(24)
        .frame(width: 450, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}
