import AVFoundation
import CoreImage
import ImageIO
import Vision

/// Portrait: background blur by distance, from the depth map saved with the photo (or live from the camera),
/// with an exact outline of the subject where one is known.
enum Portrait {
    /// Blur strength 0…1 for an f-number (f/1.4 = 1).
    static func amount(fNumber f: Double) -> Double { min(max(pow(1.4 / max(f, 1), 0.85), 0.03), 1) }

    /// Distances as disparity (1 / distance; two lenses measure it only relatively), upright, top row first, no holes.
    struct Map {
        let w: Int, h: Int
        private(set) var v: [Float]
        /// The background of this scene.
        private(set) var far: Float = 0

        init?(_ data: AVDepthData, orientation o: CGImagePropertyOrientation) {
            let d = data.depthDataType == kCVPixelFormatType_DisparityFloat32
                ? data : data.converting(toDepthDataType: kCVPixelFormatType_DisparityFloat32)
            let m = d.depthDataMap
            let mw = CVPixelBufferGetWidth(m), mh = CVPixelBufferGetHeight(m)
            CVPixelBufferLockBaseAddress(m, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(m, .readOnly) }
            guard mw > 8, mh > 8, let base = CVPixelBufferGetBaseAddress(m) else { return nil }
            let stride = CVPixelBufferGetBytesPerRow(m) / 4
            let p = base.assumingMemoryBound(to: Float32.self)
            let turned = [.left, .right, .leftMirrored, .rightMirrored].contains(o)
            w = turned ? mh : mw
            h = turned ? mw : mh
            var out = [Float](repeating: .nan, count: w * h)
            for y in 0..<h {
                for x in 0..<w {
                    let sx: Int, sy: Int
                    switch o {
                    case .upMirrored: sx = mw - 1 - x; sy = y
                    case .down: sx = mw - 1 - x; sy = mh - 1 - y
                    case .downMirrored: sx = x; sy = mh - 1 - y
                    case .right: sx = y; sy = mh - 1 - x
                    case .left: sx = mw - 1 - y; sy = x
                    case .leftMirrored: sx = y; sy = x
                    case .rightMirrored: sx = mw - 1 - y; sy = mh - 1 - x
                    default: sx = x; sy = y
                    }
                    out[y * w + x] = p[sy * stride + sx]
                }
            }
            // Holes sit next to edges, on the side of the background: take the further neighbour.
            for y in 0..<h {
                var last = Float.nan
                var x = 0
                while x < w {
                    if out[y * w + x].isFinite { last = out[y * w + x]; x += 1; continue }
                    var e = x
                    while e < w, !out[y * w + e].isFinite { e += 1 }
                    let next = e < w ? out[y * w + e] : Float.nan
                    let fill = last.isFinite && next.isFinite ? min(last, next) : last.isFinite ? last : next.isFinite ? next : 0
                    for i in x..<e { out[y * w + i] = fill }
                    x = e
                }
            }
            v = out
            far = Self.percentile(Swift.stride(from: 0, to: out.count, by: 11).map { out[$0] }, 0.05)
        }

        static func percentile(_ a: [Float], _ p: Double) -> Float {
            guard !a.isEmpty else { return 0 }
            return a.sorted()[Int(Double(a.count - 1) * p)]
        }

        /// Around an upright point (0…1 from the top-left); without one, what fills the middle.
        func disparity(at point: CGPoint?) -> Float {
            let c = point ?? CGPoint(x: 0.5, y: 0.5)
            let r: CGFloat = point == nil ? 0.1 : 0.025
            var a: [Float] = []
            for i in -8...8 {
                for j in -8...8 {
                    let x = Int((c.x + CGFloat(i) / 8 * r) * CGFloat(w)), y = Int((c.y + CGFloat(j) / 8 * r) * CGFloat(h))
                    if x >= 0, y >= 0, x < w, y < h { a.append(v[y * w + x]) }
                }
            }
            return Self.percentile(a, point == nil ? 0.65 : 0.5)
        }

