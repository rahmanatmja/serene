import AVFoundation
import CoreImage
import ImageIO

/// Portrait: background blur by distance, from the depth map saved with the photo (or live from the camera).
enum Portrait {
    /// Blur strength 0…1 for an f-number (f/1.4 = 1).
    static func amount(fNumber f: Double) -> Double { min(max(pow(1.4 / max(f, 1), 0.85), 0.03), 1) }

    private static let raw: [CIImageOption: Any] = [.colorSpace: NSNull()]

    /// Distances of a picture (as disparity = 1 / distance), plus the person matte when there is one.
    struct Depth {
        /// Disparity, upright and starting at (0, 0).
        let image: CIImage
        var matte: CIImage?
        private let map: CVPixelBuffer?
        private let orientation: CGImagePropertyOrientation

        /// `orientation`: how the photo is stored; nil = live map, turned here if the camera didn't.
        init(_ data: AVDepthData, orientation: CGImagePropertyOrientation?, front: Bool = false, matte: CIImage? = nil) {
            let d = data.depthDataType == kCVPixelFormatType_DisparityFloat32
                ? data : data.converting(toDepthDataType: kCVPixelFormatType_DisparityFloat32)
            let m = d.depthDataMap
            let sideways = CVPixelBufferGetWidth(m) > CVPixelBufferGetHeight(m)
            let o = orientation ?? (sideways ? (front ? .leftMirrored : .right) : .up)
            map = m
            self.orientation = o
            image = RecipeRenderer.normalized(CIImage(cvPixelBuffer: m, options: Portrait.raw).oriented(o))
            self.matte = matte
        }

        /// Only a person matte (older photos).
        init(matte: CIImage) {
            image = matte
            self.matte = matte
            map = nil
            orientation = .up
        }

        var hasDistances: Bool { map != nil }

        /// Disparity at an upright point (0…1 from the top-left), or of the nearest thing in the middle.
        func disparity(at point: CGPoint?) -> Float? {
            guard let map else { return nil }
            let w = CVPixelBufferGetWidth(map), h = CVPixelBufferGetHeight(map)
            CVPixelBufferLockBaseAddress(map, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(map) else { return nil }
            let row = CVPixelBufferGetBytesPerRow(map)
            // Around the point; without one, a large area in the middle.
            let r: CGFloat = point == nil ? 0.22 : 0.025
            let c = point ?? CGPoint(x: 0.5, y: 0.52)
            var values: [Float] = []
            for i in 0..<21 {
                for j in 0..<21 {
                    let u = CGPoint(x: c.x + (CGFloat(i) / 10 - 1) * r, y: c.y + (CGFloat(j) / 10 - 1) * r)
                    let q = Self.stored(u, orientation)
                    let x = Int(q.x * CGFloat(w)), y = Int(q.y * CGFloat(h))
                    guard x >= 0, y >= 0, x < w, y < h else { continue }
                    let v = base.advanced(by: y * row).assumingMemoryBound(to: Float32.self)[x]
                    if v.isFinite && v > 0 { values.append(v) }
                }
            }
            guard values.count > 8 else { return nil }
            values.sort()
            return values[Int(Double(values.count - 1) * (point == nil ? 0.8 : 0.5))]
        }

        /// Upright point → point in the stored map.
        private static func stored(_ p: CGPoint, _ o: CGImagePropertyOrientation) -> CGPoint {
            switch o {
            case .up: return p
            case .upMirrored: return CGPoint(x: 1 - p.x, y: p.y)
            case .down: return CGPoint(x: 1 - p.x, y: 1 - p.y)
            case .downMirrored: return CGPoint(x: p.x, y: 1 - p.y)
            case .right: return CGPoint(x: p.y, y: 1 - p.x)
            case .left: return CGPoint(x: 1 - p.y, y: p.x)
            case .leftMirrored: return CGPoint(x: p.y, y: p.x)
            case .rightMirrored: return CGPoint(x: 1 - p.y, y: 1 - p.x)
            @unknown default: return p
            }
        }
    }

