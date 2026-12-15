import Foundation

struct CubeLUT {
    let size: Int
    let floats: [Float]   // RGBA, red fastest
    let data: Data        // same, ready for CIColorCube

    init(size: Int, floats: [Float]) {
        self.size = size
        self.floats = floats
        self.data = floats.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    /// Nearest-grid lookup, for swatches.
    func sample(_ r: Double, _ g: Double, _ b: Double) -> (Double, Double, Double) {
        let n = size - 1
        func q(_ v: Double) -> Int { min(n, max(0, Int((v * Double(n)).rounded()))) }
        let i = ((q(b) * size + q(g)) * size + q(r)) * 4
        return (Double(floats[i]), Double(floats[i + 1]), Double(floats[i + 2]))
    }
}

/// Loads and caches LUTs: bundled ones by name, imported ones by file URL.
final class LUTStore {
    static let shared = LUTStore()
    private var cache: [String: CubeLUT] = [:]
    private let lock = NSLock()

    func lut(for look: FilmLook) -> CubeLUT? {
        if let file = look.lutFile { return load(key: look.id) { try? String(contentsOf: file, encoding: .utf8) } }
        if let name = look.lutName { return lut(named: name) }
        return nil
    }

    func lut(named name: String) -> CubeLUT? {
        load(key: name) {
            guard let url = Bundle.main.url(forResource: name, withExtension: "cube", subdirectory: "LUTs")
                    ?? Bundle.main.url(forResource: name, withExtension: "cube") else { return nil }
            return try? String(contentsOf: url, encoding: .utf8)
        }
    }

    func forget(_ key: String) {
        lock.lock(); cache[key] = nil; lock.unlock()
    }

    private func load(key: String, text: () -> String?) -> CubeLUT? {
        lock.lock(); defer { lock.unlock() }
        if let c = cache[key] { return c }
        guard let t = text(), let lut = CubeParser.parse(t) else { return nil }
        cache[key] = lut
        return lut
    }
}

enum CubeParser {
    /// Parses a 3D .cube file. LUTs bigger than 64 are resampled to 33;
    /// rough (banding-prone) LUTs are gently smoothed.
    /// Why a file can't be used, or nil if it parses.
    static func problem(_ text: String) -> String? {
        if parse(text) != nil { return nil }
        let upper = text.uppercased()
        if upper.contains("LUT_1D_SIZE") { return L("1D LUT, only 3D LUTs are supported") }
        if !upper.contains("LUT_3D_SIZE") { return L("not a .cube LUT") }
        return L("damaged or incomplete LUT")
    }

    static func parse(_ text: String) -> CubeLUT? {
        var size = 0
        var minD: [Float] = [0, 0, 0]
        var maxD: [Float] = [1, 1, 1]
        var floats: [Float] = []
        floats.reserveCapacity(33 * 33 * 33 * 4)
        var is1D = false

        text.enumerateLines { raw, _ in
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { return }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "," })
            guard let head = parts.first else { return }
            switch head.uppercased() {
            case "TITLE":
                return
            case "LUT_3D_SIZE":
                if parts.count > 1 { size = Int(parts[1]) ?? 0 }
            case "LUT_1D_SIZE":
                is1D = true
            case "DOMAIN_MIN":
                if parts.count >= 4 { minD = parts[1...3].compactMap { Float($0) } }
            case "DOMAIN_MAX":
                if parts.count >= 4 { maxD = parts[1...3].compactMap { Float($0) } }
            default:
                guard parts.count >= 3,
                      let r = Float(parts[0]), let g = Float(parts[1]), let b = Float(parts[2]) else { return }
                floats.append(r); floats.append(g); floats.append(b); floats.append(1)
            }
        }

        guard !is1D, size > 1, floats.count == size * size * size * 4,
              minD.count == 3, maxD.count == 3 else { return nil }

        if minD != [0, 0, 0] || maxD != [1, 1, 1] {
            for i in stride(from: 0, to: floats.count, by: 4) {
                for c in 0..<3 {
                    let span = max(maxD[c] - minD[c], 1e-6)
                    floats[i + c] = (floats[i + c] - minD[c]) / span
                }
            }
        }

