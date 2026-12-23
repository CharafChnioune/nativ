import AppKit
import SwiftUI

/// The window in which the user watches Amsi's screen, and the switches Amsi obeys between two actions.
@MainActor
@Observable
final class AmsiScreen {
    static let shared = AmsiScreen()
    var image: NSImage?
    var status = ""
    var paused = false
    var stopped = false
    /// How often Stop was pressed. Work that did not start with the user's go, such as the draft mails of a meeting,
    /// watches this and leaves `stopped` and `paused` of a run in the chat alone.
    @ObservationIgnored private(set) var stops = 0
    @ObservationIgnored var target: pid_t?
    @ObservationIgnored private var window: NSWindow?
    @ObservationIgnored private var refresh: Task<Void, Never>?

    func show() {
        if window == nil {
            let created = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 446),
                                   styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            created.title = String(localized: "Amsi's screen")
            created.isReleasedWhenClosed = false
            created.contentView = NSHostingView(rootView: AmsiScreenView())
            if let visible = NSScreen.main?.visibleFrame {
                created.setFrameTopLeftPoint(NSPoint(x: visible.maxX - 660, y: visible.maxY - 20))
            }
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: created, queue: .main) { _ in
                Task { @MainActor in AmsiScreen.shared.closed() }
            }
            window = created
        }
        // Never take the keyboard from what the user is doing.
        window?.orderFront(nil)
        guard refresh == nil else { return }
        refresh = Task { [weak self] in
            // shortcut: four still images a second instead of a video stream, upgrade when the view must be smooth.
            while !Task.isCancelled, let self {
                if let shot = try? await AmsiDisplay.shared.shot(user: false) { self.image = NSImage(data: shot.jpeg) }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    func stop() {
        stopped = true
        stops += 1
    }

    /// Closing the window ends Amsi's screen. macOS moves the windows that are left there to the user's screen.
    private func closed() {
        refresh?.cancel()
        refresh = nil
        image = nil
        AmsiDisplay.shared.close()
    }

    func bringToUser() {
        paused = true
        guard let target, let amsi = AmsiDisplay.shared.bounds else { return }
        Task {
            guard (try? await AmsiHands().moveFrontWindow(target, into: AmsiDisplay.userBounds, amsi: amsi)) != nil else { return }
            NSRunningApplication(processIdentifier: target)?.activate()
        }
    }
}

private struct AmsiScreenView: View {
    @Bindable private var screen = AmsiScreen.shared

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if let image = screen.image {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                        .accessibilityLabel(Text("Live view of Amsi's screen"))
                } else {
                    ProgressView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.black)
            HStack(spacing: 8) {
                Text(verbatim: screen.status).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 8)
                Button(screen.paused ? "Resume" : "Pause") { screen.paused.toggle() }
                Button("Show on my screen") { screen.bringToUser() }
                    .help("Move the window Amsi works in to your screen and pause Amsi.")
                Button("Stop", role: .destructive) { screen.stop() }
            }
            .padding(8)
        }
        .frame(minWidth: 420, minHeight: 300)
    }
}
