import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO

/// A single bright disc in a dark picture. Works on small luminance bitmaps, top row first.
enum MoonFinder {
    struct Spot { var x: Double, y: Double, radius: Double, level: Float, around: Float, cut: Bool }

    /// `keep`: how bright a point must be, compared with the brightest one, to belong to the disc.
    static func find(_ lum: [Float], _ w: Int, _ h: Int, keep: Float = 0.45) -> Spot? {
        guard w > 4, h > 4, lum.count >= w * h else { return nil }
        var peak: Float = 0, at = 0
        // 2 × 2 mean, so a hot pixel isn't the moon.
        for y in 0..<(h - 1) {
            for x in 0..<(w - 1) {
                let i = y * w + x
                let v = (lum[i] + lum[i + 1] + lum[i + w] + lum[i + w + 1]) / 4
                if v > peak { peak = v; at = i }
            }
        }
        guard peak > 0 else { return nil }
        let limit = peak * keep
        var seen = [Bool](repeating: false, count: w * h)
        var stack = [at], inside: [Float] = []
        var sx = 0.0, sy = 0.0, cut = false
        seen[at] = true
        while let i = stack.popLast() {
            guard lum[i] >= limit else { continue }
            let x = i % w, y = i / w
            sx += Double(x); sy += Double(y)
            inside.append(lum[i])
            if x == 0 || y == 0 || x == w - 1 || y == h - 1 { cut = true }
            if x > 0, !seen[i - 1] { seen[i - 1] = true; stack.append(i - 1) }
            if x < w - 1, !seen[i + 1] { seen[i + 1] = true; stack.append(i + 1) }
            if y > 0, !seen[i - w] { seen[i - w] = true; stack.append(i - w) }
            if y < h - 1, !seen[i + w] { seen[i + w] = true; stack.append(i + w) }
        }
        guard inside.count >= 6 else { return nil }
        let n = Double(inside.count)
        inside.sort()
        var rest: [Float] = []
        for i in stride(from: 0, to: w * h, by: 7) { rest.append(lum[i]) }
        rest.sort()
        return Spot(x: sx / n, y: sy / n, radius: (n / .pi).squareRoot(),
                    level: inside[Int(n * 0.8)], around: rest[rest.count / 2], cut: cut)
    }
}

/// Turns a series of short exposures of the moon into one clean picture: every frame is lined up to a fraction
/// of a pixel, the sharp ones are averaged on a finer grid, then sharpened. Nothing is drawn in.
final class MoonStack {
    private struct Frame {
        let r: [Float], g: [Float], b: [Float], lum: [Float]
        let cx: Double, cy: Double
        let sharp: Float
    }

