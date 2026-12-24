import CoreImage
import Foundation

let w = 900, h = 1200, srgb = CGColorSpace(name: CGColorSpace.sRGB)!
func image(_ f: (Int, Int) -> Float) -> CIImage {
    var px = [Float](repeating: 1, count: w * h * 4)
    for y in 0..<h { for x in 0..<w { for c in 0..<3 { px[(y * w + x) * 4 + c] = f(x, y) } } }
    return CIImage(bitmapData: px.withUnsafeBytes { Data($0) }, bytesPerRow: w * 16, size: CGSize(width: w, height: h), format: .RGBAf, colorSpace: srgb)
}
// Left: something close (light) with a dark outline. Right: a wall far away. Bottom: what is in focus, striped.
let scene = image { x, y in
    if y > 800 { return (x / 6) % 2 == 0 ? 0.2 : 0.8 }
    if abs(x - 400) < 3 { return 0 }
    return x < 400 ? 0.8 : 0.4
}
let mw = 288, mh = 384
var d = [Float](repeating: 0, count: mw * mh)
for y in 0..<mh { for x in 0..<mw { d[y * mw + x] = y > mh * 2 / 3 ? 1 : x < mw * 4 / 9 ? 2 : 0.2 } }
let map = CIImage(bitmapData: d.withUnsafeBytes { Data($0) }, bytesPerRow: mw * 4, size: CGSize(width: mw, height: mh), format: .Rf, colorSpace: nil)
print("kernels", [FilmKernels.coc != nil, FilmKernels.edges != nil, FilmKernels.cocOut != nil, FilmKernels.cocFix != nil, FilmKernels.cocAbs != nil,
                  FilmKernels.layers != nil, FilmKernels.still != nil, FilmKernels.within != nil, FilmKernels.far != nil, FilmKernels.near != nil])
let t = Date()
let out = Portrait.live(scene, depth: Portrait.fit(map, to: scene.extent), cells: mw, focus: 1, scale: 0.8, amount: 0.74)
var px = [Float](repeating: 0, count: w * h * 4)
px.withUnsafeMutableBytes {
    CIContext().render(out, toBitmap: $0.baseAddress!, rowBytes: w * 16, bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .RGBAf, colorSpace: srgb)
}
let row = (340..<460).map { px[(400 * w + $0) * 4 + 1] }
let stripes = (300..<600).map { px[(1050 * w + $0) * 4 + 1] }
print("edge from", row.first!, "to", row.last!, "darkest", row.min()!, "| in focus", stripes.min()!, stripes.max()!, "| seconds", Date().timeIntervalSince(t))
let ok = row.allSatisfy(\.isFinite) && row.min()! > 0.33 && abs(row.first! - 0.8) < 0.08 && abs(row.last! - 0.4) < 0.08
    && stripes.min()! < 0.3 && stripes.max()! > 0.7
print(ok ? "portrait OK" : "portrait FAILED")
exit(ok ? 0 : 1)
