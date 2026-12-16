import AppKit
import ColorSync

struct PresentationDisplay: Equatable {
    let frame: NSRect
    let visible: NSRect
    var identifier: String?

    // Only resolve hardware identities on launch, display changes and deliberate drops.
    static var connected: [Self] {
        NSScreen.screens.map { screen in
            var display = Self(frame: screen.frame, visible: screen.visibleFrame)
            if let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
               let uuid = CGDisplayCreateUUIDFromDisplayID(number.uint32Value) {
                display.identifier = CFUUIDCreateString(nil, uuid.takeRetainedValue()) as String
            }
            return display
        }
    }

    static func at(_ point: NSPoint, in displays: [Self]) -> Self? {
        displays.first { $0.frame.contains(point) }
    }

    func owns(_ rect: NSRect) -> Bool {
        !rect.isEmpty && frame.contains(NSPoint(x: rect.midX, y: rect.midY))
    }

    func commandFrame(size: NSSize) -> NSRect {
        let safe = visible.insetBy(dx: 16, dy: 16)
        let width = min(size.width, safe.width)
        let height = min(size.height, safe.height)
        return NSRect(x: safe.midX - width / 2,
                      y: min(safe.maxY - height, visible.midY + visible.height * 0.12 - height / 2),
                      width: width, height: height)
    }

    func defaultAnchor(_ size: NSSize) -> NSRect {
        NSRect(x: visible.maxX - size.width - 42, y: visible.maxY - size.height - 80,
               width: size.width, height: size.height)
    }
}

/// A saved position is independent of the panel's current animation, size and temporary display.
struct CapsuleParking: Codable {
    let frame: NSRect
    private let displayFrame: NSRect?
    private let displayID: String?

    init(frame: NSRect, on display: PresentationDisplay?) {
        self.frame = frame
        displayFrame = display?.frame
        displayID = display?.identifier
    }

    func display(in displays: [PresentationDisplay]) -> PresentationDisplay? {
        if let displayID { return displays.first { $0.identifier == displayID } }
        return displays.first { $0.owns(frame) }
    }

    func anchor(on display: PresentationDisplay, size: NSSize) -> NSRect {
        let source = displayFrame ?? display.frame
        let corner = DockCorner(anchor: frame, screen: source)
        let dx = corner.right ? display.frame.maxX - source.maxX : display.frame.minX - source.minX
        let dy = corner.top ? display.frame.maxY - source.maxY : display.frame.minY - source.minY
        return corner.align(size, to: frame.offsetBy(dx: dx, dy: dy))
    }

    static func restore(from preferences: UserDefaults, displays: [PresentationDisplay], size: NSSize) -> Self? {
        guard let first = displays.first else { return nil }
        let legacy = preferences.string(forKey: "capsule.parkingFrame").map(NSRectFromString)
        if let data = preferences.data(forKey: "capsule.parkingDisplay"),
           let saved = try? JSONDecoder().decode(Self.self, from: data), !saved.frame.isEmpty,
           legacy == nil || legacy == saved.frame {
            return saved
        }
        let position: Self
        if let legacy, !legacy.isEmpty, legacy.midX.isFinite, legacy.midY.isFinite {
            position = Self(frame: legacy, on: displays.first { $0.owns(legacy) })
        } else {
            let frame = first.defaultAnchor(size)
            position = Self(frame: frame, on: first)
        }
        position.saveDisplay(in: preferences)
        return position
    }

    private func saveDisplay(in preferences: UserDefaults) {
        guard displayID != nil, let data = try? JSONEncoder().encode(self) else { return }
        preferences.set(data, forKey: "capsule.parkingDisplay")
    }

    func saveDrop(in preferences: UserDefaults) {
        preferences.set(NSStringFromRect(frame), forKey: "capsule.parkingFrame")
        saveDisplay(in: preferences)
    }
}

extension AppModel {
    var pointerDisplay: PresentationDisplay? {
        #if DEBUG
        if isLiveTest { return testPointerDisplay }
        #endif
        let displays = NSScreen.screens.map { PresentationDisplay(frame: $0.frame, visible: $0.visibleFrame) }
        return PresentationDisplay.at(NSEvent.mouseLocation, in: displays)
            ?? NSScreen.main.map { PresentationDisplay(frame: $0.frame, visible: $0.visibleFrame) }
            ?? displays.first
    }
}
