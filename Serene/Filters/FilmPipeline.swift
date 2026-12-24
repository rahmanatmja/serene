import CoreImage
import CoreImage.CIFilterBuiltins
import UIKit

/// Turns a clean camera image into the film look. Used for the live preview,
/// video frames and full-resolution photos, so what you see is what you get.
/// Size-dependent effects scale with the image, so a 1.5K preview and a 12/48MP
/// photo look alike. Wide blurs run at quarter resolution to stay fast for video.
enum FilmPipeline {
    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    static func apply(_ input: CIImage, look: FilmLook, settings s: FilmSettings,
                      grainSeed: CGFloat = 0, effectSeed: Int = 0) -> CIImage {
        let extent = input.extent
        let unit = max(extent.width, extent.height) / 1600.0
        var img = input

        // 1. Exposure + white balance (before the LUT, like on a real camera)
        if abs(s.exposure) > 0.001 {
            let f = CIFilter.exposureAdjust()
            f.inputImage = img
            f.ev = Float(s.exposure)
            img = f.outputImage ?? img
        }
        if abs(s.temperature) > 0.001 {
            let f = CIFilter.temperatureAndTint()
            f.inputImage = img
            f.neutral = CIVector(x: 6500 + CGFloat(s.temperature) * 2500, y: 0)
            f.targetNeutral = CIVector(x: 6500, y: 0)
            img = f.outputImage ?? img
        }

        // 2. Film look LUT, blended by intensity
        if look.hasLUT, s.intensity > 0.001, let lut = LUTStore.shared.lut(for: look) {
            let f = CIFilter.colorCubeWithColorSpace()
            f.inputImage = img
            f.cubeDimension = Float(lut.size)
            f.cubeData = lut.data
            f.colorSpace = sRGB
            if let graded = f.outputImage {
                if s.intensity >= 0.999 {
                    img = graded
                } else {
                    let d = CIFilter.dissolveTransition()
                    d.inputImage = img
                    d.targetImage = graded
                    d.time = Float(s.intensity)
                    img = d.outputImage ?? graded
                }
            }
        }

        // 3. Light leak and film burn (random variant per photo)
        if s.lightLeak > 0.001 { img = lightLeak(img, amount: CGFloat(s.lightLeak), seed: effectSeed, extent: extent) }
        if s.filmBurn > 0.001 { img = filmBurn(img, amount: CGFloat(s.filmBurn), seed: effectSeed, extent: extent) }

        // --- Perceptual (sRGB gamma) space from here on.
        let toGamma = CIFilter.linearToSRGBToneCurve()
        toGamma.inputImage = img
        img = toGamma.outputImage ?? img

        // 4. Contrast / saturation
        if abs(s.contrast) > 0.001 || abs(s.saturation) > 0.001 {
            let f = CIFilter.colorControls()
            f.inputImage = img
            f.contrast = Float(1 + s.contrast * 0.5)
            f.saturation = Float(1 + s.saturation)
            f.brightness = 0
            img = f.outputImage ?? img
        }

        // 4b. Editor tools: highlights/shadows, curve, HSL, split toning, clarity, sharpen
        img = EditorTools.apply(img, s, unit: unit)

        // 5. Glows: bloom (soft white glow on highlights) and halation (red glow around them)
        if s.bloom > 0.001 {
            img = glow(img, threshold: 0.65, amount: CGFloat(s.bloom) * 0.8, tint: CIVector(x: 1.0, y: 0.94, z: 0.86),
                       keepOff: 0, sigmas: (10, 34), unit: unit, extent: extent)
        }
        if s.halation > 0.001 {
            img = glow(img, threshold: 0.8, amount: CGFloat(s.halation) * 0.9, tint: CIVector(x: 1.0, y: 0.32, z: 0.10),
                       keepOff: 1, sigmas: (6, 22), unit: unit, extent: extent)
        }

        // 6. Fade, vignette, grain, scratches, dust in one kernel pass
        img = finish(img, settings: s, unit: unit, grainSeed: grainSeed, effectSeed: effectSeed, extent: extent)

        let toLinear = CIFilter.sRGBToneCurveToLinear()
        toLinear.inputImage = img
        img = toLinear.outputImage ?? img

        return img.cropped(to: extent)
    }