        if size > 64 {
            floats = resample(floats, from: size, to: 33)
            size = 33
        }
        if roughness(floats, size) > 3 {
            floats = smooth(smooth(floats, size), size)
        }
        return CubeLUT(size: size, floats: floats)
    }

    @inline(__always) private static func idx(_ r: Int, _ g: Int, _ b: Int, _ n: Int) -> Int {
        ((b * n + g) * n + r) * 4
    }

    /// Mean absolute second difference along red, scaled by n² (≈0.2–2 for clean LUTs).
    static func roughness(_ f: [Float], _ n: Int) -> Float {
        guard n > 2 else { return 0 }
        var sum: Float = 0
        var count = 0
        for b in 0..<n { for g in 0..<n { for r in 1..<(n - 1) {
            for c in 0..<3 {
                let d = f[idx(r - 1, g, b, n) + c] - 2 * f[idx(r, g, b, n) + c] + f[idx(r + 1, g, b, n) + c]
                sum += abs(d)
            }
            count += 3
        } } }
        return sum / Float(count) * Float(n * n)
    }

    /// One pass of a separable [1 2 1]/4 blur over the grid (edges clamped).
    static func smooth(_ f: [Float], _ n: Int) -> [Float] {
        var a = f
        var tmp = f
        for axis in 0..<3 {
            for b in 0..<n { for g in 0..<n { for r in 0..<n {
                let (r0, g0, b0, r1, g1, b1): (Int, Int, Int, Int, Int, Int)
                switch axis {
                case 0: (r0, g0, b0, r1, g1, b1) = (max(r - 1, 0), g, b, min(r + 1, n - 1), g, b)
                case 1: (r0, g0, b0, r1, g1, b1) = (r, max(g - 1, 0), b, r, min(g + 1, n - 1), b)
                default: (r0, g0, b0, r1, g1, b1) = (r, g, max(b - 1, 0), r, g, min(b + 1, n - 1))
                }
                let i = idx(r, g, b, n), i0 = idx(r0, g0, b0, n), i1 = idx(r1, g1, b1, n)
                for c in 0..<3 { tmp[i + c] = (a[i0 + c] + 2 * a[i + c] + a[i1 + c]) * 0.25 }
            } } }
            a = tmp
        }
        return a
    }

    /// Trilinear resample to a smaller grid.
    static func resample(_ f: [Float], from n: Int, to m: Int) -> [Float] {
        var out = [Float](repeating: 1, count: m * m * m * 4)
        let s = Float(n - 1) / Float(m - 1)
        for b in 0..<m { for g in 0..<m { for r in 0..<m {
            let x = Float(r) * s, y = Float(g) * s, z = Float(b) * s
            let x0 = Int(x), y0 = Int(y), z0 = Int(z)
            let x1 = min(x0 + 1, n - 1), y1 = min(y0 + 1, n - 1), z1 = min(z0 + 1, n - 1)
            let fx = x - Float(x0), fy = y - Float(y0), fz = z - Float(z0)
            let o = idx(r, g, b, m)
            for c in 0..<3 {
                func v(_ a: Int, _ bb: Int, _ cc: Int) -> Float { f[idx(a, bb, cc, n) + c] }
                let c00 = v(x0, y0, z0) * (1 - fx) + v(x1, y0, z0) * fx
                let c10 = v(x0, y1, z0) * (1 - fx) + v(x1, y1, z0) * fx
                let c01 = v(x0, y0, z1) * (1 - fx) + v(x1, y0, z1) * fx
                let c11 = v(x0, y1, z1) * (1 - fx) + v(x1, y1, z1) * fx
                let c0 = c00 * (1 - fy) + c10 * fy
                let c1 = c01 * (1 - fy) + c11 * fy
                out[o + c] = c0 * (1 - fz) + c1 * fz
            }
        } } }
        return out
    }
}
