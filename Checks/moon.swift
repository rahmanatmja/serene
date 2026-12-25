import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum RecipeRenderer {
    static func normalized(_ i: CIImage) -> CIImage { i.transformed(by: CGAffineTransform(translationX: -i.extent.minX, y: -i.extent.minY)) }
}
var seed: UInt64 = 7
func rnd() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Double(seed >> 33) / Double(1 << 31) }
func gauss() -> Double { (-2 * log(max(rnd(), 1e-9))).squareRoot() * cos(2 * .pi * rnd()) }
let spots = (0..<26).map { _ in (rnd() * 1.7 - 0.85, rnd() * 1.7 - 0.85, 0.08 + rnd() * 0.2, 0.15 + rnd() * 0.4) }
func surface(_ u: Double, _ v: Double) -> Double {
    spots.reduce(0.62) { $0 * (1 - $1.3 * exp(-((u - $1.0) * (u - $1.0) + (v - $1.1) * (v - $1.1)) / ($1.2 * $1.2))) }
}
/// Light spread by the lens around the moon.
var street = 1.0, grainy = 0.004
func glow(_ r: Double) -> Double { street * 0.02 * exp(-max(r - 1, 0) * 1.6) }
let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
func frame(_ cx: Double, _ cy: Double, _ R: Double, _ expose: Double = 1) -> Data {
    let w = 900, h = 1200
    var px = [UInt8](repeating: 255, count: w * h * 4)
    for y in 0..<h { for x in 0..<w {
        let u = (Double(x) - cx) / R, v = (Double(y) - cy) / R, r = (u * u + v * v).squareRoot()
        let edge = min(max((1 - r) * R / 1.6 + 0.5, 0), 1)
        let l = (edge > 0 ? surface(u, v) * edge * expose : 0) + gauss() * grainy + glow(r)
        // A reddish sky, like under street lamps.
        for c in 0..<3 { px[(y * w + x) * 4 + c] = UInt8(pow(min(max(l + [0.010, 0.005, 0.006][c] * street, 0), 1), 1 / 2.2) * 255) }
    } }
    let i = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: srgb,
                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: CGDataProvider(data: Data(px) as CFData)!,
                    decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    let d = NSMutableData(), t = CGImageDestinationCreateWithData(d, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(t, i, nil); CGImageDestinationFinalize(t)
    return d as Data
}
var bad = false
func check(_ name: String, R: Double, zoom: Double, clouds: Bool) {
    let frames = (0..<12).map { i in frame(450 + (i == 0 ? 0 : rnd() * 16 - 8), 600 + (i == 0 ? 0 : rnd() * 16 - 8), R) }
    let cloud = clouds ? frame(441, 609, R, 40) : nil
    let t0 = Date()
    let s = MoonStack(portrait: true)
    for f in frames { s.add(f, raw: false) }
    let t1 = Date()
    if let cloud { s.addClouds(cloud) }
    guard let r = s.result(zoom: zoom) else { print(name, "FAILED: no picture, frames", s.count); bad = true; return }
    let w = Int(r.extent.width), h = Int(r.extent.height)
    var px = [UInt8](repeating: 0, count: w * h * 4)
    CIContext().render(r, toBitmap: &px, rowBytes: w * 4, bounds: r.extent, format: .RGBA8, colorSpace: srgb)
    let k = Double(w) * zoom / 900, q = Double(w) / 2, p = Double(h) / 2
    var n = 0.0, a = 0.0, b = 0.0, aa = 0.0, bb = 0.0, ab = 0.0
    for y in 0..<h { for x in 0..<w {
        let u = (Double(x) - q) / (R * k), v = (Double(y) - p) / (R * k)
        guard u * u + v * v < 0.8 else { continue }
        let m = Double(px[(y * w + x) * 4 + 1]) / 255, t = pow(surface(u, v), 1 / 2.2)
        n += 1; a += m; b += t; aa += m * m; bb += t * t; ab += m * t
    } }
    let c = (ab / n - a / n * b / n) / ((aa / n - a * a / n / n) * (bb / n - b * b / n / n)).squareRoot()
    // Nothing but sky away from the moon: brightened nine times, no box, no colour, no steps.
    if !clouds, R * k < Double(w) * 0.3 {
        let t = 24
        func block(_ bx: Int, _ by: Int) -> [Double]? {
            let u = (Double(bx * t + t / 2) - q) / (R * k), v = (Double(by * t + t / 2) - p) / (R * k)
            guard u * u + v * v > 1.5 * 1.5 else { return nil }
            var s = [0.0, 0.0, 0.0]
            for y in 0..<t { for x in 0..<t { for c in 0..<3 { s[c] += Double(px[((by * t + y) * w + bx * t + x) * 4 + c]) } } }
            return s.map { $0 / Double(t * t) }
        }
        var step = 0.0, colour = 0.0, low = 255.0, high = 0.0
        for by in 0..<(h / t - 1) { for bx in 0..<(w / t - 1) {
            guard let a = block(bx, by) else { continue }
            colour = max(colour, a.max()! - a.min()!); low = min(low, a[1]); high = max(high, a[1])
            for o in [block(bx + 1, by), block(bx, by + 1)] { if let o { step = max(step, abs(o[1] - a[1])) } }
        } }
        // Average by distance from the moon, and how uneven a ring of the same distance is (a box is uneven).
        var ring = [Int: [Double]]()
        for by in 0..<(h / t) { for bx in 0..<(w / t) {
            let u = (Double(bx * t + t / 2) - q) / (R * k), v = (Double(by * t + t / 2) - p) / (R * k)
            if let a = block(bx, by) { ring[Int((u * u + v * v).squareRoot() * 5), default: []].append(a[1]) }
        } }
        print(name, "sky by distance", ring.keys.sorted().map { i in
            let a = ring[i]!; return "\(Double(i) / 5):\((a.reduce(0, +) / Double(a.count) * 10).rounded() / 10)±\(((a.max()! - a.min()!) * 5).rounded() / 10)" }.joined(separator: " "))
        print(name, "sky", low, "to", high, "biggest step", step, "colour", colour)
        let uneven = ring.values.map { $0.max()! - $0.min()! }.max() ?? 0
        if colour > 1 || low < 0.8 || low > 7 || (street == 0 && uneven > 1.5) { print(name, "SKY FAILED"); bad = true }
    }
    let took = Date().timeIntervalSince(t1)
    print(name, "frames", s.count, "size", w, h, "match", (c * 1000).rounded() / 1000, "mean", (a / n * 100).rounded() / 100,
          "reading \(t1.timeIntervalSince(t0)) s, stacking \(took) s")
    if !(c > 0.97) || took > 15 || s.count != 12 { print(name, "FAILED"); bad = true }
}
street = 0; grainy = 0.012
check("plain", R: 46, zoom: 5, clouds: false)
street = 1
check("noisy", R: 46, zoom: 3, clouds: false)
grainy = 0.004
check("small", R: 46, zoom: 5, clouds: false)
check("wide", R: 46, zoom: 2, clouds: false)
check("clouds", R: 46, zoom: 3, clouds: true)
check("large", R: 230, zoom: 1, clouds: false)
// A bright bedsheet is not the moon.
let sheet = MoonStack(portrait: true)
if sheet.add(frame(450, 1500, 800), raw: false) { print("sheet FAILED"); bad = true } else { print("sheet refused") }
exit(bad ? 1 : 0)
