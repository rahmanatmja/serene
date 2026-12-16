import CoreImage
import UIKit
import ImageIO

/// Renders a full recipe (crop ratio → film look → date stamp). Shared by capture,
/// the editor and "paste recipe" in the gallery.
enum RecipeRenderer {
    static func render(_ base: CIImage, recipe: FilmRecipe, seed: CGFloat, mask: CIImage? = nil) -> CIImage {
        var start = normalized(base)
        if let mask, recipe.settings.portraitBlur > 0.01 {
            start = Portrait.blur(start, mask: mask, amount: recipe.settings.portraitBlur)
        }
        var img = geometry(start, recipe: recipe)
        if let z = recipe.zoom, z > 1.001 { img = zoomCrop(img, factor: z) }
        if let a = recipe.aspect { img = crop(img, aspect: a) }
        var out = FilmPipeline.apply(img, look: FilmLook.find(recipe.lookID), settings: recipe.settings,
                                     grainSeed: seed, effectSeed: recipe.seed ?? 0)
        if let stamp = recipe.stamp, !stamp.isEmpty { out = DateStamp.apply(stamp, to: out) }
        if let b = recipe.border.flatMap(FilmBorder.init(rawValue:)) {
            out = b.apply(to: out, info: recipe.borderText)
        }
        return out
    }

    /// Same framing as `render` (geometry, zoom, crop) without the look: the "before" image.
    static func framing(_ base: CIImage, recipe: FilmRecipe) -> CIImage {
        var img = geometry(normalized(base), recipe: recipe)
        if let z = recipe.zoom, z > 1.001 { img = zoomCrop(img, factor: z) }
        if let a = recipe.aspect { img = crop(img, aspect: a) }
        return img
    }

    /// Editor geometry: quarter turns, then straighten (rotate + crop to fill).
    static func geometry(_ img: CIImage, recipe: FilmRecipe) -> CIImage {
        var out = img
        let turns = ((recipe.quarterTurns ?? 0) % 4 + 4) % 4
        for _ in 0..<turns { out = normalized(out.oriented(.left)) }
        if let deg = recipe.straighten, abs(deg) > 0.01 { out = straightened(out, degrees: deg) }
        return out
    }

    /// Rotates by `degrees` and crops the largest same-shape rectangle inside (no empty corners).
    static func straightened(_ img: CIImage, degrees: Double) -> CIImage {
        let e = img.extent
        let t = CGFloat(abs(degrees) * .pi / 180)
        let w = e.width, h = e.height
        let s = min(w / (w * cos(t) + h * sin(t)), h / (w * sin(t) + h * cos(t)))
        let rot = img.transformed(by: CGAffineTransform(translationX: -e.midX, y: -e.midY)
            .concatenating(CGAffineTransform(rotationAngle: CGFloat(-degrees * .pi / 180)))
            .concatenating(CGAffineTransform(translationX: e.midX, y: e.midY)))
        let cw = (w * s).rounded(), ch = (h * s).rounded()
        return normalized(rot.cropped(to: CGRect(x: (e.midX - cw / 2).rounded(), y: (e.midY - ch / 2).rounded(),
                                                  width: cw, height: ch)))
    }

    static func normalized(_ img: CIImage) -> CIImage {
        img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
    }

    /// Centre crop to 1/factor of the width and height (digital zoom).
    static func zoomCrop(_ img: CIImage, factor: Double) -> CIImage {
        let e = img.extent
        let w = (e.width / CGFloat(factor)).rounded(), h = (e.height / CGFloat(factor)).rounded()
        let rect = CGRect(x: e.minX + ((e.width - w) / 2).rounded(), y: e.minY + ((e.height - h) / 2).rounded(),
                          width: w, height: h)
        return normalized(img.cropped(to: rect))
    }

