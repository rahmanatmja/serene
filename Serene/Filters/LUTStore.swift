import Foundation

struct CubeLUT {
    let size: Int
    let data: Data   // RGBA Float32, red fastest — ready for CIColorCube
}

/// Loads and caches .cube LUTs (bundled now, user-imported in v0.3).
final class LUTStore {
    static let shared = LUTStore()
    private var cache: [String: CubeLUT] = [:]
    private let lock = NSLock()

    func lut(named name: String) -> CubeLUT? {
        lock.lock(); defer { lock.unlock() }
        if let c = cache[name] { return c }
        guard let url = Bundle.main.url(forResource: name, withExtension: "cube", subdirectory: "LUTs")
                ?? Bundle.main.url(forResource: name, withExtension: "cube"),
              let text = try? String(contentsOf: url, encoding: .utf8),
              let lut = CubeParser.parse(text) else { return nil }
        cache[name] = lut
        return lut
    }
}

enum CubeParser {
    static func parse(_ text: String) -> CubeLUT? {
        var size = 0
        var minD: [Float] = [0, 0, 0]
        var maxD: [Float] = [1, 1, 1]
        var floats: [Float] = []
        floats.reserveCapacity(33 * 33 * 33 * 4)

        text.enumerateLines { raw, _ in
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix("TITLE") { return }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard let head = parts.first else { return }
            switch head {
            case "LUT_3D_SIZE":
                if parts.count > 1 { size = Int(parts[1]) ?? 0 }
            case "LUT_1D_SIZE":
                size = -1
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

        guard size > 1, floats.count == size * size * size * 4,
              minD.count == 3, maxD.count == 3 else { return nil }

        // Normalise non-standard domains into 0...1 output.
        if minD != [0, 0, 0] || maxD != [1, 1, 1] {
            for i in stride(from: 0, to: floats.count, by: 4) {
                for c in 0..<3 {
                    let span = max(maxD[c] - minD[c], 1e-6)
                    floats[i + c] = (floats[i + c] - minD[c]) / span
                }
            }
        }
        let data = floats.withUnsafeBufferPointer { Data(buffer: $0) }
        return CubeLUT(size: size, data: data)
    }
}
