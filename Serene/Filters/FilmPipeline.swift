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

    private static func multiply(_ a: CIImage, _ b: CIImage) -> CIImage {
        let f = CIFilter.multiplyCompositing()
        f.inputImage = a
        f.backgroundImage = b
        return f.outputImage ?? a
    }

    private static func add(_ a: CIImage, _ b: CIImage) -> CIImage {
        let f = CIFilter.additionCompositing()
        f.inputImage = a
        f.backgroundImage = b
        return f.outputImage ?? b
    }

    private static func clamp01(_ image: CIImage) -> CIImage {
        let f = CIFilter.colorClamp()
        f.inputImage = image
        f.minComponents = CIVector(x: 0, y: 0, z: 0, w: 0)
        f.maxComponents = CIVector(x: 1, y: 1, z: 1, w: 1)
        return f.outputImage ?? image
    }

    /// mask = smoothstep-ish((L - 0.8) / 0.2)²; glow = blur(mask) tinted red-orange,
    /// kept off the highlight itself, then screen-blended.
    private static func halation(_ img: CIImage, amount: CGFloat, unit: CGFloat, extent: CGRect) -> CIImage {
        let m = clamp01(luma(img, scale: 5, bias: -4))
        let mask = multiply(m, m)
        let small = mask.clampedToExtent().applyingGaussianBlur(sigma: Double(6 * unit)).cropped(to: extent)
        let large = mask.clampedToExtent().applyingGaussianBlur(sigma: Double(22 * unit)).cropped(to: extent)
        let k = amount * 0.9
        let glowSmall = matrix(small, r: (0.6 * k, 0, 0), g: (0, 0.6 * 0.32 * k, 0), b: (0, 0, 0.6 * 0.10 * k), bias: (0, 0, 0))
        let glowLarge = matrix(large, r: (0.4 * k, 0, 0), g: (0, 0.4 * 0.32 * k, 0), b: (0, 0, 0.4 * 0.10 * k), bias: (0, 0, 0))
        let inverse = matrix(mask, r: (-1, 0, 0), g: (0, -1, 0), b: (0, 0, -1), bias: (1, 1, 1))
        let glow = clamp01(multiply(add(glowSmall, glowLarge), inverse))
        let screen = CIFilter.screenBlendMode()
        screen.inputImage = glow
        screen.backgroundImage = img
        return screen.outputImage?.cropped(to: extent) ?? img
    }

    /// Adds luminance-weighted grain: delta = z · amount · w(L), w = 0.15 + 0.85·4L(1−L).
    /// Additive (not soft light) so overall brightness never shifts.
    private static func grain(_ img: CIImage, settings s: FilmSettings, unit: CGFloat, seed: CGFloat, extent: CGRect) -> CIImage {
        guard let tex = GrainTextures.texture(s.grainType) else { return img }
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

        // Texture stores grain as 0.5 ± 0.157 (1 std). Mix mono (G) with colour (RGB) grain,
        // normalise to unit std and scale by amount.
        let c = CGFloat(min(max(s.grainColor, 0), 1))
        let k = CGFloat(s.grain) * 0.085 / 0.157
        let delta = matrix(placed,
                           r: (c * k, (1 - c) * k, 0),
                           g: (0, k, 0),
                           b: (0, (1 - c) * k, c * k),
                           bias: (-0.5 * k, -0.5 * k, -0.5 * k))
        // w(L) = 0.15 + 3.4 L − 3.4 L²
        let L = luma(img)
        let poly = CIFilter.colorPolynomial()
        poly.inputImage = L
        let coeffs = CIVector(x: 0.15, y: 3.4, z: -3.4, w: 0)
        poly.redCoefficients = coeffs
        poly.greenCoefficients = coeffs
        poly.blueCoefficients = coeffs
        poly.alphaCoefficients = CIVector(x: 1, y: 0, z: 0, w: 0)
        guard let w = poly.outputImage else { return img }
        return add(multiply(delta, w), img).cropped(to: extent)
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
