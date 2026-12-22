import CoreImage
import QuartzCore

/// Covers a switch between two physical lenses in the viewfinder. The camera delivers nothing, then a few
/// dark frames; meanwhile the last picture zooms towards the new lens, then the new one fades in.
final class LensTransition {
    private let lock = NSLock()
    private var from: CIImage?
    private var ratio: CGFloat = 1
    private var began: CFTimeInterval = 0
    private var switchedAt: CFTimeInterval?
    private var readyAt: CFTimeInterval?

    private static let zoomTime = 0.32, fadeTime = 0.2, longest = 0.9

    /// Session queue, just before the switch.
    func begin(from image: CIImage?, ratio: CGFloat) {
        lock.lock(); defer { lock.unlock() }
        from = image
        self.ratio = min(max(ratio, 0.1), 10)
        began = CACurrentMediaTime()
        switchedAt = nil
        readyAt = nil
    }

    /// Session queue, once the new lens is connected.
    func switched() {
        lock.lock(); defer { lock.unlock() }
        switchedAt = CACurrentMediaTime()
    }

    /// For every camera frame: true while it should not be shown yet.
    func shouldHold(adjusting: Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard from != nil, readyAt == nil else { return false }
        guard let s = switchedAt else { return true }
        let t = CACurrentMediaTime() - s
        // The first frames are always dark; after that wait for the exposure, but never long.
        if t < 0.15 || (adjusting && t < Self.longest) { return true }
        readyAt = CACurrentMediaTime()
        return false
    }

    var isActive: Bool {
        lock.lock(); defer { lock.unlock() }
        return from != nil
    }

    /// The picture for the viewfinder right now. `latest`: the newest frame that may be shown.
    func image(latest: CIImage) -> CIImage {
        lock.lock(); defer { lock.unlock() }
        guard let from else { return latest }
        let now = CACurrentMediaTime()
        // The camera never came back (interruption): don't keep an old picture.
        if readyAt == nil && now - began > 5 { self.from = nil; return latest }

        // Zooming in: the old picture grows. Zooming out: the new one starts large and settles.
        let zoom = Self.ease((now - began) / Self.zoomTime)
        let old = Self.scaled(from, ratio > 1 ? pow(ratio, zoom) : 1, to: latest.extent)
        guard let readyAt else { return old }
        let t = now - readyAt
        let settle = ratio < 1 ? pow(1 / ratio, 1 - Self.ease(t / Self.zoomTime)) : 1
        let new = Self.scaled(latest, settle, to: latest.extent)
        if t >= Self.fadeTime {
            if ratio >= 1 || t >= Self.zoomTime { self.from = nil }
            return new
        }
        let fade = CIFilter(name: "CIDissolveTransition", parameters: [
            kCIInputImageKey: old, kCIInputTargetImageKey: new, kCIInputTimeKey: t / Self.fadeTime])
        return fade?.outputImage?.cropped(to: latest.extent) ?? new
    }

    private static func ease(_ x: Double) -> CGFloat {
        let t = min(max(x, 0), 1)
        return CGFloat(t * t * (3 - 2 * t))
    }

    /// Fills `area`, magnified around the middle.
    private static func scaled(_ img: CIImage, _ k: CGFloat, to area: CGRect) -> CIImage {
        let e = img.extent
        guard e.width > 0, e.height > 0 else { return img }
        let s = max(area.width / e.width, area.height / e.height) * k
        if abs(s - 1) < 0.0005 && e == area { return img }
        return img.transformed(by: CGAffineTransform(translationX: -e.midX, y: -e.midY)
            .concatenating(CGAffineTransform(scaleX: s, y: s))
            .concatenating(CGAffineTransform(translationX: area.midX, y: area.midY))).cropped(to: area)
    }
}
