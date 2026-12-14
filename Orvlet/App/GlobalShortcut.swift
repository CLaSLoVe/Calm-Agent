import AppKit
import Carbon

enum SummonShortcut: String, Codable, CaseIterable {
    case optionSpace, controlOptionSpace, commandShiftSpace
    var title: String {
        switch self {
        case .optionSpace: return "⌥ Space"
        case .controlOptionSpace: return "⌃⌥ Space"
        case .commandShiftSpace: return "⇧⌘ Space"
        }
    }
    var modifiers: UInt32 {
        switch self {
        case .optionSpace: return UInt32(optionKey)
        case .controlOptionSpace: return UInt32(controlKey | optionKey)
        case .commandShiftSpace: return UInt32(cmdKey | shiftKey)
        }
    }
}

@MainActor
final class GlobalShortcut {
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    enum Gesture { case down, tap, hold, release }
    private let action: (Gesture) -> Void
    private var threshold: Task<Void, Never>?
    private var held = false
    private var down = false
    init(action: @escaping (Gesture) -> Void) { self.action = action }

    func receive(pressed: Bool) {
        if pressed {
            guard !down else { return }
            down = true
            action(.down)
            threshold = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled, let self, down else { return }
                held = true
                action(.hold)
            }
        } else {
            guard down else { return }
            threshold?.cancel()
            threshold = nil
            down = false
            action(held ? .release : .tap)
            held = false
        }
    }

    func register(_ shortcut: SummonShortcut) -> Bool {
        unregister()
        var events = [UInt32(kEventHotKeyPressed), UInt32(kEventHotKeyReleased)].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: $0)
        }
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, pointer in
            guard let event, let pointer else { return OSStatus(eventNotHandledErr) }
            let owner = Unmanaged<GlobalShortcut>.fromOpaque(pointer).takeUnretainedValue()
            let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            MainActor.assumeIsolated { owner.receive(pressed: pressed) }
            return noErr
        }, events.count, &events, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard status == noErr else { return false }
        return RegisterEventHotKey(
            UInt32(kVK_Space), shortcut.modifiers, EventHotKeyID(signature: 0x4F52_564C, id: 1),
            GetApplicationEventTarget(), 0, &hotKey) == noErr
    }
    func unregister() {
        threshold?.cancel()
        down = false
        if held { action(.release); held = false }
        if let hotKey {
            UnregisterEventHotKey(hotKey)
            self.hotKey = nil
        }
        if let handler {
            RemoveEventHandler(handler)
            self.handler = nil
        }
    }
}
