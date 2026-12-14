import AppKit
import QuartzCore
import SwiftUI

@MainActor
final class CalmMotionDriver: NSObject {
    private var link: CADisplayLink?
    private var clockTarget: ClockTarget?
    private var update: ((Double) -> Void)?
    private var completion: (() -> Void)?
    private var lastTick: CFTimeInterval = 0
    private var started: CFTimeInterval = 0
    private var duration: TimeInterval = 0
    private var revision = 0
    var isRunning: Bool { link != nil }

    private final class ClockTarget: NSObject {
        weak var owner: CalmMotionDriver?
        @objc func tick(_ link: CADisplayLink) { owner?.tick(link) }
    }
    deinit { link?.invalidate() }
    func cancel() {
        revision += 1
        link?.invalidate()
        link = nil
        clockTarget = nil
        update = nil
        completion = nil
    }
    func run(
        duration: TimeInterval, window: NSWindow? = nil,
        update: @escaping (Double) -> Void, completion: @escaping () -> Void = {}
    ) {
        cancel()
        guard duration > 0, let screen = window?.screen ?? NSScreen.main else {
            update(1)
            completion()
            return
        }
        self.update = update
        self.completion = completion
        self.duration = duration
        started = CACurrentMediaTime()
        lastTick = started
        let target = ClockTarget()
        target.owner = self
        clockTarget = target
        let selector = #selector(ClockTarget.tick(_:))
        let displayLink = screen.displayLink(target: target, selector: selector)
        link = displayLink
        displayLink.add(to: .main, forMode: .common)
        let ticket = revision
        DispatchQueue.main.asyncAfter(deadline: .now() + duration / 3) { [weak self] in
            guard let self, self.revision == ticket, self.lastTick == self.started else { return }
            self.advance()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
            guard let self, self.revision == ticket else { return }
            self.frame(1)
        }
    }
    private func tick(_ link: CADisplayLink) {
        guard self.link === link else { return }
        advance()
    }
    private func advance() {
        lastTick = CACurrentMediaTime()
        frame(max(0, min(1, (lastTick - started) / duration)))
    }
    private func frame(_ t: Double) {
        let ticket = revision
        update?(t * t * t * (t * (6 * t - 15) + 10))
        guard ticket == revision else { return }
        if t >= 1 {
            let finished = completion
            cancel()
            finished?()
        }
    }
}

@MainActor
enum CalmMotion {
    static let expand: TimeInterval = 0.32
    static let collapse: TimeInterval = 0.26
    static let content: TimeInterval = 0.20
    static func animation(reduced: Bool) -> Animation? {
        reduced ? nil : .easeInOut(duration: content)
    }
    static func layout(reduced: Bool) -> Animation? {
        reduced ? nil : .smooth(duration: 0.32, extraBounce: 0)
    }
    static func response(reduced: Bool, pressed: Bool = false) -> Animation? {
        reduced ? nil : .easeOut(duration: pressed ? 0.09 : 0.18)
    }
    // Keep the document's layout and aspect ratio intact as its outline becomes a row.
    static func cardScale(from content: NSSize, into bounds: NSSize) -> CGFloat {
        guard content.width > 0, content.height > 0 else { return 1 }
        return min(1, bounds.width / content.width, bounds.height / content.height)
    }
    static func blend(_ a: NSRect, _ b: NSRect, _ t: Double) -> NSRect {
        NSRect(
            x: a.minX + (b.minX - a.minX) * t, y: a.minY + (b.minY - a.minY) * t,
            width: a.width + (b.width - a.width) * t, height: a.height + (b.height - a.height) * t)
    }
}

private struct CalmReducedMotionKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var calmReducedMotion: Bool {
        get { self[CalmReducedMotionKey.self] }
        set { self[CalmReducedMotionKey.self] = newValue }
    }
}