    // MARK: - Effects

    private static func finish(_ img: CIImage, settings s: FilmSettings, unit: CGFloat,
                               grainSeed: CGFloat, effectSeed: Int, extent: CGRect) -> CIImage {
        let any = s.fade > 0.001 || s.vignette > 0.001 || s.grain > 0.001 || s.dust > 0.001 || s.scratches > 0.001
        guard any, let kernel = FilmKernels.finish else { return img }

        let gray = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: extent)
        let black = CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: extent)

        var grainImg = gray
        if s.grain > 0.001, let tex = GrainTextures.texture(s.grainType) {
            let scale = max(0.35, unit * CGFloat(s.grainSize))
            let tile = CIFilter.affineTile()
            tile.inputImage = tex
            tile.transform = CGAffineTransform(scaleX: scale, y: scale)
            if let tiled = tile.outputImage {
                let period = 1024 * scale
                let ox = (grainSeed * 37).truncatingRemainder(dividingBy: period)
                let oy = (grainSeed * 61).truncatingRemainder(dividingBy: period)
                grainImg = tiled.transformed(by: CGAffineTransform(translationX: extent.minX - ox, y: extent.minY - oy))
                    .cropped(to: extent)
            }
        }
        let dustImg = s.dust > 0.001 ? (EffectTextures.fit("dust", to: extent, seed: effectSeed) ?? black) : black
        let scratchImg = s.scratches > 0.001 ? (EffectTextures.fit("scratches", to: extent, seed: effectSeed) ?? gray) : gray

        let g = CIVector(x: CGFloat(s.grain * 0.085 / 0.157), y: CGFloat(min(max(s.grainColor, 0), 1)),
                         z: CGFloat(s.dust), w: CGFloat(s.scratches))
        let v = CIVector(x: CGFloat(s.vignette), y: CGFloat(s.fade), z: extent.midX, w: extent.midY)
        let half = CIVector(x: extent.width / 2, y: extent.height / 2)
        return kernel.apply(extent: extent, arguments: [img, grainImg, dustImg, scratchImg, g, v, half]) ?? img
    }

    /// Highlight mask → blurred at quarter resolution (fast) → tinted screen glow.
    private static func glow(_ img: CIImage, threshold: Float, amount: CGFloat, tint: CIVector, keepOff: Float,
                             sigmas: (CGFloat, CGFloat), unit: CGFloat, extent: CGRect) -> CIImage {
        guard let maskK = FilmKernels.highlightMask, let glowK = FilmKernels.glow,
              let mask = maskK.apply(extent: extent, arguments: [img, threshold]) else { return img }
        let q: CGFloat = 0.25
        let small4 = mask.transformed(by: CGAffineTransform(scaleX: q, y: q))
        func blurred(_ sigma: CGFloat) -> CIImage {
            small4.clampedToExtent()
                .applyingGaussianBlur(sigma: Double(max(0.5, sigma * unit * q)))
                .transformed(by: CGAffineTransform(scaleX: 1 / q, y: 1 / q))
                .cropped(to: extent)
        }
        let a = blurred(sigmas.0), b = blurred(sigmas.1)
        return glowK.apply(extent: extent, arguments: [img, mask, a, b, Float(amount), tint, keepOff]) ?? img
    }

    /// Four light-leak variants (corner + colour), chosen by the seed.
    private static func lightLeak(_ img: CIImage, amount: CGFloat, seed: Int, extent: CGRect) -> CIImage {
        let variants: [(CGPoint, CIColor)] = [
            (CGPoint(x: 1.0, y: 0.82), CIColor(red: 1.0, green: 0.42, blue: 0.12)),
            (CGPoint(x: 0.0, y: 0.9), CIColor(red: 1.0, green: 0.28, blue: 0.10)),
            (CGPoint(x: 1.0, y: 0.35), CIColor(red: 1.0, green: 0.30, blue: 0.35)),
            (CGPoint(x: 0.05, y: 0.12), CIColor(red: 1.0, green: 0.62, blue: 0.20)),
        ]
        let v = variants[abs(seed) % variants.count]
        let grad = CIFilter.radialGradient()
        grad.center = CGPoint(x: extent.minX + extent.width * v.0.x, y: extent.minY + extent.height * v.0.y)
        grad.radius0 = 0
        grad.radius1 = Float(max(extent.width, extent.height) * 0.75)
        grad.color0 = CIColor(red: v.1.red, green: v.1.green, blue: v.1.blue, alpha: amount)
        grad.color1 = CIColor(red: v.1.red, green: v.1.green * 0.5, blue: v.1.blue * 0.5, alpha: 0)
        guard let leak = grad.outputImage?.cropped(to: extent) else { return img }
        let screen = CIFilter.screenBlendMode()
        screen.inputImage = leak
        screen.backgroundImage = img
        return screen.outputImage ?? img
    }

    /// Film burn: a hot orange-red glow eating in from the left or right edge.
    private static func filmBurn(_ img: CIImage, amount: CGFloat, seed: Int, extent: CGRect) -> CIImage {
        let left = (abs(seed) / 4) % 2 == 0
        let x = left ? extent.minX - extent.width * 0.08 : extent.maxX + extent.width * 0.08
        var out = img
        let blobs: [(CGFloat, CGFloat, CIColor)] = [
            (0.35, 0.55, CIColor(red: 1.0, green: 0.55, blue: 0.15)),
            (0.70, 0.35, CIColor(red: 1.0, green: 0.22, blue: 0.05)),
        ]
        for (yy, r, color) in blobs {
            let grad = CIFilter.radialGradient()
            grad.center = CGPoint(x: x, y: extent.minY + extent.height * yy)
            grad.radius0 = Float(extent.width * 0.05)
            grad.radius1 = Float(max(extent.width, extent.height) * r)
            grad.color0 = CIColor(red: color.red, green: color.green, blue: color.blue, alpha: amount)
            grad.color1 = CIColor(red: color.red, green: color.green, blue: color.blue, alpha: 0)
            guard let burn = grad.outputImage?.cropped(to: extent) else { continue }
            let screen = CIFilter.screenBlendMode()
            screen.inputImage = burn
            screen.backgroundImage = out
            out = screen.outputImage ?? out
        }
        return out
    }
}

