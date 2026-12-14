import Carbon.HIToolbox
import Foundation

/// Global hotkey via Carbon's RegisterEventHotKey: needs no Accessibility permission.
///
/// Every instance installs its own application-level handler, so each handler is called for
/// EVERY registered hotkey. The handler therefore checks the pressed key's `EventHotKeyID`
/// and ignores presses that belong to another instance (otherwise a second hotkey would also
/// fire the first one's action).
final class HotKey {
    static let signature = OSType(0x534D_4F4C)  // 'SMOL'

    let id: UInt32
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    var onPress: (@MainActor () -> Void)?

    init?(keyCode: UInt32, modifiers: UInt32, id: UInt32 = 1, onPress: @escaping @MainActor () -> Void) {
        self.id = id
        self.onPress = onPress

        var spec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let me = Unmanaged.passUnretained(self).toOpaque()
        let installed = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData in
                guard let event, let userData else { return OSStatus(eventNotHandledErr) }
                var pressed = EventHotKeyID()
                let status = GetEventParameter(
                    event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                    nil, MemoryLayout<EventHotKeyID>.size, nil, &pressed)
                guard status == noErr else { return OSStatus(eventNotHandledErr) }
                let hotKey = Unmanaged<HotKey>.fromOpaque(userData).takeUnretainedValue()
                guard pressed.signature == HotKey.signature, pressed.id == hotKey.id else {
                    return OSStatus(eventNotHandledErr)  // someone else's key: let their handler run
                }
                Task { @MainActor in hotKey.onPress?() }
                return noErr
            }, 1, &spec, me, &handlerRef)
        guard installed == noErr else { return nil }

        let hotKeyID = EventHotKeyID(signature: HotKey.signature, id: id)
        guard
            RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &hotKeyRef) == noErr
        else {
            if let handlerRef { RemoveEventHandler(handlerRef) }
            return nil
        }
    }

    deinit {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let handlerRef { RemoveEventHandler(handlerRef) }
    }

    /// Test hook: delivers a synthetic "hotkey pressed" event for `id` through the same path a
    /// real key press takes, without touching the keyboard.
    static func simulatePress(id: UInt32) {
        var event: EventRef?
        guard CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed), 0, 0, &event) == noErr,
              let event else { return }
        var hotKeyID = EventHotKeyID(signature: signature, id: id)
        SetEventParameter(
            event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
            MemoryLayout<EventHotKeyID>.size, &hotKeyID)
        SendEventToEventTarget(event, GetApplicationEventTarget())
        ReleaseEvent(event)
    }
}
