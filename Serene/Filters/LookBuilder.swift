import CoreImage
import Foundation

/// Turns a look + slider values into a new look of your own:
/// colour (exposure, temperature, base look, contrast, saturation, curve, HSL, split toning) is baked into
/// a 33³ .cube; texture (grain, halation, bloom, fade, vignette, …) is kept as the new look's defaults.
enum LookBuilder {
    static let size = 33

    static func save(name rawName: String, base: FilmLook, settings: FilmSettings) -> FilmLook? {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-")
        guard !name.isEmpty, let cube = bakeCube(base: base, settings: settings) else { return nil }

        let lib = LookLibrary.shared
        var file = name, n = 2
        while FileManager.default.fileExists(atPath: lib.folder.appendingPathComponent(file + ".cube").path) {
            file = "\(name) \(n)"; n += 1
        }
        let url = lib.folder.appendingPathComponent(file + ".cube")
        do {
            try cube.write(to: url, atomically: true, encoding: .utf8)
            let defaults = textureOnly(settings)
            try JSONEncoder().encode(defaults).write(to: LookLibrary.sidecarURL(for: url))
        } catch { return nil }
        lib.reload()
        return lib.find("user:" + url.lastPathComponent)
    }

    /// Colour parts that go into the LUT.
    private static func colourOnly(_ s: FilmSettings) -> FilmSettings {
        var c = FilmSettings()
        c.intensity = s.intensity
        c.exposure = s.exposure
        c.temperature = s.temperature
        c.contrast = s.contrast
        c.saturation = s.saturation
        c.curve = s.curve
        c.hsl = s.hsl
        c.splitShadowHue = s.splitShadowHue; c.splitShadowSat = s.splitShadowSat
        c.splitHighHue = s.splitHighHue; c.splitHighSat = s.splitHighSat
        c.splitBalance = s.splitBalance
        // nothing spatial or textural
        c.grain = 0; c.vignette = 0; c.fade = 0; c.halation = 0; c.bloom = 0
        c.lightLeak = 0; c.filmBurn = 0; c.dust = 0; c.scratches = 0
        c.highlights = 0; c.shadows = 0; c.clarity = 0; c.sharpen = 0; c.portraitBlur = 0
        return c
    }

    /// What stays adjustable on top of the new LUT.
    private static func textureOnly(_ s: FilmSettings) -> FilmSettings {
        var t = s
        t.intensity = 1
        t.exposure = 0; t.temperature = 0; t.contrast = 0; t.saturation = 0
        t.curve = FilmSettings().curve
        t.hsl = FilmSettings().hsl
        t.splitShadowSat = 0; t.splitHighSat = 0; t.splitBalance = 0
        t.portraitBlur = 0
        return t
    }

    static func bakeCube(base: FilmLook, settings: FilmSettings) -> String? {
        let n = size
        let w = n * n, h = n
        // Identity lattice: x = r + g*n, y = b (sRGB-encoded values).
        var px = [Float](repeating: 1, count: w * h * 4)
        for b in 0..<n { for g in 0..<n { for r in 0..<n {
            let i = (b * w + g * n + r) * 4
            px[i] = Float(r) / Float(n - 1)
            px[i + 1] = Float(g) / Float(n - 1)
            px[i + 2] = Float(b) / Float(n - 1)
        } } }
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let data = px.withUnsafeBufferPointer { Data(buffer: $0) }
        let input = CIImage(bitmapData: data, bytesPerRow: w * 16, size: CGSize(width: w, height: h),
                            format: .RGBAf, colorSpace: srgb)
        let out = FilmPipeline.apply(input, look: base, settings: colourOnly(settings))

        let ctx = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!])
        var result = [Float](repeating: 0, count: w * h * 4)
        result.withUnsafeMutableBytes { buf in
            ctx.render(out, toBitmap: buf.baseAddress!, rowBytes: w * 16,
                       bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .RGBAf, colorSpace: srgb)
        }
        var text = "TITLE \"Serene custom look\"\nLUT_3D_SIZE \(n)\n"
        text.reserveCapacity(n * n * n * 26)
        for b in 0..<n { for g in 0..<n { for r in 0..<n {
            let i = (b * w + g * n + r) * 4
            func c(_ v: Float) -> String { String(format: "%.6f", min(max(v, 0), 1)) }
            text += "\(c(result[i])) \(c(result[i + 1])) \(c(result[i + 2]))\n"
        } } }
        return text
    }
}