/// Serene's Core Image Metal kernels (FilmKernels.ci.metal).
enum FilmKernels {
    private static let library: Data? = {
        guard let url = Bundle.main.url(forResource: "default", withExtension: "metallib") else { return nil }
        return try? Data(contentsOf: url)
    }()

    private static func load(_ name: String) -> CIColorKernel? {
        guard let lib = library else { return nil }
        return try? CIColorKernel(functionName: name, fromMetalLibraryData: lib)
    }

    static let finish = load("serene_finish")
    static let glow = load("serene_glow")
    static let highlightMask = load("serene_highlight_mask")
    static let double = load("serene_double")
    static let zebra = load("serene_zebra")
    static let lerp = load("serene_lerp")
    static let hsl = load("serene_hsl")
    static let split = load("serene_split")
    static let coc = load("serene_coc")
    static let cocOut = load("serene_cocout")
    static let cocFix = load("serene_cocfix")
    static let edges: CIKernel? = {
        guard let lib = library else { return nil }
        return try? CIKernel(functionName: "serene_edges", fromMetalLibraryData: lib)
    }()
    static let cocAbs = load("serene_cocabs")
    static let layers = load("serene_layers")
    static let still = load("serene_still")
    static let within = warp("serene_within")
    static let far = warp("serene_far")
    static let near = warp("serene_near")
    private static func warp(_ name: String) -> CIKernel? {
        guard let lib = library else { return nil }
        return try? CIKernel(functionName: name, fromMetalLibraryData: lib)
    }
    static let peaking: CIKernel? = {
        guard let lib = library else { return nil }
        return try? CIKernel(functionName: "serene_peaking", fromMetalLibraryData: lib)
    }()
}

