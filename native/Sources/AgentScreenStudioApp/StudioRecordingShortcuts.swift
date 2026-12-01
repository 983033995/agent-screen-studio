import Carbon.HIToolbox
import Foundation

/// Register only the two declared shortcuts; never monitor the user's keystrokes.
@MainActor
final class StudioRecordingShortcuts {
    static let shared = StudioRecordingShortcuts()
    private var handler: EventHandlerRef?
    private var keys: [EventHotKeyRef] = []
    private var unavailable: [String] = []
    private var perform: ((UInt32) -> Void)?
    private static let signature: OSType = 0x41535352 // ASSR

    func install(perform: @escaping (UInt32) -> Void) -> [String] {
        self.perform = perform
        if handler != nil { return unavailable }
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let err = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var key = EventHotKeyID()
            guard let event, GetEventParameter(event, EventParamName(kEventParamDirectObject),
                        EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &key) == noErr,
                  key.signature == 0x41535352 else { return OSStatus(eventNotHandledErr) }
            let id = key.id
            Task { @MainActor in StudioRecordingShortcuts.shared.perform?(id) }
            return noErr
        }, 1, &type, nil, &handler)
        guard err == noErr else { return ["⌃⌥⌘R", "⌃⌥⌘A"] }
        unavailable = []
        for (id, code, label) in [(1, kVK_ANSI_R, "⌃⌥⌘R"), (2, kVK_ANSI_A, "⌃⌥⌘A")] {
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(UInt32(code), UInt32(controlKey | optionKey | cmdKey),
                EventHotKeyID(signature: Self.signature, id: UInt32(id)), GetApplicationEventTarget(), 0, &ref)
            if status == noErr, let ref { keys.append(ref) } else { unavailable.append(label) }
        }
        return unavailable
    }
}
