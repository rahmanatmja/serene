import CoreImage
import UIKit

/// Photo borders: Polaroid, Instax, thin white, 35mm film strip (with sprocket holes).
enum FilmBorder: String, CaseIterable, Identifiable, Codable {
    case polaroid, instax, white, film35, info
    var id: String { rawValue }

    var label: String {
        switch self {
        case .polaroid: return "Polaroid"
        case .instax: return "Instax"
        case .white: return L("White")
        case .film35: return "35mm"
        case .info: return L("Camera info")
        }
    }

    var icon: String {
        switch self {
        case .polaroid: return "square.bottomhalf.filled"
        case .instax: return "rectangle.portrait.bottomhalf.filled"
        case .white: return "square"
        case .film35: return "film"
        case .info: return "info.square"
        }
    }

    /// Margins as fractions of the photo's shorter side: (left/right, top, bottom).
    private var margins: (side: CGFloat, top: CGFloat, bottom: CGFloat) {
        switch self {
        case .polaroid: return (0.06, 0.06, 0.28)
        case .instax: return (0.065, 0.10, 0.25)
        case .white: return (0.035, 0.035, 0.035)
        case .film35: return (0.0, 0.17, 0.17)
        case .info: return (0.0, 0.0, 0.13)
        }
    }

    private var paper: CIColor {
        switch self {
        case .polaroid: return CIColor(red: 0.955, green: 0.945, blue: 0.915)
        case .instax: return CIColor(red: 0.975, green: 0.975, blue: 0.97)
        case .white: return CIColor(red: 1, green: 1, blue: 1)
        case .film35: return CIColor(red: 0.07, green: 0.055, blue: 0.045)
        case .info: return CIColor(red: 1, green: 1, blue: 1)
        }
    }

    /// Wraps the photo in the border. `info` = text printed on the border (look name · date), if any.
    func apply(to image: CIImage, info: String?) -> CIImage {
        let photo = RecipeRenderer.normalized(image)
        let e = photo.extent
        let unit = min(e.width, e.height)
        let m = margins
        // film35 runs along the long side: strips above and below in landscape, beside it in portrait.
        let portraitFilm = self == .film35 && e.height > e.width
        let left = (portraitFilm ? m.top : m.side) * unit
        let right = left
        let top = (portraitFilm ? m.side : m.top) * unit
        let bottom = (portraitFilm ? m.side : m.bottom) * unit
        let canvas = CGRect(x: 0, y: 0, width: (e.width + left + right).rounded(),
                            height: (e.height + top + bottom).rounded())

        var out = CIImage(color: paper).cropped(to: canvas)
        if self == .film35 {
            out = sprockets(on: out, photo: e, portrait: portraitFilm, band: (portraitFilm ? left : top), unit: unit)
        }
        out = photo.transformed(by: CGAffineTransform(translationX: left.rounded(), y: bottom.rounded()))
            .composited(over: out)

        if self == .info {
            out = infoBar(info ?? "", on: out, bottom: bottom, unit: unit)
        } else if let info, !info.isEmpty {
            out = text(info, on: out, photo: e, left: left, bottom: bottom, top: top, portrait: portraitFilm, unit: unit)
        }
        return out.cropped(to: canvas)
    }

    // Small images reused between frames (the live preview redraws 30× a second).
    private static var cache: [String: CGImage] = [:]
    private static let cacheLock = NSLock()
    private static func cached(_ key: String, _ make: () -> CGImage?) -> CGImage? {
        cacheLock.lock()
        if let c = cache[key] { cacheLock.unlock(); return c }
        cacheLock.unlock()
        guard let img = make() else { return nil }
        cacheLock.lock()
        if cache.count > 40 { cache.removeAll() }
        cache[key] = img
        cacheLock.unlock()
        return img
    }

    // MARK: 35mm sprocket holes (one small tile, repeated).
    private func sprockets(on base: CIImage, photo: CGRect, portrait: Bool, band: CGFloat, unit: CGFloat) -> CIImage {
        let holeW = unit * 0.035, holeH = unit * 0.05, pitch = unit * 0.075
        let tileSize = portrait ? CGSize(width: holeH * 1.0, height: pitch) : CGSize(width: pitch, height: holeH)
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = false
        let key = "sprocket-\(Int(unit))-\(portrait)"
        guard let cg = Self.cached(key, {
            UIGraphicsImageRenderer(size: CGSize(width: ceil(tileSize.width), height: ceil(tileSize.height)),
                                    format: fmt).image { _ in
                UIColor(white: 0.93, alpha: 1).setFill()
                let r = portrait
                    ? CGRect(x: 0, y: (pitch - holeW) / 2, width: holeH, height: holeW)
                    : CGRect(x: (pitch - holeW) / 2, y: 0, width: holeW, height: holeH)
                UIBezierPath(roundedRect: r, cornerRadius: holeW * 0.22).fill()
            }.cgImage
        }) else { return base }
        let tiled = CIImage(cgImage: cg).applyingFilter("CIAffineTile",
                                                         parameters: [kCIInputTransformKey: NSValue(cgAffineTransform: .identity)])
        let canvas = base.extent
        var out = base
        if portrait {
            for x in [band * 0.3, canvas.width - band * 0.3 - holeH] {
                let strip = tiled.transformed(by: CGAffineTransform(translationX: x.rounded(), y: 0))
                    .cropped(to: CGRect(x: x.rounded(), y: 0, width: ceil(holeH), height: canvas.height))
                out = strip.composited(over: out)
            }
        } else {
            for y in [band * 0.3, canvas.height - band * 0.3 - holeH] {
                let strip = tiled.transformed(by: CGAffineTransform(translationX: 0, y: y.rounded()))
                    .cropped(to: CGRect(x: 0, y: y.rounded(), width: canvas.width, height: ceil(holeH)))
                out = strip.composited(over: out)
            }
        }
        return out
    }