    // MARK: From files
    static func mask(fromData data: Data) -> Depth? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let o = (p?[kCGImagePropertyOrientation] as? UInt32).flatMap(CGImagePropertyOrientation.init(rawValue:)) ?? .up
        let matte = CIImage(data: data, options: [.auxiliaryPortraitEffectsMatte: true])
        return depth(src, o, matte)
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
               let d = try? AVDepthData(fromDictionaryRepresentation: info) {
                return Depth(d, orientation: o, matte: upright)
            }
        }
        return upright.map(Depth.init(matte:))
    }

    // MARK: Rendering
    private static let probe = CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])

    /// Finished photo: blurred by distance around the focus point in the settings.
    static func render(_ img: CIImage, depth: Depth, settings: FilmSettings) -> CIImage {
        let point = settings.focusX >= 0 && settings.focusY >= 0 ? CGPoint(x: settings.focusX, y: settings.focusY) : nil
        guard depth.hasDistances, let focus = depth.disparity(at: point), let coc = FilmKernels.coc else {
            return depth.matte.map { oldBlur(img, matte: $0, amount: settings.portraitBlur) } ?? img
        }
        let e = img.extent
        guard var c = coc.apply(extent: depth.image.extent, arguments: [depth.image, focus, Float(settings.portraitBlur)]) else { return img }
        // The depth map is small: follow the edges of the photo while enlarging it.
        let half = img.transformed(by: CGAffineTransform(scaleX: 0.5, y: 0.5))
        let guided = half.applyingFilter("CIEdgePreserveUpsampleFilter", parameters: [
            "inputSmallImage": c, "inputSpatialSigma": 3, "inputLumaSigma": 0.15])
        c = guided.extent.width > 1 && !guided.extent.isInfinite ? fit(guided, to: e) : fit(c, to: e)
        // People have an exact outline; use it when a person is what's in focus.
        if let m = depth.matte, let k = FilmKernels.cocMatte {
            let on: Bool
            if let point {
                var px = [UInt8](repeating: 0, count: 4)
                let me = m.extent
                probe.render(m, toBitmap: &px, rowBytes: 4,
                             bounds: CGRect(x: (me.minX + point.x * me.width).rounded(.down), y: (me.minY + (1 - point.y) * me.height).rounded(.down), width: 1, height: 1),
                             format: .RGBA8, colorSpace: nil)
                on = px[0] > 100
            } else { on = true }
            if on, let x = k.apply(extent: e, arguments: [c, fit(m, to: e)]) { c = x }
        }
        return blur(img, coc: c, taps: 110)
    }

    /// Viewfinder: same blur, fewer samples. `depth` already covers `img`.
    static func live(_ img: CIImage, depth: CIImage, focus: Float, amount: Double) -> CIImage {
        guard let c = FilmKernels.coc?.apply(extent: depth.extent, arguments: [depth, focus, Float(amount)]) else { return img }
        let soft = c.clampedToExtent().applyingGaussianBlur(sigma: Double(depth.extent.width) / 260).cropped(to: depth.extent)
        return blur(img, coc: soft, taps: 40)
    }

    private static func blur(_ img: CIImage, coc: CIImage, taps: Float) -> CIImage {
        guard let bokeh = FilmKernels.bokeh, let mix = FilmKernels.bokehMix else { return img }
        let e = img.extent
        let radius = max(e.width, e.height) / 42
        let k: CGFloat = 0.5
        let small = CGAffineTransform(scaleX: k, y: k)
        let img2 = img.clampedToExtent().transformed(by: small), coc2 = coc.clampedToExtent().transformed(by: small)
        let e2 = e.applying(small).integral
        let R = radius * k
        guard let b = bokeh.apply(extent: e2, roiCallback: { _, r in r.insetBy(dx: -R - 2, dy: -R - 2) },
                                  arguments: [img2, coc2, Float(R), taps]) else { return img }
        // Smooths the pattern of the samples.
        let smooth = b.clampedToExtent().applyingGaussianBlur(sigma: Double(R) / 16)
            .transformed(by: CGAffineTransform(scaleX: 1 / k, y: 1 / k)).cropped(to: e)
        return mix.apply(extent: e, arguments: [img, smooth, coc, Float(radius)])?.cropped(to: e) ?? img
    }

    static func fit(_ img: CIImage, to e: CGRect) -> CIImage {
        let m = RecipeRenderer.normalized(img)
        guard m.extent.width > 0, m.extent.height > 0 else { return img }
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
