import AppKit

@MainActor
final class NativWindowRegistry {
    private final class Entry {
        weak var state: NativWindowState?
        weak var window: (any NativWindowHandle)?

        init(state: NativWindowState, window: any NativWindowHandle) {
            self.state = state
            self.window = window
        }
    }

    private var entries: [NativWindowState.ID: Entry] = [:]
    private var pendingIntent: NativWindowIntent?
    private var openWindow: (() -> Void)?
    private var isOpening = false

    func registerWindowOpener(_ opener: @escaping () -> Void) {
        let firstRegistration = openWindow == nil
        openWindow = opener
        if firstRegistration, pendingIntent != nil {
            openInitialWindowIfNeeded()
        }
    }

    func openInitialWindowIfNeeded() {
        removeReleasedEntries()
        guard entries.isEmpty else { return }
        if !requestWindow(), pendingIntent == nil {
            pendingIntent = .activate
        }
    }

    func register(state: NativWindowState, window: any NativWindowHandle) {
        isOpening = false
        entries[state.id] = Entry(state: state, window: window)
        removeReleasedEntries()

        guard let pendingIntent else {
            return
        }
        self.pendingIntent = nil
        activate(state: state, window: window, intent: pendingIntent)
    }

    func unregister(stateID: NativWindowState.ID, window: any NativWindowHandle) {
        guard let registeredWindow = entries[stateID]?.window,
              ObjectIdentifier(registeredWindow) == ObjectIdentifier(window)
        else {
            return
        }
        entries[stateID] = nil
    }

    /// False leaves the system free to perform its default reopen.
    @discardableResult
    func perform(_ intent: NativWindowIntent) -> Bool {
        removeReleasedEntries()
        if let entry = targetEntry(),
           let state = entry.state,
           let window = entry.window
        {
            activate(state: state, window: window, intent: intent)
            return true
        }

        // Launch Services can send a generic reopen while a model link is waiting for its window.
        if pendingIntent == nil || intent != .activate {
            pendingIntent = intent
        }
        return requestWindow()
    }

    private func requestWindow() -> Bool {
        guard let openWindow else { return false }
        guard !isOpening else { return true }
        isOpening = true
        openWindow()
        // Coalesce requests during scene creation, but allow a later click to retry a failed open.
        DispatchQueue.main.async { [weak self] in self?.isOpening = false }
        return true
    }

    private func targetEntry() -> Entry? {
        if let keyWindow = NSApplication.shared.keyWindow,
           let entry = entry(for: keyWindow)
        {
            return entry
        }
        if let mainWindow = NSApplication.shared.mainWindow,
           let entry = entry(for: mainWindow)
        {
            return entry
        }
        for window in NSApplication.shared.orderedWindows {
            if let entry = entry(for: window) {
                return entry
            }
        }
        return entries.values.first
    }

    private func entry(for window: NSWindow) -> Entry? {
        entries.values.first { $0.window?.appKitWindow === window }
    }

    private func activate(
        state: NativWindowState,
        window: any NativWindowHandle,
        intent: NativWindowIntent
    ) {
        state.perform(intent)
        window.activate()
    }

    private func removeReleasedEntries() {
        entries = entries.filter { _, entry in
            entry.state != nil && entry.window != nil
        }
    }
}