    /// Centre crop to width / height = aspect.
    static func crop(_ img: CIImage, aspect: Double) -> CIImage {
        let e = img.extent
        guard e.width > 0, e.height > 0, aspect > 0 else { return img }
        let current = e.width / e.height
        var rect = e
        if current > CGFloat(aspect) {
            let w = (e.height * CGFloat(aspect)).rounded()
            rect = CGRect(x: e.minX + ((e.width - w) / 2).rounded(), y: e.minY, width: w, height: e.height)
        } else if current < CGFloat(aspect) {
            let h = (e.width / CGFloat(aspect)).rounded()
            rect = CGRect(x: e.minX, y: e.minY + ((e.height - h) / 2).rounded(), width: e.width, height: h)
        }
        return normalized(img.cropped(to: rect))
    }
}

/// Orange "digital" date stamp in the bottom-right corner, like old point-and-shoots.
enum DateStamp {
    /// Caption for borders: "Portra 400 · 15.12.26".
    private static let captionFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "dd.MM.yy"
        return f
    }()

    static func borderCaption(look: String, date: Date = Date()) -> String {
        "\(look)  ·  \(captionFormatter.string(from: date))"
    }

    static func text(for date: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "''yy  MM  dd"
        return f.string(from: date)
    }

    static func apply(_ text: String, to image: CIImage) -> CIImage {
        let e = image.extent
        let fontSize = max(e.width, e.height) * 0.028
        let font = UIFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .semibold)
        let color = UIColor(red: 1.0, green: 0.56, blue: 0.16, alpha: 0.92)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .kern: fontSize * 0.08]
        let str = NSAttributedString(string: text, attributes: attrs)
        let size = str.size()
        let pad = fontSize * 0.6
        let canvas = CGSize(width: ceil(size.width + pad * 2), height: ceil(size.height + pad * 2))

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let rendered = UIGraphicsImageRenderer(size: canvas, format: format).image { ctx in
            ctx.cgContext.setShadow(offset: .zero, blur: fontSize * 0.35, color: color.withAlphaComponent(0.8).cgColor)
            str.draw(at: CGPoint(x: pad, y: pad))
        }
        guard let cg = rendered.cgImage else { return image }
        let margin = min(e.width, e.height) * 0.045
        let stamp = CIImage(cgImage: cg).transformed(by: CGAffineTransform(
            translationX: e.maxX - canvas.width - margin + pad, y: e.minY + margin - pad))
        let over = CIFilter(name: "CISourceOverCompositing")
        over?.setValue(stamp, forKey: kCIInputImageKey)
        over?.setValue(image, forKey: kCIInputBackgroundImageKey)
        return over?.outputImage?.cropped(to: e) ?? image
    }
}

/// Portrait mode: background blur from the person matte or depth saved with the photo.
enum Portrait {
    /// Foreground mask (white = keep sharp) from an image file's auxiliary data, upright, or nil.
    static func mask(fromData data: Data) -> CIImage? {
        if let m = CIImage(data: data, options: [.auxiliaryPortraitEffectsMatte: true, .applyOrientationProperty: true]) {
            return m
        }
        if let d = CIImage(data: data, options: [.auxiliaryDisparity: true, .applyOrientationProperty: true]) {
            return fromDisparity(d)
        }
        return nil
    }

    static func mask(fromURL url: URL, orientation: Int32) -> CIImage? {
        if let m = CIImage(contentsOf: url, options: [.auxiliaryPortraitEffectsMatte: true]) {
            return m.oriented(forExifOrientation: orientation)
        }
        if let d = CIImage(contentsOf: url, options: [.auxiliaryDisparity: true]) {
            return fromDisparity(d.oriented(forExifOrientation: orientation))
        }
        return nil
    }