        /// Middle distance of what a mask covers (any size, 0…1, top row first).
        func disparity(under m: [Float], _ mw: Int, _ mh: Int) -> Float? {
            var a: [Float] = []
            for y in Swift.stride(from: 0, to: mh, by: 1) {
                for x in 0..<mw where m[y * mw + x] > 0.7 {
                    a.append(v[min(y * h / mh, h - 1) * w + min(x * w / mw, w - 1)])
                }
            }
            return a.count > 20 ? Self.percentile(a, 0.5) : nil
        }

        /// Distance range over which the blur goes from nothing to full.
        func scale(focus: Float) -> Float { max(focus - far, abs(focus) * 0.3, 0.12) }

        /// Live maps flicker: calm areas are averaged over time, anything that moves follows at once.
        mutating func settle(with old: Map?, slow: Bool = false) {
            guard let old, old.w == w, old.h == h else { return }
            let limit = max(abs(far) * 0.1, 0.08) * (slow ? 2 : 1), fast: Float = slow ? 0.5 : 0.75, calm: Float = slow ? 0.12 : 0.3
            for i in 0..<v.count {
                let d = v[i] - old.v[i]
                v[i] = old.v[i] + d * (abs(d) > limit ? fast : calm)
            }
            far = old.far + (far - old.far) * 0.2
        }

        /// Takes out single wrong values.
        mutating func median() {
            let old = v
            old.withUnsafeBufferPointer { o in
                v.withUnsafeMutableBufferPointer { out in
                    for y in 1..<(h - 1) {
                        for x in 1..<(w - 1) {
                            let i = y * w + x
                            // Middle of five (cross): cheap and keeps corners.
                            let a = min(o[i - 1], o[i + 1]), b = max(o[i - 1], o[i + 1])
                            let c = min(o[i - w], o[i + w]), d = max(o[i - w], o[i + w])
                            let lo = max(a, c), hi = min(b, d)
                            out[i] = max(min(lo, hi), min(o[i], max(lo, hi)))
                        }
                    }
                }
            }
        }

        var image: CIImage {
            CIImage(bitmapData: v.withUnsafeBytes { Data($0) }, bytesPerRow: w * 4, size: CGSize(width: w, height: h),
                    format: .Rf, colorSpace: nil)
        }
    }

    /// Live map from the camera, turned upright here if the camera didn't do it.
    static func liveMap(_ data: AVDepthData, front: Bool) -> Map? {
        let m = data.depthDataMap
        let sideways = CVPixelBufferGetWidth(m) > CVPixelBufferGetHeight(m)
        return Map(data, orientation: sideways ? (front ? .leftMirrored : .right) : .up)
    }

    /// Things that stand out in the picture, each with its own outline.
    fileprivate final class Cutouts {
        private let handler: VNImageRequestHandler
        private let found: VNInstanceMaskObservation
        private var cache: [Int: CIImage] = [:]
        private let lock = NSLock()

        init?(_ cg: CGImage) {
            handler = VNImageRequestHandler(cgImage: cg, options: [:])
            let request = VNGenerateForegroundInstanceMaskRequest()
            try? handler.perform([request])
            guard let f = request.results?.first, !f.allInstances.isEmpty else { return nil }
            found = f
        }

        /// The thing at a point (or in the middle), if any.
        func instance(at p: CGPoint?) -> Int? {
            let m = found.instanceMask
            CVPixelBufferLockBaseAddress(m, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(m, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(m)?.assumingMemoryBound(to: UInt8.self) else { return nil }
            let w = CVPixelBufferGetWidth(m), h = CVPixelBufferGetHeight(m), row = CVPixelBufferGetBytesPerRow(m)
            let c = p ?? CGPoint(x: 0.5, y: 0.5), r: CGFloat = p == nil ? 0.12 : 0.02
            var votes: [Int: Int] = [:]
            for i in -6...6 {
                for j in -6...6 {
                    let x = Int((c.x + CGFloat(i) / 6 * r) * CGFloat(w)), y = Int((c.y + CGFloat(j) / 6 * r) * CGFloat(h))
                    if x >= 0, y >= 0, x < w, y < h { votes[Int(base[y * row + x]), default: 0] += 1 }
                }
            }
            guard let best = votes.max(by: { $0.value < $1.value }), best.key > 0, best.value > 60 else { return nil }
            return best.key
        }

        func mask(_ i: Int) -> CIImage? {
            lock.lock(); defer { lock.unlock() }
            if let c = cache[i] { return c }
            guard let b = try? found.generateScaledMaskForImage(forInstances: IndexSet(integer: i), from: handler) else { return nil }
            let c = CIImage(cvPixelBuffer: b, options: [.colorSpace: NSNull()])
            cache[i] = c
            return c
        }
    }

    /// Everything known about the distances in a saved photo.
    struct Depth {
        let map: Map?
        /// People, from the camera.
        let matte: CIImage?
        fileprivate let things: Cutouts?
    }

    // MARK: From files
    static func mask(fromData data: Data) -> Depth? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let o = (p?[kCGImagePropertyOrientation] as? UInt32).flatMap(CGImagePropertyOrientation.init(rawValue:)) ?? .up
        return depth(src, o, CIImage(data: data, options: [.auxiliaryPortraitEffectsMatte: true]))
    }

    static func mask(fromURL url: URL, orientation: Int32) -> Depth? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let o = CGImagePropertyOrientation(rawValue: UInt32(orientation)) ?? .up
        return depth(src, o, CIImage(contentsOf: url, options: [.auxiliaryPortraitEffectsMatte: true]))
    }

