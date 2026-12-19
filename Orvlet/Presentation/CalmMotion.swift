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
            let ticket = revision
            update(1)
            if revision == ticket { completion() }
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
        let peak = Float(min(120, screen.maximumFramesPerSecond))
        if peak > 60 {
            displayLink.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: peak, preferred: peak)
        }
        link = displayLink
        displayLink.add(to: .main, forMode: .common)
        let ticket = revision
        DispatchQueue.main.asyncAfter(deadline: .now() + duration / 3) { [weak self] in
            guard let self, self.revision == ticket, self.lastTick == self.started else { return }
            self.advance(to: CACurrentMediaTime())
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
            guard let self, self.revision == ticket else { return }
            self.frame(1)
        }
    }
    private func tick(_ link: CADisplayLink) {
        guard self.link === link else { return }
        // Align geometry and opacity to presentation time, even when main-thread callbacks arrive unevenly.
        advance(to: link.targetTimestamp)
    }
    private func advance(to timestamp: CFTimeInterval) {
        guard timestamp > lastTick else { return }
        lastTick = timestamp
        frame(max(0, min(1, (lastTick - started) / duration)))
    }
    private func frame(_ t: Double) {
        let ticket = revision
        update?(CalmMotion.progress(t))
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
    // Zero speed at both ends, with a longer deceleration than acceleration.
    static func progress(_ t: Double) -> Double { t * t * (6 - 8 * t + 3 * t * t) }
    static func animation(reduced: Bool) -> Animation? {
        reduced ? nil : .smooth(duration: content, extraBounce: 0)
    }
    static func layout(reduced: Bool) -> Animation? {
        reduced ? nil : .smooth(duration: 0.32, extraBounce: 0)
    }
    static func response(reduced: Bool, pressed: Bool = false) -> Animation? {
        reduced ? nil : .easeOut(duration: pressed ? 0.06 : 0.14)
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

extension View {
    // Scope feedback to the composited alpha. A button can change its label,
    // the selected task and window geometry in the very same transaction.
    func calmOpacity(_ value: Double, reduced: Bool, pressed: Bool = false) -> some View {
        animation(CalmMotion.response(reduced: reduced, pressed: pressed)) { content in
            content.opacity(value)
        }
    }
}

struct CalmButtonStyle: ButtonStyle {
    @Environment(\.calmReducedMotion) private var reduced
    @Environment(\.accessibilityReduceMotion) private var systemReduced
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(Rectangle())
            .calmOpacity(!enabled ? 0.45 : configuration.isPressed ? 0.60 : 1,
                         reduced: reduced || systemReduced, pressed: configuration.isPressed)
    }
}
