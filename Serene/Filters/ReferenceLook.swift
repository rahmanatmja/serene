import CoreImage
import Foundation

/// Builds a LUT that moves a "source" image's colours towards a reference photo
/// (colour transfer in OKLab: lightness by histogram matching, colour by mean/std).
/// The source is what the user is shooting or editing right now, so the new look
/// makes *this* scene feel like the reference.
enum ReferenceLook {
    private struct Stats {
        var cdf: [Double]          // lightness CDF, 256 bins
        var meanA = 0.0, meanB = 0.0, stdA = 0.03, stdB = 0.03
    }

    private static let context = CIContext(options: [.cacheIntermediates: false])

    /// Creates a `.cube` file in the imported-LUT folder and returns its name.
    static func create(reference: CIImage, source: CIImage?, strength: Double = 0.85) -> String? {
        guard let ref = stats(of: reference) else { return nil }
        let src = source.flatMap(stats(of:)) ?? neutralStats()

        let n = 33
        var lines: [String] = []
        lines.reserveCapacity(n * n * n + 4)
        lines.append("TITLE \"Serene reference\"")
        lines.append("LUT_3D_SIZE \(n)")
        for bi in 0..<n {
            for gi in 0..<n {
                for ri in 0..<n {
                    let r = Double(ri) / Double(n - 1), g = Double(gi) / Double(n - 1), b = Double(bi) / Double(n - 1)
                    var lab = toOKLab(r, g, b)
                    // Lightness: map through source CDF → reference inverse CDF.
                    let bin = min(255, max(0, Int(lab.0 * 255)))
                    let target = inverse(ref.cdf, src.cdf[bin])
                    lab.0 = lab.0 + (target - lab.0) * strength
                    // Colour: match mean / spread of a and b (spread clamped to keep it natural).
                    let ka = min(2, max(0.5, ref.stdA / max(src.stdA, 1e-4)))
                    let kb = min(2, max(0.5, ref.stdB / max(src.stdB, 1e-4)))
                    let a2 = (lab.1 - src.meanA) * ka + ref.meanA
                    let b2 = (lab.2 - src.meanB) * kb + ref.meanB
                    lab.1 = lab.1 + (a2 - lab.1) * strength
                    lab.2 = lab.2 + (b2 - lab.2) * strength
                    let out = fromOKLab(lab.0, lab.1, lab.2)
                    lines.append(String(format: "%.6f %.6f %.6f", out.0, out.1, out.2))
                }
            }
        }

        let folder = LookLibrary.shared.folder
        var index = 1
        var name = "Ref \(index)"
        while FileManager.default.fileExists(atPath: folder.appendingPathComponent(name + ".cube").path) {
            index += 1
            name = "Ref \(index)"
        }
        let url = folder.appendingPathComponent(name + ".cube")
        do {
            try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        } catch {
            return nil
        }
        LookLibrary.shared.reload()
        return name
    }

    // MARK: - Stats

    private static func stats(of image: CIImage) -> Stats? {
        let e = image.extent
        guard e.width > 0, e.height > 0 else { return nil }
        let scale = 160 / max(e.width, e.height)
        let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let w = Int(small.extent.width.rounded()), h = Int(small.extent.height.rounded())
        guard w > 0, h > 0 else { return nil }
        var px = [UInt8](repeating: 0, count: w * h * 4)
        context.render(small, toBitmap: &px, rowBytes: w * 4,
                       bounds: CGRect(x: small.extent.minX, y: small.extent.minY, width: CGFloat(w), height: CGFloat(h)),
                       format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))

        var hist = [Double](repeating: 0, count: 256)
        var sa = 0.0, sb = 0.0, sa2 = 0.0, sb2 = 0.0
        let count = Double(w * h)
        for i in stride(from: 0, to: px.count, by: 4) {
            let lab = toOKLab(Double(px[i]) / 255, Double(px[i + 1]) / 255, Double(px[i + 2]) / 255)
            hist[min(255, max(0, Int(lab.0 * 255)))] += 1
            sa += lab.1; sb += lab.2; sa2 += lab.1 * lab.1; sb2 += lab.2 * lab.2
        }
        var cdf = [Double](repeating: 0, count: 256)
        var acc = 0.0
        for i in 0..<256 { acc += hist[i]; cdf[i] = acc / count }
        let ma = sa / count, mb = sb / count
        return Stats(cdf: cdf, meanA: ma, meanB: mb,
                     stdA: sqrt(max(sa2 / count - ma * ma, 1e-6)), stdB: sqrt(max(sb2 / count - mb * mb, 1e-6)))
    }

    private static func neutralStats() -> Stats {
        // A gently S-shaped, roughly uniform lightness distribution with neutral colour.
        let cdf = (0..<256).map { i -> Double in
            let x = Double(i) / 255
            return x * x * (3 - 2 * x)
        }
        return Stats(cdf: cdf, meanA: 0, meanB: 0.01, stdA: 0.03, stdB: 0.04)
    }

    /// Lightness (0…1) at which `cdf` reaches `p`.
    private static func inverse(_ cdf: [Double], _ p: Double) -> Double {
        var lo = 0, hi = 255
        while lo < hi {
            let mid = (lo + hi) / 2
            if cdf[mid] < p { lo = mid + 1 } else { hi = mid }
        }
        return Double(lo) / 255
    }

    // MARK: - OKLab

    private static func lin(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
    private static func gam(_ c: Double) -> Double {
        let v = max(0, c)
        return v <= 0.0031308 ? v * 12.92 : 1.055 * pow(v, 1 / 2.4) - 0.055
    }

    static func toOKLab(_ r: Double, _ g: Double, _ b: Double) -> (Double, Double, Double) {
        let lr = lin(r), lg = lin(g), lb = lin(b)
        let l = cbrt(0.4122214708 * lr + 0.5363325363 * lg + 0.0514459929 * lb)
        let m = cbrt(0.2119034982 * lr + 0.6806995451 * lg + 0.1073969566 * lb)
        let s = cbrt(0.0883024619 * lr + 0.2817188376 * lg + 0.6299787005 * lb)
        return (0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
                1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
                0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s)
    }

    static func fromOKLab(_ L: Double, _ a: Double, _ b: Double) -> (Double, Double, Double) {
        let l = pow(L + 0.3963377774 * a + 0.2158037573 * b, 3)
        let m = pow(L - 0.1055613458 * a - 0.0638541728 * b, 3)
        let s = pow(L - 0.0894841775 * a - 1.2914855480 * b, 3)
        let r = 4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s
        let g = -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s
        let bb = -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s
        return (min(1, max(0, gam(r))), min(1, max(0, gam(g))), min(1, max(0, gam(bb))))
    }
}