/// Viewfinder helpers: zebra, focus peaking, histogram.
enum PreviewAids {
    static func zebra(_ img: CIImage, phase: CGFloat) -> CIImage {
        FilmKernels.zebra?.apply(extent: img.extent, arguments: [img, Float(0.96), Float(phase)]) ?? img
    }

    static func peaking(_ img: CIImage) -> CIImage {
        guard let k = FilmKernels.peaking else { return img }
        return k.apply(extent: img.extent, roiCallback: { _, r in r.insetBy(dx: -2, dy: -2) },
                       arguments: [img.clampedToExtent(), Float(0.12), CIVector(x: 1, y: 0.15, z: 0.15)])?
            .cropped(to: img.extent) ?? img
    }

    /// 64-bin luminance histogram, normalised so the tallest bin is 1.
    static func histogram(_ img: CIImage, context: CIContext) -> [Float]? {
        let e = img.extent
        guard e.width > 0 else { return nil }
        let s = 160 / max(e.width, e.height)
        let small = img.transformed(by: CGAffineTransform(scaleX: s, y: s))
        let luma = small.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0),
            "inputGVector": CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0),
            "inputBVector": CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0),
        ])
        guard let h = CIFilter(name: "CIAreaHistogram", parameters: [
            kCIInputImageKey: luma, kCIInputExtentKey: CIVector(cgRect: luma.extent),
            "inputCount": 64, "inputScale": 1,
        ])?.outputImage else { return nil }
        var buf = [Float](repeating: 0, count: 64 * 4)
        context.render(h, toBitmap: &buf, rowBytes: 64 * 16, bounds: CGRect(x: 0, y: 0, width: 64, height: 1),
                       format: .RGBAf, colorSpace: nil)
        var bins = (0..<64).map { buf[$0 * 4] }
        let m = bins.max() ?? 0
        if m > 0 { bins = bins.map { $0 / m } }
        return bins
    }
}

/// Bundled film-grain textures (tileable, see tools/make_grain.py).
enum GrainType: String, CaseIterable, Identifiable {
    case fine, iso400, push, mm16 = "16mm", super8
    var id: String { rawValue }
    var label: String {
        switch self {
        case .fine: return "Fine 100"
        case .iso400: return "35mm 400"
        case .push: return "Push 1600"
        case .mm16: return "16mm"
        case .super8: return "Super 8"
        }
    }
}

enum GrainTextures {
    private static var cache: [String: CIImage] = [:]
    private static let lock = NSLock()

    static func texture(_ type: String) -> CIImage? {
        lock.lock(); defer { lock.unlock() }
        if let t = cache[type] { return t }
        guard let url = Bundle.main.url(forResource: "grain_\(type)", withExtension: "png", subdirectory: "Grain")
                ?? Bundle.main.url(forResource: "grain_\(type)", withExtension: "png"),
              // No colour management: we need the raw 0…1 values.
              let img = CIImage(contentsOf: url, options: [.colorSpace: NSNull()]) else { return nil }
        let t = img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
        cache[type] = t
        return t
    }
}

/// Full-frame dust / scratch textures, stretched over the image and flipped by seed.
enum EffectTextures {
    private static var cache: [String: CIImage] = [:]
    private static let lock = NSLock()

    private static func texture(_ name: String) -> CIImage? {
        lock.lock(); defer { lock.unlock() }
        if let t = cache[name] { return t }
        guard let url = Bundle.main.url(forResource: name, withExtension: "png", subdirectory: "Effects")
                ?? Bundle.main.url(forResource: name, withExtension: "png"),
              let img = CIImage(contentsOf: url, options: [.colorSpace: NSNull()]) else { return nil }
        let t = img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
        cache[name] = t
        return t
    }

    static func fit(_ name: String, to extent: CGRect, seed: Int) -> CIImage? {
        guard let t = texture(name) else { return nil }
        let w = t.extent.width, h = t.extent.height
        let fx: CGFloat = (abs(seed) % 2 == 0) ? 1 : -1
        let fy: CGFloat = ((abs(seed) / 2) % 2 == 0) ? 1 : -1
        var tr = CGAffineTransform(translationX: -w / 2, y: -h / 2)
        tr = tr.concatenating(CGAffineTransform(scaleX: fx * extent.width / w, y: fy * extent.height / h))
        tr = tr.concatenating(CGAffineTransform(translationX: extent.midX, y: extent.midY))
        return t.transformed(by: tr).cropped(to: extent)
    }
}

