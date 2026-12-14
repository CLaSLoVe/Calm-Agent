import AppKit

struct PresentationDisplay {
    let frame: NSRect
    let visible: NSRect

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

    func anchor(_ home: NSRect, from source: NSRect?) -> NSRect {
        if owns(home) { return home }
        guard let source, !source.isEmpty else {
            return NSRect(x: visible.maxX - home.width - 42, y: visible.maxY - home.height - 80,
                          width: home.width, height: home.height)
        }
        let x = (home.minX - source.minX) / max(1, source.width - home.width)
        let y = (home.minY - source.minY) / max(1, source.height - home.height)
        return NSRect(x: (visible.minX + (visible.width - home.width) * x).rounded(),
                      y: (visible.minY + (visible.height - home.height) * y).rounded(),
                      width: home.width, height: home.height)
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