    private static func depth(_ src: CGImageSource, _ o: CGImagePropertyOrientation, _ matte: CIImage?) -> Depth? {
        let upright = matte.map { RecipeRenderer.normalized($0.oriented(o)) }
        for type in [kCGImageAuxiliaryDataTypeDisparity, kCGImageAuxiliaryDataTypeDepth] {
            if let info = CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, type) as? [AnyHashable: Any],
               let d = try? AVDepthData(fromDictionaryRepresentation: info), let map = Map(d, orientation: o) {
                let small = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 1536] as CFDictionary)
                return Depth(map: map, matte: upright, things: small.flatMap(Cutouts.init))
            }
        }
        return upright.map { Depth(map: nil, matte: $0, things: nil) }
    }

    // MARK: Rendering
    private static let probe = CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])

    /// Small copy of a mask, top row first.
    private static func values(_ m: CIImage, _ w: Int, _ h: Int) -> [Float] {
        var out = [Float](repeating: 0, count: w * h)
        let s = fit(m, to: CGRect(x: 0, y: 0, width: w, height: h))
        out.withUnsafeMutableBytes {
            probe.render(s, toBitmap: $0.baseAddress!, rowBytes: w * 4, bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .Rf, colorSpace: nil)
        }
        return out
    }

    /// Finished photo: blurred by distance around the focus point in the settings.
    static func render(_ img: CIImage, depth: Depth, settings: FilmSettings) -> CIImage {
        let point = settings.focusX >= 0 && settings.focusY >= 0 ? CGPoint(x: settings.focusX, y: settings.focusY) : nil
        guard let map = depth.map, let coc = FilmKernels.coc else {
            return depth.matte.map { oldBlur(img, matte: $0, amount: settings.portraitBlur) } ?? img
        }
        let e = img.extent
        // What is in focus, and its outline: a person first, then any other object.
        var focus = map.disparity(at: point)
        var outline: CIImage?
        if let m = depth.matte {
            let w = 96, h = max(Int(96 * e.height / max(e.width, 1)), 8)
            let v = values(m, w, h)
            if let p = point {
                let x = min(max(Int(p.x * CGFloat(w)), 0), w - 1), y = min(max(Int(p.y * CGFloat(h)), 0), h - 1)
                if v[y * w + x] > 0.4 { outline = m }
            } else if v.filter({ $0 > 0.7 }).count > w * h / 50, let d = map.disparity(under: v, w, h) {
                focus = d
                outline = m
            }
        }
        if outline == nil, let t = depth.things, let i = t.instance(at: point), let m = t.mask(i) {
            let w = 96, h = max(Int(96 * e.height / max(e.width, 1)), 8)
            let v = values(m, w, h)
            // A whole table isn't a subject.
            if v.filter({ $0 > 0.5 }).count < w * h * 6 / 10 {
                outline = m
                if point == nil, let d = map.disparity(under: v, w, h) { focus = d }
            }
        }
        let small = map.image
        guard let c = coc.apply(extent: small.extent, arguments: [small, focus, map.scale(focus: focus), Float(settings.portraitBlur)]) else { return img }
        let k = 1024 / max(e.width, e.height)
        let mid = CGRect(x: 0, y: 0, width: (e.width * k).rounded(), height: (e.height * k).rounded())
        var m = edges(c, guide: fit(scaled(img, k), to: mid), in: mid, cells: map.w)
        if let outline { m = fix(m, outline: fit(outline, to: mid), amount: Float(settings.portraitBlur)) }
        return blur(img, coc: fit(m, to: e), work: 1500, taps: 110)
    }

    /// Viewfinder and film: same blur, less work. `depth` already covers `img`.
    static func live(_ img: CIImage, depth: CIImage, cells: Int, focus: Float, scale: Float, amount: Double) -> CIImage {
        guard let c = FilmKernels.coc?.apply(extent: depth.extent, arguments: [depth, focus, scale, Float(amount)]) else { return img }
        let e = img.extent
        let k = 512 / max(e.width, e.height)
        let mid = CGRect(x: 0, y: 0, width: (e.width * k).rounded(), height: (e.height * k).rounded())
        let m = edges(c, guide: fit(scaled(img, k), to: mid), in: mid, cells: cells)
        return blur(img, coc: fit(m, to: e), work: 640, taps: 40)
    }

    private static func scaled(_ img: CIImage, _ k: CGFloat) -> CIImage {
        k >= 1 ? img : img.clampedToExtent().applyingGaussianBlur(sigma: 0.35 / Double(k)).cropped(to: img.extent)
    }

    /// The coarse map follows the edges in the picture.
    private static func edges(_ c: CIImage, guide: CIImage, in r: CGRect, cells: Int) -> CIImage {
        let big = fit(c, to: r)
        let step = Float(r.width) / Float(max(cells, 1)) * 1.3 + 0.7
        guard let k = FilmKernels.edges,
              let out = k.apply(extent: r, roiCallback: { _, q in q.insetBy(dx: -CGFloat(step) * 2 - 2, dy: -CGFloat(step) * 2 - 2) },
                                arguments: [big.clampedToExtent(), guide.clampedToExtent(), step]) else { return big }
        return out
    }

    private static func fix(_ c: CIImage, outline: CIImage, amount: Float) -> CIImage {
        let e = c.extent, s = Double(max(e.width, e.height))
        let grown = outline.clampedToExtent().applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: s * 0.012])
            .applyingGaussianBlur(sigma: s * 0.003).cropped(to: e)
        guard let out = FilmKernels.cocOut?.apply(extent: e, arguments: [c, grown]) else { return c }
        let around = out.clampedToExtent().applyingGaussianBlur(sigma: s * 0.02).cropped(to: e)
        guard let blurred = FilmKernels.cocAbs?.apply(extent: e, arguments: [c, amount]) else { return c }
        let away = blurred.clampedToExtent().applyingFilter("CIMorphologyMinimum", parameters: [kCIInputRadiusKey: s * 0.015])
            .applyingGaussianBlur(sigma: s * 0.004).cropped(to: e)
        return FilmKernels.cocFix?.apply(extent: e, arguments: [c, outline, grown, around, away]) ?? c
    }

    /// `work`: longest side the blur is computed at.
    private static func blur(_ img: CIImage, coc: CIImage, work: CGFloat, taps: Float) -> CIImage {
        guard let within = FilmKernels.within, let farKernel = FilmKernels.far, let nearKernel = FilmKernels.near,
              let layers = FilmKernels.layers else { return img }
        let e = img.extent
        let radius = max(e.width, e.height) / 42
        let k = min(work / max(e.width, e.height), 1)
        let r = CGRect(x: 0, y: 0, width: (e.width * k).rounded(), height: (e.height * k).rounded())
        let a = fit(scaled(img, k), to: r), c = fit(coc, to: r).clampedToExtent()
        let R = radius * k
        // Distance between two samples of the wide disc: a small disc of that size first, a soft touch after.
        let gap = max(R * 2.2 / CGFloat(taps).squareRoot(), 1.5)
        func reach(_ d: CGFloat) -> CIKernelROICallback { { _, q in q.insetBy(dx: -d - 2, dy: -d - 2) } }
        guard let pre = within.apply(extent: r, roiCallback: reach(gap), arguments: [a.clampedToExtent(), c, Float(R), Float(gap), Float(12)]),
              let far = farKernel.apply(extent: r, roiCallback: reach(R), arguments: [pre.clampedToExtent(), c, Float(R), taps]),
              let near = nearKernel.apply(extent: r, roiCallback: reach(R), arguments: [pre.clampedToExtent(), c, Float(R), taps]) else { return img }
        let behind = far.clampedToExtent().applyingGaussianBlur(sigma: Double(gap) * 0.3).cropped(to: r)
        let front = near.clampedToExtent().applyingGaussianBlur(sigma: Double(gap) * 0.45).cropped(to: r)
        return layers.apply(extent: e, arguments: [img, fit(behind, to: e), fit(front, to: e), coc, Float(radius)])?.cropped(to: e) ?? img
    }

    // MARK: Who the photo is about
    /// People in the viewfinder, also from behind or the side. Keeps the same person as long as they are there.
    final class SubjectFinder {
        private var last: CGRect?
        private var lastSeen = Date.distantPast
        private let request: VNDetectHumanRectanglesRequest = {
            let r = VNDetectHumanRectanglesRequest()
            r.upperBodyOnly = false
            return r
        }()

        func reset() { last = nil }

        /// Chest of the main person (0…1 from the top-left), if there is one.
        func find(in frame: CIImage) -> CGPoint? {
            let img = RecipeRenderer.normalized(frame), k = 640 / max(img.extent.width, img.extent.height)
            try? VNImageRequestHandler(ciImage: img.transformed(by: CGAffineTransform(scaleX: k, y: k)), options: [:]).perform([request])
            let people = (request.results ?? []).filter { $0.confidence > 0.4 }.map(\.boundingBox).filter { $0.width * $0.height > 0.015 }
            func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
                let i = a.intersection(b)
                guard !i.isNull else { return 0 }
                let s = i.width * i.height
                return s / (a.width * a.height + b.width * b.height - s)
            }
            // The biggest is the nearest; a little better in the middle.
            func score(_ r: CGRect) -> CGFloat { r.width * r.height * (1 - 0.6 * abs(r.midX - 0.5)) }
            var pick: CGRect?
            if let last { pick = people.filter { overlap($0, last) > 0.25 }.max { overlap($0, last) < overlap($1, last) } }
            // Someone much bigger walks in: they are the subject now.
            if let best = people.max(by: { score($0) < score($1) }), pick == nil || score(best) > score(pick!) * 2.5 {
                if pick != nil || last == nil || Date().timeIntervalSince(lastSeen) > 0.8 { pick = best }
            }
            guard let r = pick else {
                if Date().timeIntervalSince(lastSeen) > 1.5 { last = nil }
                return last.map(Self.chest)
            }
            last = r
            lastSeen = Date()
            return Self.chest(r)
        }

        private static func chest(_ r: CGRect) -> CGPoint {
            CGPoint(x: min(max(r.midX, 0.02), 0.98), y: min(max(1 - (r.minY + r.height * 0.68), 0.02), 0.98))
        }
    }

    static func fit(_ img: CIImage, to e: CGRect) -> CIImage {
        let m = RecipeRenderer.normalized(img)
        guard m.extent.width > 0, m.extent.height > 0, !m.extent.isInfinite else { return img }
        return m.clampedToExtent().transformed(by: CGAffineTransform(scaleX: e.width / m.extent.width, y: e.height / m.extent.height)
            .concatenating(CGAffineTransform(translationX: e.minX, y: e.minY))).cropped(to: e)
    }

    /// Photos with only a person matte.
    private static func oldBlur(_ img: CIImage, matte: CIImage, amount: Double) -> CIImage {
        let e = img.extent
        let inverted = fit(matte, to: e).applyingGaussianBlur(sigma: Double(max(e.width, e.height)) / 600)
            .cropped(to: e).applyingFilter("CIColorInvert")
        return img.clampedToExtent().applyingFilter("CIMaskedVariableBlur", parameters: [
            "inputMask": inverted, kCIInputRadiusKey: amount * Double(max(e.width, e.height)) / 120,
        ]).cropped(to: e)
    }
}