    private let context = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
                                              .workingFormat: CIFormat.RGBAf, .cacheIntermediates: false])
    private let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    private let portrait: Bool
    private var frames: [Frame] = []
    private var side = 0
    private var radius = 0.0
    /// The first usable frame: whole picture and where the moon is in it (top-left origin).
    private var whole: CIImage?
    private var place = CGPoint.zero
    private var clouds: (image: CIImage, x: Double, y: Double)?

    private var spare: (Data, Bool)?
    private var allowBurnt = false

    var count: Int { frames.count }

    /// Everything was burnt out: better one of those than nothing.
    func useSpareIfNeeded() {
        guard frames.isEmpty, let s = spare else { return }
        allowBurnt = true
        side = 0
        add(s.0, raw: s.1)
    }

    /// A big part of the disc sits exactly at the top.
    private static func burnt(_ l: [Float], _ n: Int, _ c: (Double, Double), _ radius: Double) -> Bool {
        let r = radius * 0.85
        var v: [Float] = []
        for y in 0..<n { for x in 0..<n where hypot(Double(x) - c.0, Double(y) - c.1) < r { v.append(l[y * n + x]) } }
        guard let top = v.max(), top > 0.55 else { return false }
        return Double(v.filter { $0 > top * 0.985 }.count) > Double(v.count) * 0.12
    }

    init(portrait: Bool) { self.portrait = portrait }

    // MARK: Frames in
    private func open(_ data: Data, raw: Bool) -> CIImage? {
        guard raw else { return CIImage(data: data, options: [.applyOrientationProperty: true]).map(RecipeRenderer.normalized) }
        guard let f = CIRAWFilter(imageData: data, identifierHint: nil) else { return nil }
        // Straight from the sensor: the phone's own sharpening is what draws dark rings around the moon.
        f.boostAmount = 0
        f.sharpnessAmount = 0
        f.luminanceNoiseReductionAmount = 0
        f.localToneMapAmount = 0
        f.orientation = .up
        guard var img = f.outputImage else { return nil }
        if let src = CGImageSourceCreateWithData(data as CFData, nil),
           let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
           let o = (p[kCGImagePropertyOrientation] as? UInt32).flatMap(CGImagePropertyOrientation.init(rawValue:)) {
            img = img.oriented(o)
        }
        if (img.extent.height > img.extent.width) != portrait { img = img.oriented(.right) }
        return RecipeRenderer.normalized(img)
    }

    /// RGBA floats, top row first. `x`, `y`: top-left corner.
    private func pixels(_ img: CIImage, x: Int, y: Int, w: Int, h: Int) -> [Float] {
        var out = [Float](repeating: 0, count: w * h * 4)
        out.withUnsafeMutableBytes {
            context.render(img, toBitmap: $0.baseAddress!, rowBytes: w * 16,
                           bounds: CGRect(x: x, y: Int(img.extent.height) - y - h, width: w, height: h),
                           format: .RGBAf, colorSpace: linear)
        }
        return out
    }

    private static func luminance(_ p: [Float]) -> [Float] {
        var l = [Float](repeating: 0, count: p.count / 4)
        for i in 0..<l.count { l[i] = max(0.25 * p[i * 4] + 0.5 * p[i * 4 + 1] + 0.25 * p[i * 4 + 2], 0) }
        return l
    }

    /// Where the moon is in the whole picture.
    private func locate(_ img: CIImage) -> MoonFinder.Spot? {
        let k = 640 / max(img.extent.width, img.extent.height)
        let small = RecipeRenderer.normalized(img.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: k, kCIInputAspectRatioKey: 1]))
        let w = Int(small.extent.width), h = Int(small.extent.height)
        guard w > 16, h > 16 else { return nil }
        guard var s = MoonFinder.find(Self.luminance(pixels(small, x: 0, y: 0, w: w, h: h)), w, h, keep: 0.35),
              !s.cut, s.radius < Double(min(w, h)) * 0.42, s.around < s.level * 0.4 else { return nil }
        s.x = (s.x + 0.5) / Double(k); s.y = (s.y + 0.5) / Double(k); s.radius /= Double(k)
        return s
    }

    @discardableResult
    func add(_ data: Data, raw: Bool) -> Bool {
        autoreleasepool {
            guard let img = open(data, raw: raw), let s = locate(img) else { return false }
            if side == 0 {
                radius = s.radius
                side = min(max(Int(s.radius * 4) & ~1, 96), 1000)
            }
            let ox = Int(s.x) - side / 2, oy = Int(s.y) - side / 2
            let p = pixels(img.clampedToExtent().cropped(to: img.extent.insetBy(dx: -CGFloat(side), dy: -CGFloat(side))),
                           offsetFrom: img, x: ox, y: oy, size: side)
            let lum = Self.luminance(p)
            guard let c = Self.centre(lum, side) else { return false }
            // Burnt out: nothing to gain from it, unless all are.
            if Self.burnt(lum, side, c, radius) {
                if spare == nil { spare = (data, raw) }
                if !allowBurnt { return false }
            }
            let n = side * side
            var r = [Float](repeating: 0, count: n), g = r, b = r
            for i in 0..<n { r[i] = p[i * 4]; g[i] = p[i * 4 + 1]; b[i] = p[i * 4 + 2] }
            frames.append(Frame(r: r, g: g, b: b, lum: lum, cx: c.0, cy: c.1, sharp: Self.sharpness(lum, side, c, radius)))
            if whole == nil {
                whole = img
                place = CGPoint(x: Double(ox) + c.0 + 0.5, y: Double(oy) + c.1 + 0.5)
            }
            return true
        }
    }

    private func pixels(_ wide: CIImage, offsetFrom img: CIImage, x: Int, y: Int, size: Int) -> [Float] {
        var out = [Float](repeating: 0, count: size * size * 4)
        out.withUnsafeMutableBytes {
            context.render(wide, toBitmap: $0.baseAddress!, rowBytes: size * 16,
                           bounds: CGRect(x: x, y: Int(img.extent.height) - y - size, width: size, height: size),
                           format: .RGBAf, colorSpace: linear)
        }
        return out
    }

    /// A longer exposure in which the clouds show (the moon itself is blown out there).
    func addClouds(_ data: Data) {
        guard let img = open(data, raw: false), let s = locate(img) else { return }
        clouds = (img, s.x, s.y)
    }

    // MARK: Lining up
    private static func centre(_ l: [Float], _ n: Int) -> (Double, Double)? {
        guard let s = MoonFinder.find(l, n, n, keep: 0.3) else { return nil }
        return (s.x, s.y)
    }

    private static func sharpness(_ l: [Float], _ n: Int, _ c: (Double, Double), _ radius: Double) -> Float {
        let soft = blur(l, n, 0.8)
        var e: Float = 0, total: Float = 0
        let r = radius * 0.85
        for y in 1..<(n - 1) {
            for x in 1..<(n - 1) where hypot(Double(x) - c.0, Double(y) - c.1) < r {
                let i = y * n + x
                let gx = soft[i + 1] - soft[i - 1], gy = soft[i + n] - soft[i - n]
                e += gx * gx + gy * gy
                total += soft[i] * soft[i]
            }
        }
        return total > 0 ? e / total : 0
    }

    static func blur(_ a: [Float], _ n: Int, _ sigma: Float) -> [Float] {
        let r = max(Int((sigma * 3).rounded(.up)), 1)
        var k = (-r...r).map { exp(-Float($0 * $0) / (2 * sigma * sigma)) }
        let sum = k.reduce(0, +)
        k = k.map { $0 / sum }
        var t = [Float](repeating: 0, count: a.count), out = t
        a.withUnsafeBufferPointer { a in
            t.withUnsafeMutableBufferPointer { t in
                for y in 0..<n {
                    for x in 0..<n {
                        var v: Float = 0
                        for j in -r...r { v += k[j + r] * a[y * n + min(max(x + j, 0), n - 1)] }
                        t[y * n + x] = v
                    }
                }
            }
        }
        t.withUnsafeBufferPointer { t in
            out.withUnsafeMutableBufferPointer { out in
                for y in 0..<n {
                    for x in 0..<n {
                        var v: Float = 0
                        for j in -r...r { v += k[j + r] * t[min(max(y + j, 0), n - 1) * n + x] }
                        out[y * n + x] = v
                    }
                }
            }
        }
        return out
    }

    /// Bicubic sample (Catmull-Rom).
    @inline(__always)
    private static func sample(_ a: UnsafeBufferPointer<Float>, _ n: Int, _ x: Double, _ y: Double) -> Float {
        let x0 = Int(x.rounded(.down)), y0 = Int(y.rounded(.down))
        let fx = Float(x - Double(x0)), fy = Float(y - Double(y0))
        @inline(__always) func w(_ t: Float) -> (Float, Float, Float, Float) {
            let t2 = t * t, t3 = t2 * t
            return (0.5 * (-t3 + 2 * t2 - t), 0.5 * (3 * t3 - 5 * t2 + 2), 0.5 * (-3 * t3 + 4 * t2 + t), 0.5 * (t3 - t2))
        }
        let wx = w(fx), wy = w(fy)
        let xa = min(max(x0 - 1, 0), n - 1), xb = min(max(x0, 0), n - 1), xc = min(max(x0 + 1, 0), n - 1), xd = min(max(x0 + 2, 0), n - 1)
        @inline(__always) func row(_ yy: Int) -> Float {
            let o = min(max(yy, 0), n - 1) * n
            return a[o + xa] * wx.0 + a[o + xb] * wx.1 + a[o + xc] * wx.2 + a[o + xd] * wx.3
        }
        return row(y0 - 1) * wy.0 + row(y0) * wy.1 + row(y0 + 1) * wy.2 + row(y0 + 2) * wy.3
    }

    private struct Shift { var x: Double, y: Double, turn: Double, gain: Float, error: Double }

    /// Shift, turn and brightness that lay `f` on `ref` (Gauss-Newton).
    private func align(_ ref: [Float], _ rc: (Double, Double), _ f: [Float], _ fc: (Double, Double)) -> Shift {
        let n = side, reach = radius * 1.15, step = max(Int(radius / 60), 1)
        var s = Shift(x: fc.0 - rc.0, y: fc.1 - rc.1, turn: 0, gain: 1, error: 1)
        ref.withUnsafeBufferPointer { g in
            f.withUnsafeBufferPointer { h in
                for _ in 0..<12 {
                    let c = cos(s.turn), sn = sin(s.turn)
                    var a = 0.0, b = 0.0, gg = 0.0
                    for y in stride(from: 0, to: n, by: step) {
                        for x in stride(from: 0, to: n, by: step) {
                            let u = Double(x) - rc.0, v = Double(y) - rc.1
                            guard u * u + v * v < reach * reach else { continue }
                            let i = Double(Self.sample(h, n, c * u - sn * v + rc.0 + s.x, sn * u + c * v + rc.1 + s.y)), r = Double(g[y * n + x])
                            a += i * r; b += i * i; gg += r * r
                        }
                    }
                    guard b > 0 else { return }
                    let gain = a / b
                    s.gain = Float(gain)
                    s.error = gg > 0 ? max(gg - gain * a, 0) / gg : 1
                    var m = [Double](repeating: 0, count: 9), e = [0.0, 0.0, 0.0]
                    for y in stride(from: 0, to: n, by: step) {
                        for x in stride(from: 0, to: n, by: step) {
                            let u = Double(x) - rc.0, v = Double(y) - rc.1
                            guard u * u + v * v < reach * reach else { continue }
                            let px = c * u - sn * v + rc.0 + s.x, py = sn * u + c * v + rc.1 + s.y
                            let gx = Double(Self.sample(h, n, px + 0.5, py) - Self.sample(h, n, px - 0.5, py)) * gain
                            let gy = Double(Self.sample(h, n, px, py + 0.5) - Self.sample(h, n, px, py - 0.5)) * gain
                            let gt = gx * (-sn * u - c * v) + gy * (c * u - sn * v)
                            let d = Double(g[y * n + x]) - gain * Double(Self.sample(h, n, px, py))
                            m[0] += gx * gx; m[1] += gx * gy; m[2] += gx * gt
                            m[4] += gy * gy; m[5] += gy * gt; m[8] += gt * gt
                            e[0] += gx * d; e[1] += gy * d; e[2] += gt * d
                        }
                    }
                    m[3] = m[1]; m[6] = m[2]; m[7] = m[5]
                    guard let d = Self.solve(m, e) else { return }
                    s.x += d[0]; s.y += d[1]; s.turn += d[2]
                    if abs(d[0]) < 0.002 && abs(d[1]) < 0.002 && abs(d[2]) < 0.0001 { return }
                }
            }
        }
        return s
    }

    private static func solve(_ m: [Double], _ e: [Double]) -> [Double]? {
        let d = m[0] * (m[4] * m[8] - m[5] * m[7]) - m[1] * (m[3] * m[8] - m[5] * m[6]) + m[2] * (m[3] * m[7] - m[4] * m[6])
        guard abs(d) > 1e-18, d.isFinite else { return nil }
        let x = e[0] * (m[4] * m[8] - m[5] * m[7]) - m[1] * (e[1] * m[8] - m[5] * e[2]) + m[2] * (e[1] * m[7] - m[4] * e[2])
        let y = m[0] * (e[1] * m[8] - m[5] * e[2]) - e[0] * (m[3] * m[8] - m[5] * m[6]) + m[2] * (m[3] * e[2] - e[1] * m[6])
        let z = m[0] * (m[4] * e[2] - e[1] * m[7]) - m[1] * (m[3] * e[2] - e[1] * m[6]) + e[0] * (m[3] * m[7] - m[4] * m[6])
        let out = [x / d, y / d, z / d]
        return out.allSatisfy(\.isFinite) ? out : nil
    }

    // MARK: The picture
    /// `zoom`: crop of the whole picture that was shown in the viewfinder.
    func result(zoom: Double) -> CIImage? {
        guard let whole, !frames.isEmpty else { return nil }
        let kept = frames.sorted { $0.sharp > $1.sharp }.prefix(max(Int((Double(frames.count) * 0.75).rounded(.up)), 1))
        let ref = Self.blur(kept[kept.startIndex].lum, side, 1)
        let best = kept[kept.startIndex]

        // Average on a finer grid.
        let k = radius < 110 ? 3 : radius < 200 ? 2 : 1
        let n = side * k
        var r = [Float](repeating: 0, count: n * n), g = r, b = r
        var used: Float = 0
        for f in kept {
            let s = f.cx == best.cx && f.cy == best.cy ? Shift(x: 0, y: 0, turn: 0, gain: 1, error: 0)
                : align(ref, (best.cx, best.cy), Self.blur(f.lum, side, 1), (f.cx, f.cy))
            // Moved during the exposure, or a cloud passed.
            guard s.error < 0.02, s.gain > 0.3, s.gain < 3 else { continue }
            let c = cos(s.turn), sn = sin(s.turn)
            let m = side
            f.r.withUnsafeBufferPointer { fr in f.g.withUnsafeBufferPointer { fg in f.b.withUnsafeBufferPointer { fb in
                for y in 0..<n {
                    let v = (Double(y) + 0.5) / Double(k) - 0.5 - best.cy
                    for x in 0..<n {
                        let u = (Double(x) + 0.5) / Double(k) - 0.5 - best.cx
                        let px = c * u - sn * v + best.cx + s.x, py = sn * u + c * v + best.cy + s.y
                        let i = y * n + x
                        r[i] += s.gain * Self.sample(fr, m, px, py)
                        g[i] += s.gain * Self.sample(fg, m, px, py)
                        b[i] += s.gain * Self.sample(fb, m, px, py)
                    }
                }
            } } }
            used += 1
        }
        guard used > 0 else { return nil }
        // The glow of the sky itself (street light, lens) goes from the patch and from the photo around it alike,
        // so both stand on the same black: otherwise the patch shows as a box as soon as someone brightens it.
        let dark = clouds == nil ? skyLevel(whole) : [0, 0, 0]
        for i in 0..<(n * n) { r[i] -= dark[0] * used; g[i] -= dark[1] * used; b[i] -= dark[2] * used }
        var l = [Float](repeating: 0, count: n * n)
        for i in 0..<(n * n) {
            r[i] = max(r[i] / used, 0); g[i] = max(g[i] / used, 0); b[i] = max(b[i] / used, 0)
            l[i] = 0.25 * r[i] + 0.5 * g[i] + 0.25 * b[i]
        }

        // The disc itself (any phase).
        let smooth = Self.blur(l, n, 2)
        let floor = 0.3 * (smooth.max() ?? 0)       // once, not for every pixel
        let top = Self.percentile(smooth.filter { $0 > floor }, 0.8)
        let disc = smooth.map { $0 > 0.3 * top ? Float(1) : 0 }
        // Sharpening that never looks past the edge, so it can't draw a ring.
        let grid = Float(radius) * Float(k)
        let fine = Self.inside(l, disc, n, max(0.022 * grid, 0.8)), wide = Self.inside(l, disc, n, max(0.055 * grid, 1.6))
        let edge = Self.blur(Self.blur(disc, n, 2).map { $0 > 0.93 ? Float(1) : 0 }, n, 1.6)
        // Fewer frames = more noise: sharpen less.
        let strength = min(0.6 + 0.08 * used, 1.4)
        let white = max(Self.percentile(zip(l, disc).filter { $0.1 > 0 }.map(\.0), 0.9), 1e-6)
        var tone = [Float](repeating: 0, count: n * n)
        var sum: Float = 0, area: Float = 0
        for i in 0..<(n * n) {
            let s = l[i] + edge[i] * (strength * (l[i] - fine[i]) + strength * 0.45 * (l[i] - wide[i]))
            tone[i] = pow(min(max(s / white * 0.6, 0), 1), 1 / 2.2)
            sum += tone[i] * disc[i]; area += disc[i]
        }
        let mean = sum / max(area, 1)
        // One curve for the moon and its sky: no seam, and the light of a plain photo.
        let goal: Float = 0.655, slope: Float = 1.25, power = slope * mean / goal
        var out = [Float](repeating: 1, count: n * n * 4)
        let half = Double(n) / 2
        // A round fade, always outside the disc.
        let from = min(max(0.72, Double(grid) * 1.15 / half), 0.94)
        for y in 0..<n {
            for x in 0..<n {
                let i = y * n + x
                var v = tone[i] < mean ? goal * pow(tone[i] / max(mean, 0.01), power) : goal + slope * (tone[i] - mean)
                if v > 0.76 { v = 0.76 + 0.12 * (1 - exp(-(v - 0.76) / 0.12)) }
                // Fades before the patch ends.
                let d = hypot(Double(x) - half, Double(y) - half) / half
                let f = min(max((0.99 - d) / (0.99 - from), 0), 1)
                v *= Float(f * f * (3 - 2 * f))
                // A little of its own colour.
                let base = max(l[i], 1e-6), tint = 0.25 * disc[i]
                for (j, c) in [r[i], g[i], b[i]].enumerated() {
                    out[i * 4 + j] = min(max(v * (1 + tint * (pow(max(c / base, 0), 1 / 2.2) - 1)), 0), 1)
                }
            }
        }
        let size = CGSize(width: n, height: n)
        let moon = CIImage(bitmapData: out.withUnsafeBytes { Data($0) }, bytesPerRow: n * 16, size: size, format: .RGBAf,
                           colorSpace: CGColorSpace(name: CGColorSpace.sRGB))

        // Put it back where it was in the sky.
        let W = whole.extent.width, H = whole.extent.height
        let cw = (W / CGFloat(zoom)).rounded(), ch = (H / CGFloat(zoom)).rounded()
        let scale = min(CGFloat(k), 4032 / max(cw, ch))
        let cx = place.x, cy = H - place.y
        let room = CGFloat(radius) * 1.15
        func start(_ full: CGFloat, _ part: CGFloat, _ c: CGFloat) -> CGFloat {
            var o = (full - part) / 2
            if part > room * 2 { o = min(max(o, c + room - part), c - room) }     // the moon always stays in the picture
            return min(max(o, 0), full - part)
        }
        let view = CGRect(x: start(W, cw, cx), y: start(H, ch, cy), width: cw, height: ch)
        let toView = CGAffineTransform(translationX: -view.minX, y: -view.minY).concatenating(CGAffineTransform(scaleX: scale, y: scale))
        let target = CGRect(x: 0, y: 0, width: (cw * scale).rounded(.down), height: (ch * scale).rounded(.down))

        let sky: CIImage
        if let c = clouds {
            let q = W / c.image.extent.width
            let t = CGAffineTransform(scaleX: q, y: q)
                .concatenating(CGAffineTransform(translationX: cx - CGFloat(c.x) * q, y: cy - (c.image.extent.height - CGFloat(c.y)) * q))
            // Only an atmosphere: clearly darker than the moon.
            let dim = c.image.clampedToExtent().transformed(by: t).applyingFilter("CIToneCurve", parameters: [
                "inputPoint0": CIVector(x: 0, y: 0), "inputPoint1": CIVector(x: 0.25, y: 0.12), "inputPoint2": CIVector(x: 0.5, y: 0.21),
                "inputPoint3": CIVector(x: 0.75, y: 0.265), "inputPoint4": CIVector(x: 1, y: 0.29)])
            // The burnt-out disc of that photo melts into a soft glow.
            let R = CGFloat(radius)
            let glow = dim.applyingGaussianBlur(sigma: Double(R) * 0.6)
            let near = CIFilter.radialGradient()
            near.center = CGPoint(x: cx, y: cy)
            near.radius0 = Float(R * 1.5)
            near.radius1 = Float(R * 2.6)
            near.color0 = .white
            near.color1 = .black
            let melt = CIFilter.blendWithMask()
            melt.inputImage = glow
            melt.backgroundImage = dim
            melt.maskImage = near.outputImage
            sky = melt.outputImage ?? dim
        } else {
            // Same curve as the patch (below its middle tone): out = goal * (tone / mean) ^ power, in linear light.
            let gain = CGFloat(0.6 / white / pow(max(mean, 0.01), 2.2))
            let end = CGFloat(pow(goal, 2.2))
            func scale(_ i: CIImage, _ v: CGFloat) -> CIImage {
                i.applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: v, y: 0, z: 0, w: 0),
                                                               "inputGVector": CIVector(x: 0, y: v, z: 0, w: 0),
                                                               "inputBVector": CIVector(x: 0, y: 0, z: v, w: 0)])
            }
            // Without the glow; close to the moon also without its colour, like the patch.
            let clean = whole.clampedToExtent().applyingGaussianBlur(sigma: 1.2).applyingFilter("CIColorMatrix", parameters: [
                "inputBiasVector": CIVector(x: -CGFloat(dark[0]), y: -CGFloat(dark[1]), z: -CGFloat(dark[2]), w: 0)])
                .applyingFilter("CIColorClamp", parameters: ["inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0),
                                                             "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1)])
            let mix = CIVector(x: 0.25, y: 0.5, z: 0.25, w: 0)
            let grey = clean.applyingFilter("CIColorMatrix", parameters: ["inputRVector": mix, "inputGVector": mix, "inputBVector": mix])
            let ring = CIFilter.radialGradient()
            ring.center = CGPoint(x: cx, y: cy)
            ring.radius0 = Float(radius * 2.2)
            ring.radius1 = Float(radius * 4.5)
            ring.color0 = .white
            ring.color1 = .black
            let calm = CIFilter.blendWithMask()
            calm.inputImage = grey
            calm.backgroundImage = clean
            calm.maskImage = ring.outputImage
            let lit = scale(calm.outputImage ?? clean, gain)
                .applyingFilter("CIColorClamp", parameters: ["inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0),
                                                             "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1)])
            sky = scale(lit.applyingFilter("CIGammaAdjust", parameters: ["inputPower": CGFloat(power)]), end)
        }
        // Middle of the disc in the fine grid (from the bottom-left).
        let mx = (CGFloat(best.cx) + 0.5) * CGFloat(k), my = CGFloat(n) - (CGFloat(best.cy) + 0.5) * CGFloat(k)
        let back = CGAffineTransform(translationX: -mx, y: -my)
            .concatenating(CGAffineTransform(scaleX: 1 / CGFloat(k), y: 1 / CGFloat(k)))
            .concatenating(CGAffineTransform(translationX: cx, y: cy)).concatenating(toView)
        let black = CIImage(color: .black).cropped(to: target)
        // The brighter of the two at every point: nothing is cut out, so there is no edge to see.
        // Without clouds the single photo only counts away from the moon.
        var under = sky.transformed(by: toView).cropped(to: target)
        if clouds == nil {
            let hole = CIFilter.radialGradient()
            hole.center = CGPoint(x: (cx - view.minX) * scale, y: (cy - view.minY) * scale)
            let patch = CGFloat(side) / 2
            hole.radius0 = Float(min(CGFloat(radius) * 1.45, patch * 0.72) * scale)
            hole.radius1 = Float(min(CGFloat(radius) * 1.7, patch * 0.85) * scale)
            hole.color0 = .black
            hole.color1 = .white
            let keep = CIFilter.blendWithMask()
            keep.inputImage = under
            keep.backgroundImage = black
            keep.maskImage = hole.outputImage
            under = keep.outputImage?.cropped(to: target) ?? under
        }
        let done = moon.transformed(by: back).composited(over: black)
            .applyingFilter("CILightenBlendMode", parameters: [kCIInputBackgroundImageKey: under]).cropped(to: target)
        // One very fine, very dark grain over everything: keeps the black from breaking into steps when a story
        // compresses or someone brightens it.
        guard let noise = CIFilter.randomGenerator().outputImage else { return done }
        // From the alpha channel: the colours of this filter come divided by it.
        let v = CIVector(x: 0, y: 0, z: 0, w: 0.0008)
        let grain = noise.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": v, "inputGVector": v, "inputBVector": v, "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputBiasVector": CIVector(x: 0.0006, y: 0.0006, z: 0.0006, w: 1)]).cropped(to: target)
        return grain.applyingFilter("CILinearDodgeBlendMode", parameters: [kCIInputBackgroundImageKey: done]).cropped(to: target)
    }

    /// Level of the empty sky per colour (linear), with its noise on top.
    private func skyLevel(_ img: CIImage) -> [Float] {
        let W = Int(img.extent.width), H = Int(img.extent.height), n = 48
        guard W > n * 4, H > n * 4 else { return [0, 0, 0] }
        let soft = img.clampedToExtent().applyingGaussianBlur(sigma: 1.2).cropped(to: img.extent)
        var spots: [(level: [Float], noise: Float)] = []
        for gy in 0..<6 {
            for gx in 0..<6 {
                let x = (W - n) * gx / 5, y = (H - n) * gy / 5
                guard hypot(Double(x + n / 2) - place.x, Double(y + n / 2) - place.y) > radius * 2 + Double(n) else { continue }
                let p = pixels(soft, x: x, y: y, w: n, h: n)
                var level = [Float](repeating: 0, count: 3), noise: Float = 0
                for c in 0..<3 {
                    var sum: Float = 0, square: Float = 0
                    for i in 0..<(n * n) { let v = p[i * 4 + c]; sum += v; square += v * v }
                    let m = sum / Float(n * n)
                    level[c] = m
                    noise = max(noise, max(square / Float(n * n) - m * m, 0).squareRoot())
                }
                spots.append((level, noise))
            }
        }
        guard !spots.isEmpty else { return [0, 0, 0] }
        // The usual sky: roofs and lamps are the exceptions.
        spots.sort { $0.level[1] < $1.level[1] }
        let s = spots[spots.count / 2]
        return s.level.map { max($0 + 2.5 * s.noise, 0) }
    }

    private static func inside(_ a: [Float], _ m: [Float], _ n: Int, _ sigma: Float) -> [Float] {
        let num = blur(zip(a, m).map { $0 * $1 }, n, sigma), den = blur(m, n, sigma)
        return zip(num, den).map { $1 > 0.001 ? $0 / $1 : 0 }
    }

    private static func percentile(_ v: [Float], _ p: Double) -> Float {
        guard !v.isEmpty else { return 0 }
        let s = v.sorted()
        return s[min(Int(Double(s.count) * p), s.count - 1)]
    }
}

/// Takes the series: one photo after the other, then (optionally) a longer one for the clouds.
final class MoonCapture: NSObject, AVCapturePhotoCaptureDelegate {
    private let total: Int
    private let stack: MoonStack
    private let work = DispatchQueue(label: "serene.moon", qos: .userInitiated)
    private let take: (MoonCapture) -> Bool          // the next moon photo; false = can't
    private let takeClouds: ((MoonCapture) -> Bool)?
    private let onFrame: (Int) -> Void
    private let allTaken: () -> Void
    private let done: (MoonStack, [String: Any]) -> Void
    private var taken = 0
    private var forClouds = false
    private var ended = false
    private var data: Data?
    private var raw = false
    private var info: [String: Any] = [:]

    init(total: Int, stack: MoonStack, take: @escaping (MoonCapture) -> Bool, takeClouds: ((MoonCapture) -> Bool)?,
         onFrame: @escaping (Int) -> Void, taken: @escaping () -> Void, done: @escaping (MoonStack, [String: Any]) -> Void) {
        self.total = total
        self.stack = stack
        self.take = take
        self.takeClouds = takeClouds
        self.onFrame = onFrame
        self.allTaken = taken
        self.done = done
    }

    /// The clouds photo couldn't be taken: finish with what is there.
    func cancel() { end() }

    func start() { if !take(self) { end() } }

    private func end() {
        guard !ended else { return }
        ended = true
        allTaken()
        work.async { self.stack.useSpareIfNeeded(); self.done(self.stack, self.info) }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        guard error == nil else { return }
        data = photo.fileDataRepresentation()
        raw = photo.isRawPhoto
        if info.isEmpty { info = photo.metadata }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        let d = data, isRaw = raw
        data = nil
        if forClouds {
            work.async { if let d { self.stack.addClouds(d) } }
            end()
            return
        }
        taken += 1
        onFrame(total - taken)
        // Developing one frame takes about as long as taking the next; never more than a few in memory.
        work.async { if let d { self.stack.add(d, raw: isRaw) } }
        if taken % 4 == 0 { work.sync {} }
        if taken < total {
            if !take(self) { end() }
        } else if let takeClouds, !forClouds {
            forClouds = true
            if !takeClouds(self) { end() }
        } else {
            end()
        }
    }
}
