import Carbon.HIToolbox

/// The panel owns this registration only while visible. Carbon reserves ⌥⌘R
/// so pressing it does not also perform an action in the focused application.
@MainActor
final class ComputerHotKey {
    private static let signature: OSType = 0x414D4355 // AMCU
    private static var nextID: UInt32 = 0x414D0000
    private var id: UInt32 = 0
    private var key: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var held = false
    private var onChange: (@MainActor (Bool) -> Void)?

    @discardableResult
    func start(onChange: @escaping @MainActor (Bool) -> Void) -> Bool {
        stop()
        // A release still in the event queue must not affect a reopened panel.
        Self.nextID &+= 1
        id = Self.nextID
        let target = GetApplicationEventTarget()
        let events = [kEventHotKeyPressed, kEventHotKeyReleased].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
        }
        let status = events.withUnsafeBufferPointer {
            InstallEventHandler(target, computerHotKeyHandler, $0.count, $0.baseAddress,
                                Unmanaged.passUnretained(self).toOpaque(), &handler)
        }
        guard status == noErr,
              RegisterEventHotKey(UInt32(kVK_ANSI_R), UInt32(cmdKey | optionKey),
                                  EventHotKeyID(signature: Self.signature, id: id), target,
                                  UInt32(kEventHotKeyExclusive), &key) == noErr else {
            stop()
            return false
        }
        self.onChange = onChange
        return true
    }

    /// The caller cancels an outstanding command on hide. Never treat teardown as a request to submit.
    func stop() {
        onChange = nil
        held = false
        if let key { UnregisterEventHotKey(key) }
        if let handler { RemoveEventHandler(handler) }
        key = nil
        handler = nil
    }

    isolated deinit { stop() }

    fileprivate func handle(_ event: EventHotKeyID, pressed: Bool) -> OSStatus {
        guard event.signature == Self.signature, event.id == id, let onChange else { return OSStatus(eventNotHandledErr) }
        if pressed != held {
            held = pressed
            onChange(pressed)
        }
        return noErr
    }
}

private func computerHotKeyHandler(_ next: EventHandlerCallRef?, _ event: EventRef?, _ data: UnsafeMutableRawPointer?) -> OSStatus {
    guard let event, let data else { return OSStatus(eventNotHandledErr) }
    var id = EventHotKeyID()
    guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                            nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr else {
        return OSStatus(eventNotHandledErr)
    }
    let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
    let monitor = Unmanaged<ComputerHotKey>.fromOpaque(data).takeUnretainedValue()
    return MainActor.assumeIsolated { monitor.handle(id, pressed: pressed) }
}
