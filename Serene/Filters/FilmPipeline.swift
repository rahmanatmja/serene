import CoreImage
import CoreImage.CIFilterBuiltins

/// Turns a clean camera image into the film look. Used for the live preview,
/// video frames and full-resolution photos, so what you see is what you get.
/// Size-dependent effects (grain, halation, blur) scale with the image, so a
/// 1.5K preview and a 12MP photo look alike.
enum FilmPipeline {
    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    static func apply(_ input: CIImage, look: FilmLook, settings s: FilmSettings, grainSeed: CGFloat = 0) -> CIImage {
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

        // 3. Light leak from the top-right corner
        if s.lightLeak > 0.001 {
            let grad = CIFilter.radialGradient()
            grad.center = CGPoint(x: extent.maxX, y: extent.minY + extent.height * 0.82)
            grad.radius0 = 0
            grad.radius1 = Float(max(extent.width, extent.height) * 0.75)
            grad.color0 = CIColor(red: 1.0, green: 0.42, blue: 0.12, alpha: CGFloat(s.lightLeak))
            grad.color1 = CIColor(red: 1.0, green: 0.2, blue: 0.1, alpha: 0)
            if let leak = grad.outputImage?.cropped(to: extent) {
                let screen = CIFilter.screenBlendMode()
                screen.inputImage = leak
                screen.backgroundImage = img
                img = screen.outputImage ?? img
            }
        }

        // --- From here on, work in perceptual (sRGB gamma) space, so tone,
        // halation and grain behave like they do in an editor.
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

        // 5. Fade (lifted blacks)
        if s.fade > 0.001 {
            let a = CGFloat(s.fade) * 0.14
            img = matrix(img, r: (1 - a, 0, 0), g: (0, 1 - a, 0), b: (0, 0, 1 - a), bias: (a, a, a * 0.92))
        }

        // 6. Halation: red-orange glow around (not on) the brightest highlights.
        if s.halation > 0.001 {
            img = halation(img, amount: CGFloat(s.halation), unit: unit, extent: extent)
        }

        // 7. Vignette
        if s.vignette > 0.001 {
            let f = CIFilter.vignette()
            f.inputImage = img
            f.intensity = Float(s.vignette)
            f.radius = 1.8
            img = f.outputImage ?? img
        }

        // 8. Film grain from pre-rendered film-grain textures.
        if s.grain > 0.001 {
            img = grain(img, settings: s, unit: unit, seed: grainSeed, extent: extent)
        }

        let toLinear = CIFilter.sRGBToneCurveToLinear()
        toLinear.inputImage = img
        img = toLinear.outputImage ?? img

        return img.cropped(to: extent)
    }

    // MARK: - Helpers

    private static func matrix(_ image: CIImage,
                               r: (CGFloat, CGFloat, CGFloat), g: (CGFloat, CGFloat, CGFloat),
                               b: (CGFloat, CGFloat, CGFloat), bias: (CGFloat, CGFloat, CGFloat)) -> CIImage {
        let f = CIFilter.colorMatrix()
        f.inputImage = image
        f.rVector = CIVector(x: r.0, y: r.1, z: r.2, w: 0)
        f.gVector = CIVector(x: g.0, y: g.1, z: g.2, w: 0)
        f.bVector = CIVector(x: b.0, y: b.1, z: b.2, w: 0)
        f.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        f.biasVector = CIVector(x: bias.0, y: bias.1, z: bias.2, w: 0)
        return f.outputImage ?? image
    }

    private static func luma(_ image: CIImage, scale k: CGFloat = 1, bias c: CGFloat = 0) -> CIImage {
        let lr = 0.2126 * k, lg = 0.7152 * k, lb = 0.0722 * k
        return matrix(image, r: (lr, lg, lb), g: (lr, lg, lb), b: (lr, lg, lb), bias: (c, c, c))
    }

    /// Halation via kernels: highlight mask → two blurs → tinted screen glow.
    private static func halation(_ img: CIImage, amount: CGFloat, unit: CGFloat, extent: CGRect) -> CIImage {
        guard let maskK = FilmKernels.highlightMask, let halK = FilmKernels.halation,
              let mask = maskK.apply(extent: extent, arguments: [img]) else { return img }
        let small = mask.clampedToExtent().applyingGaussianBlur(sigma: Double(6 * unit)).cropped(to: extent)
        let large = mask.clampedToExtent().applyingGaussianBlur(sigma: Double(22 * unit)).cropped(to: extent)
        return halK.apply(extent: extent, arguments: [img, mask, small, large, Float(amount * 0.9)]) ?? img
    }

    /// Grain via kernel from tiled film-grain textures (luminance-weighted, additive).
    private static func grain(_ img: CIImage, settings s: FilmSettings, unit: CGFloat, seed: CGFloat, extent: CGRect) -> CIImage {
        guard let kernel = FilmKernels.grain, let tex = GrainTextures.texture(s.grainType) else { return img }
        let scale = max(0.35, unit * CGFloat(s.grainSize))
        let tile = CIFilter.affineTile()
        tile.inputImage = tex
        tile.transform = CGAffineTransform(scaleX: scale, y: scale)
        guard let tiled = tile.outputImage else { return img }
        let period = 1024 * scale
        let ox = (seed * 37).truncatingRemainder(dividingBy: period)
        let oy = (seed * 61).truncatingRemainder(dividingBy: period)
        let placed = tiled.transformed(by: CGAffineTransform(translationX: extent.minX - ox, y: extent.minY - oy))
            .cropped(to: extent)
        // Texture std is 0.157 around 0.5 → amount 1 gives ±0.085 per std in midtones.
        let amount = Float(s.grain * 0.085 / 0.157)
        let colorMix = Float(min(max(s.grainColor, 0), 1))
        return kernel.apply(extent: extent, arguments: [img, placed, amount, colorMix]) ?? img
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

    static let grain = load("serene_grain")
    static let halation = load("serene_halation")
    static let highlightMask = load("serene_highlight_mask")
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
