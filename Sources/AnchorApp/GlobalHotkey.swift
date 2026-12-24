import Carbon.HIToolbox
import Foundation

/// ⌥⌘R, registered process-wide.
///
/// `RegisterEventHotKey` rather than an event tap: a tap needs an Accessibility grant,
/// and TCC grants key off the code signature - which for an ad-hoc-signed app changes on
/// every rebuild, so the grant would need re-giving constantly. This API needs no grant
/// at all.
///
/// Fixed combination in this slice. A rebinding UI is not worth its weight before anyone
/// has used the fixed one.
final class GlobalHotkey {

    private var reference: EventHotKeyRef?
    private var handlerReference: EventHandlerRef?

    /// The C callback takes no context pointer, so the handler has to live somewhere
    /// static. Main actor because that is where it genuinely runs: the handler is
    /// installed on the application event target, which is serviced by the main run
    /// loop, and it recentres a session that is main-actor state.
    @MainActor private static var handler: (() -> Void)?

    /// Returns nil on success, or a sentence explaining why the key will not fire.
    @MainActor
    func register(_ handler: @escaping () -> Void) -> String? {
        Self.handler = handler

        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                      eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            MainActor.assumeIsolated { GlobalHotkey.handler?() }
            return noErr
        }, 1, &eventType, nil, &handlerReference)
        guard status == noErr else {
            return "Could not install the hotkey handler (OSStatus \(status))."
        }

        let identifier = EventHotKeyID(signature: OSType(0x414E4352), id: 1)  // 'ANCR'
        let registration = RegisterEventHotKey(UInt32(kVK_ANSI_R),
                                               UInt32(optionKey | cmdKey),
                                               identifier,
                                               GetApplicationEventTarget(),
                                               0,
                                               &reference)
        guard registration == noErr else {
            // Almost always another app already holding the combination. Saying so
            // beats a key that silently does nothing.
            return "⌥⌘R is already taken by another app, so the shortcut is off."
        }
        return nil
    }

    @MainActor
    func unregister() {
        if let reference { UnregisterEventHotKey(reference) }
        if let handlerReference { RemoveEventHandler(handlerReference) }
        reference = nil
        handlerReference = nil
        Self.handler = nil
    }
}