    /// Near = white. Disparity is normalised, then the nearest ~40% is kept sharp.
    private static func fromDisparity(_ d: CIImage) -> CIImage? {
        let ctx = CIContext(options: [.workingColorSpace: NSNull()])
        guard let minMax = CIFilter(name: "CIAreaMinMaxRed", parameters: [
            kCIInputImageKey: d, kCIInputExtentKey: CIVector(cgRect: d.extent)])?.outputImage else { return nil }
        var px = [Float](repeating: 0, count: 4)
        ctx.render(minMax, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                   format: .RGBAf, colorSpace: nil)
        let lo = px[0], hi = max(px[1], px[0] + 1e-3)
        // (d - lo) / (hi - lo), then a soft step around 0.55.
        let span = hi - lo
        let norm = d.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: CGFloat(1 / span), y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: CGFloat(1 / span), y: 0, z: 0, w: 0),
            "inputBVector": CIVector(x: CGFloat(1 / span), y: 0, z: 0, w: 0),
            "inputBiasVector": CIVector(x: CGFloat(-lo / span), y: CGFloat(-lo / span), z: CGFloat(-lo / span), w: 0),
        ])
        return norm.applyingFilter("CIColorControls", parameters: [kCIInputContrastKey: 3.0])
            .applyingFilter("CIColorClamp")
    }

    static func blur(_ img: CIImage, mask: CIImage, amount: Double) -> CIImage {
        let e = img.extent
        let m = RecipeRenderer.normalized(mask)
        let scaled = m.transformed(by: CGAffineTransform(scaleX: e.width / m.extent.width, y: e.height / m.extent.height))
            .applyingGaussianBlur(sigma: Double(max(e.width, e.height)) / 600)   // soft edges
            .cropped(to: e)
        // Blur where the mask is dark (background).
        let inverted = scaled.applyingFilter("CIColorInvert")
        let radius = amount * Double(max(e.width, e.height)) / 120
        let out = img.clampedToExtent().applyingFilter("CIMaskedVariableBlur", parameters: [
            "inputMask": inverted, kCIInputRadiusKey: radius,
        ])
        return out.cropped(to: e)
    }
}

/// Text for the "Camera info" border: device | look | 24mm f/1.78 1/120s ISO 64 | date.
enum InfoCaption {
    /// Device name for the bar; your own border text replaces it when set.
    static var deviceName: String {
        let custom = (UserDefaults.standard.string(forKey: "borderCustomText") ?? "").trimmingCharacters(in: .whitespaces)
        if !custom.isEmpty { return custom }
        var u = utsname()
        uname(&u)
        let id = withUnsafeBytes(of: &u.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return models[id] ?? UIDevice.current.model
    }

    private static let models: [String: String] = [
        "iPhone14,2": "iPhone 13 Pro", "iPhone14,3": "iPhone 13 Pro Max", "iPhone14,5": "iPhone 13",
        "iPhone14,7": "iPhone 14", "iPhone14,8": "iPhone 14 Plus",
        "iPhone15,2": "iPhone 14 Pro", "iPhone15,3": "iPhone 14 Pro Max",
        "iPhone15,4": "iPhone 15", "iPhone15,5": "iPhone 15 Plus",
        "iPhone16,1": "iPhone 15 Pro", "iPhone16,2": "iPhone 15 Pro Max",
        "iPhone17,1": "iPhone 16 Pro", "iPhone17,2": "iPhone 16 Pro Max",
        "iPhone17,3": "iPhone 16", "iPhone17,4": "iPhone 16 Plus",
    ]

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy.MM.dd  HH:mm"
        return f
    }()

    static func specs(focal: Double?, fNumber: Double?, shutter: Double?, iso: Double?) -> String {
        var p: [String] = []
        if let focal, focal > 0 { p.append("\(Int(focal.rounded()))mm") }
        if let fNumber, fNumber > 0 { p.append(String(format: "f/%.2g", fNumber)) }
        if let shutter, shutter > 0 {
            p.append(shutter >= 0.5 ? String(format: "%.1fs", shutter) : "1/\(Int((1 / shutter).rounded()))s")
        }
        if let iso, iso > 0 { p.append("ISO \(Int(iso))") }
        return p.joined(separator: "  ")
    }

    static func make(look: String, specs: String, date: Date = Date()) -> String {
        [deviceName, look, specs, dateFormatter.string(from: date)].joined(separator: "|")
    }

    /// From image properties (EXIF).
    static func make(look: String, properties: [String: Any], date: Date) -> String {
        let exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
        let iso = (exif[kCGImagePropertyExifISOSpeedRatings as String] as? [Double])?.first
        let s = specs(focal: exif[kCGImagePropertyExifFocalLenIn35mmFilm as String] as? Double,
                      fNumber: exif[kCGImagePropertyExifFNumber as String] as? Double,
                      shutter: exif[kCGImagePropertyExifExposureTime as String] as? Double,
                      iso: iso)
        return make(look: look, specs: s, date: date)
    }
}
