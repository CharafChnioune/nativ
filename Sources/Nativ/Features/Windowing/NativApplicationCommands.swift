import AppKit
import SwiftUI

struct NativApplicationCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.nativWindowState) private var focusedWindow

    let appDelegate: AppDelegate

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("About Amsi Nativ") {
                let info = Bundle.main.infoDictionary ?? [:]
                let upstream = info["NativUpstreamSHA"] as? String ?? String(localized: "Unavailable")
                let revision = info["NativForkRevision"] as? String ?? "development"
                NSApplication.shared.orderFrontStandardAboutPanel(options: [
                    .applicationName: "Amsi Nativ",
                    .credits: NSAttributedString(string:
                        String(localized: "\(NativBuildIdentity.repository)\nBased on Neywa-Labs/nativ. This is an independent fork.\nUpstream: \(upstream)\nFork revision: \(revision)\nMIT notices and model/component licenses are retained in this build."))
                ])
            }
        }
        CommandGroup(after: .appInfo) {
            CheckForUpdatesCommand(softwareUpdater: appDelegate.softwareUpdater)
        }

        CommandGroup(replacing: .newItem) {
            Button("New Chat") {
                perform(.newChat)
            }
            .keyboardShortcut("n")

            MeetingFileCommands(manager: appDelegate.extensionManager)

            Button("New Window", action: openNewWindow)
                .keyboardShortcut("n", modifiers: [.command, .shift])
        }

        CommandGroup(replacing: .sidebar) {
            Button("Toggle Sidebar") {
                perform(.toggleSidebar)
            }
            .keyboardShortcut("s", modifiers: [.control, .command])
        }

        CommandGroup(after: .sidebar) {
            Button("Collapse All Sections") {
                perform(.collapseSidebarSections)
            }
            .keyboardShortcut(".", modifiers: [.command, .option])

            Button("Increase Chat Font Size") {
                appDelegate.increaseChatFontSize()
            }
            .keyboardShortcut("+", modifiers: .command)
            Button("Decrease Chat Font Size") {
                appDelegate.decreaseChatFontSize()
            }
            .keyboardShortcut("-", modifiers: .command)
            Button("Reset Chat Font Size") {
                appDelegate.resetChatFontSize()
            }
            .keyboardShortcut("0", modifiers: .command)
        }

        CommandGroup(replacing: .appSettings) {
            Button("Settings…") {
                perform(.openTab(.settings))
            }
            .keyboardShortcut(",")
        }
    }

    private func openNewWindow() {
        openWindow(id: "main")
    }

    private func perform(_ intent: NativWindowIntent) {
        if let focusedWindow {
            focusedWindow.perform(intent)
        } else {
            appDelegate.performWindowIntent(intent)
        }
    }
}

private struct MeetingFileCommands: View {
    @ObservedObject var manager: NativExtensionManager
    var body: some View {
        if let library = manager.meetingRecordingLibrary {
            MeetingRecordingButtons(library: library)
        }
    }
}

private struct MeetingRecordingButtons: View {
    @ObservedObject var library: AudioCaptureLibrary
    var body: some View {
        if library.phase == .recording, library.activeKind == .meeting {
            Button(library.isRecordingPaused ? "Resume recording" : "Pause recording", action: library.toggleRecordingPause)
            Button("Stop recording") { Task { await library.stop() } }
        } else {
            Button("Record Meeting") { Task { await library.startMeeting() } }
                .disabled(library.isBusy)
        }
    }
}