    // MARK: Camera-info bar: "Device|Look|specs|date"
    private func infoBar(_ caption: String, on base: CIImage, bottom: CGFloat, unit: CGFloat) -> CIImage {
        let parts = caption.components(separatedBy: "|") + ["", "", "", ""]
        let canvas = base.extent
        let big = unit * 0.034, small = unit * 0.022
        func render(_ s: String, _ font: UIFont, _ color: UIColor, key: String) -> CIImage? {
            guard !s.isEmpty else { return nil }
            let str = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color])
            let ts = str.size()
            let fmt = UIGraphicsImageRendererFormat()
            fmt.scale = 1
            fmt.opaque = false
            return Self.cached("info-\(key)-\(Int(font.pointSize))-\(s)", {
                UIGraphicsImageRenderer(size: CGSize(width: ceil(ts.width) + 2, height: ceil(ts.height) + 2),
                                        format: fmt).image { _ in str.draw(at: CGPoint(x: 1, y: 1)) }.cgImage
            }).map { CIImage(cgImage: $0) }
        }
        let dark = UIColor(white: 0.08, alpha: 1), grey = UIColor(white: 0.45, alpha: 1)
        let device = render(parts[0], .systemFont(ofSize: big, weight: .bold), dark, key: "d")
        let look = render(parts[1], .systemFont(ofSize: small, weight: .regular), grey, key: "l")
        let specs = render(parts[2], .systemFont(ofSize: big * 0.82, weight: .semibold), dark, key: "s")
        let date = render(parts[3], .systemFont(ofSize: small, weight: .regular), grey, key: "t")
        let pad = canvas.width * 0.045
        let mid = bottom / 2
        var out = base
        func place(_ img: CIImage?, x: CGFloat, y: CGFloat, right: Bool) {
            guard let img else { return }
            let px = right ? x - img.extent.width : x
            out = img.transformed(by: CGAffineTransform(translationX: px.rounded(), y: y.rounded())).composited(over: out)
        }
        let gap = unit * 0.006
        place(device, x: pad, y: mid + gap, right: false)
        place(look, x: pad, y: mid - gap - (look?.extent.height ?? 0), right: false)
        place(specs, x: canvas.width - pad, y: mid + gap, right: true)
        place(date, x: canvas.width - pad, y: mid - gap - (date?.extent.height ?? 0), right: true)
        // Thin divider before the right-hand block.
        if let specs {
            let w = max(specs.extent.width, date?.extent.width ?? 0)
            let x = canvas.width - pad - w - unit * 0.025
            let line = CIImage(color: CIColor(red: 0.8, green: 0.8, blue: 0.8))
                .cropped(to: CGRect(x: x, y: mid - bottom * 0.22, width: max(1, unit * 0.002), height: bottom * 0.44))
            out = line.composited(over: out)
        }
        return out
    }

    // MARK: Text on the border
    private func text(_ s: String, on base: CIImage, photo: CGRect, left: CGFloat, bottom: CGFloat, top: CGFloat,
                      portrait: Bool, unit: CGFloat) -> CIImage {
        let isFilm = self == .film35
        let size = isFilm ? unit * 0.032 : (self == .white ? unit * 0.022 : unit * 0.042)
        let color: UIColor = isFilm ? UIColor(red: 1, green: 0.55, blue: 0.15, alpha: 0.9)
            : UIColor(white: 0.22, alpha: 0.85)
        let font: UIFont = isFilm
            ? UIFont.monospacedSystemFont(ofSize: size, weight: .semibold)
            : (UIFont(name: "Noteworthy-Light", size: size) ?? UIFont.systemFont(ofSize: size, weight: .light))
        let str = NSAttributedString(string: isFilm ? s.uppercased() : s,
                                     attributes: [.font: font, .foregroundColor: color, .kern: size * 0.06])
        let ts = str.size()
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = false
        guard let cg = Self.cached("text-\(rawValue)-\(Int(size))-\(s)", {
            UIGraphicsImageRenderer(size: CGSize(width: ceil(ts.width) + 2, height: ceil(ts.height) + 2),
                                    format: fmt).image { _ in str.draw(at: CGPoint(x: 1, y: 1)) }.cgImage
        }) else { return base }
        var t = CIImage(cgImage: cg)
        let canvas = base.extent
        var origin: CGPoint
        if isFilm && portrait {
            // Rotate to run along the left strip.
            t = RecipeRenderer.normalized(t.oriented(.left))
            origin = CGPoint(x: left * 0.62, y: canvas.height * 0.08)
        } else if isFilm {
            origin = CGPoint(x: canvas.width * 0.06, y: canvas.height - top * 0.62 - t.extent.height / 2)
        } else if self == .white {
            origin = CGPoint(x: canvas.width - left - t.extent.width, y: (bottom - t.extent.height) / 2)
        } else {
            // Polaroid / Instax: handwritten-style caption in the wide bottom margin.
            origin = CGPoint(x: left + unit * 0.02, y: (bottom - t.extent.height) / 2)
        }
        return t.transformed(by: CGAffineTransform(translationX: origin.x.rounded(), y: origin.y.rounded()))
            .composited(over: base)
    }
}