/// Editor adjustments applied in gamma space after the look.
enum EditorTools {
    static func apply(_ input: CIImage, _ s: FilmSettings, unit: CGFloat) -> CIImage {
        var img = input
        let e = input.extent

        if abs(s.highlights) > 0.001 || abs(s.shadows) > 0.001 {
            let f = CIFilter.highlightShadowAdjust()
            f.inputImage = img
            f.highlightAmount = Float(1 + min(s.highlights, 0))     // 1 = unchanged, 0 = full recovery
            f.shadowAmount = Float(s.shadows)
            f.radius = Float(10 * unit)
            img = f.outputImage ?? img
            if s.highlights > 0.001 {   // brighten highlights through the curve
                img = curve(img, [0, 0, 0, s.highlights * 0.08, s.highlights * 0.06])
            }
        }

        if s.curve.contains(where: { abs($0) > 0.001 }) { img = curve(img, s.curve) }

        if s.hsl.contains(where: { abs($0) > 0.001 }), let k = FilmKernels.hsl {
            // hsl layout: colour i → hue at i*3, sat at i*3+1, lum at i*3+2
            func band(_ off: Int, _ from: Int) -> CIVector {
                CIVector(x: s.hsl[(from) * 3 + off], y: s.hsl[(from + 1) * 3 + off],
                         z: s.hsl[(from + 2) * 3 + off], w: s.hsl[(from + 3) * 3 + off])
            }
            img = k.apply(extent: e, arguments: [img, band(0, 0), band(0, 4), band(1, 0), band(1, 4),
                                                 band(2, 0), band(2, 4)]) ?? img
        }

        if (s.splitShadowSat > 0.001 || s.splitHighSat > 0.001), let k = FilmKernels.split {
            let st = tint(hue: s.splitShadowHue, amount: s.splitShadowSat * 0.12)
            let ht = tint(hue: s.splitHighHue, amount: s.splitHighSat * 0.12)
            img = k.apply(extent: e, arguments: [img, st, ht, Float(s.splitBalance)]) ?? img
        }

        if abs(s.clarity) > 0.001 {
            let f = CIFilter.unsharpMask()
            f.inputImage = img.clampedToExtent()
            f.radius = Float(24 * unit)
            f.intensity = Float(s.clarity * 0.6)
            img = (f.outputImage ?? img).cropped(to: e)
        }
        if s.sharpen > 0.001 {
            let f = CIFilter.sharpenLuminance()
            f.inputImage = img.clampedToExtent()
            f.sharpness = Float(s.sharpen * 0.8)
            f.radius = Float(1.5 * unit)
            img = (f.outputImage ?? img).cropped(to: e)
        }
        return img
    }

    /// 5-point tone curve; offsets are added to the identity at 0, .25, .5, .75, 1.
    static func curve(_ img: CIImage, _ o: [Double]) -> CIImage {
        let f = CIFilter.toneCurve()
        f.inputImage = img
        let xs: [CGFloat] = [0, 0.25, 0.5, 0.75, 1]
        let pts = (0..<5).map { CGPoint(x: xs[$0], y: min(max(xs[$0] + CGFloat(o[$0]), 0), 1)) }
        f.point0 = pts[0]; f.point1 = pts[1]; f.point2 = pts[2]; f.point3 = pts[3]; f.point4 = pts[4]
        return f.outputImage ?? img
    }

    /// Additive tint for split toning, centred so it shifts colour without brightening much.
    static func tint(hue: Double, amount: Double) -> CIVector {
        let c = UIColor(hue: CGFloat(hue), saturation: 1, brightness: 1, alpha: 1)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        c.getRed(&r, green: &g, blue: &b, alpha: &a)
        let m = (r + g + b) / 3
        let k = CGFloat(amount)
        return CIVector(x: (r - m) * k, y: (g - m) * k, z: (b - m) * k)
    }
}
