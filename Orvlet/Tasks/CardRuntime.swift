import AppKit

@MainActor
final class CardRuntime {
    static let shared = CardRuntime()
    private(set) var active = 0
    private var calls: [ContinuousClock.Instant] = []
    private var thumbnails: [URL: (image: CGImage, lastUse: ContinuousClock.Instant)] = [:]
    private let pressure = DispatchSource.makeMemoryPressureSource(eventMask:[.warning,.critical], queue:.main)
    private let sweep = DispatchSource.makeTimerSource(queue:.main)

    private init() {
        pressure.setEventHandler { [weak self] in self?.purge() }
        pressure.resume()
        sweep.schedule(deadline:.now() + 30, repeating:30, leeway:.seconds(2))
        sweep.setEventHandler { [weak self] in self?.expire() }
        sweep.resume()
    }

    func enter(_ language: CommandBarLanguage) throws {
        guard active < 2 else {
            throw AppError.message(language.text("已有两项处理正在运行，请稍后重试。","Two workflows are busy. Retry shortly."))
        }
        active += 1
    }
    func leave() { active -= 1 }

    func chargeInference(_ language: CommandBarLanguage, userInitiated: Bool) throws {
        guard !userInitiated else { return }
        let now = ContinuousClock.now
        calls.removeAll { $0 <= now - .seconds(60) }
        guard calls.count < 12 else {
            throw CardModelFailure.message(language.text("本分钟的自动模型调用已达上限，请一分钟后重试。","Automatic request limit reached. Retry in one minute."))
        }
        calls.append(now)
    }

    var cachedBytes: Int { thumbnails.values.reduce(0) { $0 + $1.image.bytesPerRow * $1.image.height } }
    func thumbnail(_ url: URL, pixels: Int) async -> CGImage? {
        let key = url.appendingPathComponent(String(pixels))
        if let image = thumbnails[key]?.image {
            thumbnails[key]?.lastUse = .now
            return image
        }
        let image = await Task.detached(priority:.utility) { attachmentImage(url, pixels:pixels) }.value
        guard !Task.isCancelled, let image else { return nil }
        thumbnails[key] = (image,.now)
        while cachedBytes > 24 * 1024 * 1024 || thumbnails.count > 128 {
            guard let oldest = thumbnails.min(by:{ $0.value.lastUse < $1.value.lastUse }) else { break }
            thumbnails[oldest.key] = nil
        }
        return image
    }
    private func expire() {
        let cutoff = ContinuousClock.now - .seconds(60)
        thumbnails = thumbnails.filter { $0.value.lastUse > cutoff }
    }
    func purge() { thumbnails.removeAll() }
}
