import CoreImage
import CoreImage.CIFilterBuiltins

/// Turns a clean camera image into the film look. Used for both the live
/// preview and the full-resolution photo so what you see is what you get.
/// Effects that depend on size (grain, halation blur) scale with the image,
/// so a 1.5K preview and a 12MP photo look alike.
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
        if let name = look.lutName, s.intensity > 0.001, let lut = LUTStore.shared.lut(named: name) {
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

        // 3. Halation: red-orange glow bleeding out of bright highlights
        if s.halation > 0.001 {
            let k = CGFloat(4.0)
            let t: CGFloat = 0.72
            let m = CIFilter.colorMatrix()
            m.inputImage = img
            m.rVector = CIVector(x: 0.2126 * k, y: 0.7152 * k, z: 0.0722 * k, w: 0)
            m.gVector = CIVector(x: 0.2126 * k * 0.3, y: 0.7152 * k * 0.3, z: 0.0722 * k * 0.3, w: 0)
            m.bVector = CIVector(x: 0.2126 * k * 0.1, y: 0.7152 * k * 0.1, z: 0.0722 * k * 0.1, w: 0)
            m.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
            m.biasVector = CIVector(x: -t * k, y: -t * k * 0.3, z: -t * k * 0.1, w: 0)
            if let glowSrc = m.outputImage {
                let clamp = CIFilter.colorClamp()
                clamp.inputImage = glowSrc
                clamp.minComponents = CIVector(x: 0, y: 0, z: 0, w: 1)
                clamp.maxComponents = CIVector(x: 1, y: 1, z: 1, w: 1)
                let blur = CIFilter.gaussianBlur()
                blur.inputImage = clamp.outputImage?.clampedToExtent()
                blur.radius = Float(14 * unit)
                if let glow = blur.outputImage?.cropped(to: extent) {
                    let scale = CIFilter.colorMatrix()
                    let g = CGFloat(s.halation) * 0.6
                    scale.inputImage = glow
                    scale.rVector = CIVector(x: g, y: 0, z: 0, w: 0)
                    scale.gVector = CIVector(x: 0, y: g, z: 0, w: 0)
                    scale.bVector = CIVector(x: 0, y: 0, z: g, w: 0)
                    scale.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
                    let add = CIFilter.additionCompositing()
                    add.inputImage = scale.outputImage
                    add.backgroundImage = img
                    img = add.outputImage?.cropped(to: extent) ?? img
                }
            }
        }

        // 4. Light leak from the top-right corner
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

        // --- From here on, work in perceptual (sRGB gamma) space, so tone and
        // grain behave like they do in an editor instead of exploding in shadows.
        let toGamma = CIFilter.linearToSRGBToneCurve()
        toGamma.inputImage = img
        img = toGamma.outputImage ?? img

        // 5. Contrast / saturation
        if abs(s.contrast) > 0.001 || abs(s.saturation) > 0.001 {
            let f = CIFilter.colorControls()
            f.inputImage = img
            f.contrast = Float(1 + s.contrast * 0.5)
            f.saturation = Float(1 + s.saturation)
            f.brightness = 0
            img = f.outputImage ?? img
        }

        // 6. Fade (lifted blacks)
        if s.fade > 0.001 {
            let a = CGFloat(s.fade) * 0.14
            let f = CIFilter.colorMatrix()
            f.inputImage = img
            f.rVector = CIVector(x: 1 - a, y: 0, z: 0, w: 0)
            f.gVector = CIVector(x: 0, y: 1 - a, z: 0, w: 0)
            f.bVector = CIVector(x: 0, y: 0, z: 1 - a, w: 0)
            f.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
            f.biasVector = CIVector(x: a, y: a, z: a * 0.92, w: 0)
            img = f.outputImage ?? img
        }

        // 7. Vignette
        if s.vignette > 0.001 {
            let f = CIFilter.vignette()
            f.inputImage = img
            f.intensity = Float(s.vignette)
            f.radius = 1.8
            img = f.outputImage ?? img
        }

        // 8. Film grain. Generated at the image's own pixel size (never upscaled, so it
        // stays crisp), as two octaves: fine grain + a faint coarser layer for an organic
        // texture. Each octave is normalised to a known strength, then soft-light blended
        // in gamma space so it sits in the midtones like real film.
        if s.grain > 0.001 {
            let amp = CGFloat(s.grain) * 0.14
            let fineSigma = max(0.7, 0.6 * unit)
            let coarseSigma = max(1.6, 1.8 * unit)
            if let fine = grainOctave(sigma: fineSigma, weight: amp * 0.95, mid: 0.5,
                                      seed: grainSeed, extent: extent),
               let coarse = grainOctave(sigma: coarseSigma, weight: amp * 0.22, mid: 0,
                                        seed: grainSeed + 7919, extent: extent) {
                let sum = CIFilter.additionCompositing()
                sum.inputImage = coarse
                sum.backgroundImage = fine
                if let layer = sum.outputImage?.cropped(to: extent) {
                    let blend = CIFilter.softLightBlendMode()
                    blend.inputImage = layer
                    blend.backgroundImage = img
                    img = blend.outputImage ?? img
                }
            }
        }

        let toLinear = CIFilter.sRGBToneCurveToLinear()
        toLinear.inputImage = img
        img = toLinear.outputImage ?? img

        return img.cropped(to: extent)
    }

    /// Monochrome blurred noise centred on `mid` with standard deviation `weight`.
    private static func grainOctave(sigma: CGFloat, weight: CGFloat, mid: CGFloat,
                                    seed: CGFloat, extent: CGRect) -> CIImage? {
        guard let noise = CIFilter.randomGenerator().outputImage else { return nil }
        let mono = CIFilter.colorMatrix()
        mono.inputImage = noise.transformed(by: CGAffineTransform(translationX: seed * 13, y: seed * 7))
        mono.rVector = CIVector(x: 0, y: 1, z: 0, w: 0)
        mono.gVector = CIVector(x: 0, y: 1, z: 0, w: 0)
        mono.bVector = CIVector(x: 0, y: 1, z: 0, w: 0)
        mono.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        guard let m = mono.outputImage else { return nil }
        let blurred = m.applyingGaussianBlur(sigma: Double(sigma))
            .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
            .cropped(to: extent)
        // Blurred uniform noise has std ≈ 0.0814 / sigma (sigma ≥ 0.7).
        let gain = weight / (0.0814 / sigma)
        let out = CIFilter.colorMatrix()
        out.inputImage = blurred
        out.rVector = CIVector(x: gain, y: 0, z: 0, w: 0)
        out.gVector = CIVector(x: 0, y: gain, z: 0, w: 0)
        out.bVector = CIVector(x: 0, y: 0, z: gain, w: 0)
        out.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        let bias = mid - 0.5 * gain
        out.biasVector = CIVector(x: bias, y: bias, z: bias, w: 0)
        return out.outputImage
    }
}
