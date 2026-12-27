import SwiftUI
import AVFoundation
import CoreImage.CIFilterBuiltins
import CoreImage
import ImageIO
import UIKit

enum SaveMode: String, CaseIterable, Identifiable {
    case bake, editable
    var id: String { rawValue }
    var title: String { self == .bake ? "Bake" : "Editable" }
    var badge: String { self == .bake ? "BAKE" : "EDIT" }
}

enum CaptureOutcome {
    /// Saved to the library; thumbnail for the camera screen.
    case saved(UIImage)
    /// First frame of a double exposure, kept for the second shot (data + ghost preview).
    case held(Data, UIImage)
    /// Film roll: stored hidden inside the app (shots taken, roll size).
    case rolled(Int, Int)
}

enum CaptureError: LocalizedError {
    case noData, renderFailed
    var errorDescription: String? {
        switch self {
        case .noData: return L("The photo could not be taken")
        case .renderFailed: return L("Could not process the photo")
        }
    }
}

/// Receives one capture (processed HEIC, plus an Apple ProRAW DNG when RAW is on),
/// applies the film look at full resolution and saves it.
/// Bake: only the filtered HEIC is stored (developed from the RAW when there is one).
/// Editable: the untouched original (HEIC or DNG) is stored with the recipe + a rendered JPEG.
final class PhotoCaptureProcessor: NSObject, AVCapturePhotoCaptureDelegate {
    private var recipe: FilmRecipe
    private let mode: SaveMode
    private let context: CIContext
    private let queue: DispatchQueue
    private let completion: (Result<CaptureOutcome, Error>) -> Void
    private let doubleFirst: Data?
    /// Night mode: the other frames of the burst, merged into this one.
    var nightFrames: [Data] = []
    /// Film roll active: the photo is baked and kept hidden in the roll until it is developed.
    var toRoll = false
    /// Dual: the back photo; this capture (front camera) is placed on it as a small picture.
    var dualBack: Data?
    /// Dual (both cameras live): the small picture, and how the phone was held.
    private var dualInset: CIImage?
    private var dualAngle: CGFloat = 90
    private let holdForDouble: Bool
    private var ready: CIImage?
    /// The picture itself is taken (its processing continues in the background).
    var onCaptured: (() -> Void)?
    /// The camera has handed over everything for this photo.
    var onDelivered: (() -> Void)?

    private var processedData: Data?
    private var rawData: Data?
    private var captureError: Error?
    private var liveMovie: URL?
    private var liveID: String?

    init(recipe: FilmRecipe, mode: SaveMode, context: CIContext, queue: DispatchQueue,
         doubleFirst: Data? = nil, holdForDouble: Bool = false,
         completion: @escaping (Result<CaptureOutcome, Error>) -> Void) {
        self.doubleFirst = doubleFirst
        self.holdForDouble = holdForDouble
        self.recipe = recipe
        self.mode = mode
        self.context = context
        self.queue = queue
        self.completion = completion
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        onCaptured?()
        onCaptured = nil
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error { captureError = error; return }
        if photo.isRawPhoto {
            rawData = photo.fileDataRepresentation()
        } else {
            processedData = photo.fileDataRepresentation()
            if let apple = photo.metadata[kCGImagePropertyMakerAppleDictionary as String] as? [String: Any],
               let id = apple["17"] as? String {
                liveID = id
            }
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingLivePhotoToMovieFileAt outputFileURL: URL,
                     duration: CMTime, photoDisplayTime: CMTime, resolvedSettings: AVCaptureResolvedPhotoSettings,
                     error: Error?) {
        if error == nil { liveMovie = outputFileURL }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
                     error: Error?) {
        onDelivered?()
        onDelivered = nil
        if let e = error ?? captureError, processedData == nil && rawData == nil {
            completion(.failure(e)); return
        }
        guard processedData != nil || rawData != nil else { completion(.failure(CaptureError.noData)); return }
        queue.async { self.process() }
    }

    /// Night mode entry: the first frame becomes this capture, the rest are merged in.
    func processNight(_ frames: [Data]) {
        guard let first = frames.first else { completion(.failure(CaptureError.noData)); return }
        processedData = first
        nightFrames = Array(frames.dropFirst())
        queue.async { self.process() }
    }

    /// Dual entry: the big picture's photo + the small picture.
    func processDual(main: Data, inset: CIImage, heldAt angle: CGFloat) {
        processedData = main
        dualInset = inset
        dualAngle = angle
        queue.async { self.process() }
    }

    /// Moon entry: a picture that is already put together, with the camera data of one of its photos.
    func processPicture(_ image: CIImage, info: [String: Any]) {
        ready = image.settingProperties(info)
        queue.async { self.process() }
    }

    private func process() {
        // Reference image: the processed photo, oriented upright.
        var processed: CIImage?
        if let d = processedData { processed = CIImage(data: d, options: [.applyOrientationProperty: true]) }

        // Develop from RAW when we have it (more highlight/shadow detail for the look).
        var image: CIImage?
        if let raw = rawData, var out = RawDecoder.decode(data: raw) {
            if let p = processed, (p.extent.width > p.extent.height) != (out.extent.width > out.extent.height) {
                out = out.oriented(.right)
            }
            image = out
        }
        if image == nil { image = ready ?? processed }
        guard var base = image else { completion(.failure(CaptureError.renderFailed)); return }

        if let backData = dualBack, let back = CIImage(data: backData, options: [.applyOrientationProperty: true]) {
            base = DualComposer.compose(back: framed(back), front: base)
        } else if let inset = dualInset {
            base = DualComposer.compose(back: framed(base), front: inset, heldAt: dualAngle)
        }

        // Camera-info border: real EXIF (focal, aperture, shutter, ISO) from this photo.
        if recipe.border == FilmBorder.info.rawValue, recipe.borderText != nil, let p = processed {
            recipe.borderText = InfoCaption.make(look: FilmLook.find(recipe.lookID).name,
                                                 properties: p.properties, date: Date())
        }

        if !nightFrames.isEmpty {
            let others = nightFrames.compactMap { CIImage(data: $0, options: [.applyOrientationProperty: true]) }
            base = NightMerge.merge(base, others)
        }
        // Portrait: background blur from the matte / depth embedded in the photo.
        let mask = recipe.settings.portraitBlur > 0.01 && dualBack == nil
            ? processedData.flatMap(Portrait.mask(fromData:)) : nil

        // Double exposure, shot 1: keep the photo and show it as a ghost.
        if holdForDouble, let data = processedData {
            var ghostRecipe = recipe
            ghostRecipe.border = nil
            ghostRecipe.stamp = nil
            let ghost = RecipeRenderer.render(base, recipe: ghostRecipe, seed: 0)
            completion(.success(.held(data, makeThumbnail(ghost, size: 900) ?? UIImage())))
            return
        }
        // Double exposure, shot 2: blend with the first frame (scaled to match).
        if let first = doubleFirst, let a = CIImage(data: first, options: [.applyOrientationProperty: true]),
           let kernel = FilmKernels.double {
            let b = RecipeRenderer.normalized(base)
            var aa = RecipeRenderer.normalized(a)
            aa = aa.transformed(by: CGAffineTransform(scaleX: b.extent.width / aa.extent.width,
                                                       y: b.extent.height / aa.extent.height))
            if let blended = kernel.apply(extent: b.extent, arguments: [aa, b, Float(0.85)]) { base = blended }
        }

        let filtered = RecipeRenderer.render(base, recipe: recipe, seed: CGFloat.random(in: 0...500), mask: mask)

        var props = processed?.properties ?? base.properties
        props[kCGImagePropertyOrientation as String] = 1
        if var tiff = props[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
            tiff[kCGImagePropertyTIFFOrientation as String] = 1
            props[kCGImagePropertyTIFFDictionary as String] = tiff
        }
        let final = filtered.settingProperties(props)
        let colorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        let quality = [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.92]
        let thumb = makeThumbnail(filtered) ?? UIImage()

        let finish: (Result<Void, Error>) -> Void = { result in
            switch result {
            case .success: self.completion(.success(.saved(thumb)))
            case .failure(let e): self.completion(.failure(e))
            }
        }

        if toRoll {
            guard let heic = context.heic(final, colorSpace, quality),
                  let progress = RollStore.shared.addShot(heic) else {
                completion(.failure(CaptureError.renderFailed)); return
            }
            if let m = liveMovie { try? FileManager.default.removeItem(at: m) }
            completion(.success(.rolled(progress.0, progress.1)))
            return
        }

        // Live Photo: filtered still (JPEG with the shared identifier) + filtered movie.
        if let movie = liveMovie, let id = liveID, doubleFirst == nil, nightFrames.isEmpty, dualBack == nil {
            var liveProps = props
            var apple = liveProps[kCGImagePropertyMakerAppleDictionary as String] as? [String: Any] ?? [:]
            apple["17"] = id
            liveProps[kCGImagePropertyMakerAppleDictionary as String] = apple
            guard let cg = context.createCGImage(filtered, from: filtered.extent, format: .RGBA8, colorSpace: colorSpace),
                  let jpeg = Self.jpeg(cg, properties: liveProps) else {
                completion(.failure(CaptureError.renderFailed)); return
            }
            LiveMovieFilter(source: movie, look: FilmLook.find(recipe.lookID), settings: recipe.settings,
                            seed: recipe.seed ?? 0, context: context).run { url in
                try? FileManager.default.removeItem(at: movie)
                guard let url else {
                    // Movie failed: keep at least the photo.
                    PhotoLibrary.shared.saveBaked(jpeg, uti: "public.jpeg", lookID: self.recipe.lookID, completion: finish)
                    return
                }
                PhotoLibrary.shared.saveLive(photo: jpeg, photoUTI: "public.jpeg", movie: url, lookID: self.recipe.lookID) { result in
                    if case .failure = result {
                        PhotoLibrary.shared.saveBaked(jpeg, uti: "public.jpeg", lookID: self.recipe.lookID, completion: finish)
                    } else {
                        finish(result)
                    }
                }
            }
            return
        }

        switch doubleFirst != nil || !nightFrames.isEmpty || dualBack != nil ? SaveMode.bake : mode {
        case .bake:
            guard let heic = context.heic(final, colorSpace, quality) else {
                completion(.failure(CaptureError.renderFailed)); return
            }
            PhotoLibrary.shared.saveBaked(heic, uti: "public.heic", lookID: self.recipe.lookID, completion: finish)
        case .editable:
            guard let jpeg = context.jpegRepresentation(of: final, colorSpace: colorSpace, options: quality) else {
                completion(.failure(CaptureError.renderFailed)); return
            }
            if let raw = rawData {
                PhotoLibrary.shared.saveEditable(original: raw, originalUTI: "com.adobe.raw-image",
                                                 rendered: jpeg, recipe: recipe, completion: finish)
            } else if let heic = processedData {
                PhotoLibrary.shared.saveEditable(original: heic, originalUTI: "public.heic",
                                                 rendered: jpeg, recipe: recipe, completion: finish)
            } else {
                completion(.failure(CaptureError.noData))
            }
        }
    }

    /// Dual: cut the big picture to its final shape first, so the small one sits exactly as in the viewfinder.
    private func framed(_ img: CIImage) -> CIImage {
        var out = RecipeRenderer.normalized(img)
        if let z = recipe.zoom { out = RecipeRenderer.zoomCrop(out, factor: z) }
        if let a = recipe.aspect { out = RecipeRenderer.crop(out, aspect: a) }
        recipe.zoom = nil
        recipe.aspect = nil
        return out
    }

    private static func jpeg(_ cg: CGImage, properties: [String: Any]) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
        var p = properties
        p[kCGImageDestinationLossyCompressionQuality as String] = 0.92
        CGImageDestinationAddImage(dest, cg, p as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }

    private func makeThumbnail(_ image: CIImage, size: CGFloat = 200) -> UIImage? {
        let s = size / max(image.extent.width, image.extent.height)
        let small = image.transformed(by: CGAffineTransform(scaleX: s, y: s))
        guard let cg = context.createCGImage(small, from: small.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}

/// Big picture with the other camera's picture as a rounded inset.
/// Used by the viewfinder and the photo, so both look the same.
enum DualComposer {
    static let widthShare: CGFloat = 0.337, marginShare: CGFloat = 0.026

    /// Where the small picture sits on the screen: 0…1 of the way from left to right and from top to bottom.
    static var place: CGPoint {
        get { placeLock.lock(); defer { placeLock.unlock() }; return _place }
        set { placeLock.lock(); _place = newValue; placeLock.unlock() }
    }
    private static let placeLock = NSLock()
    private static var _place: CGPoint = {
        guard let a = UserDefaults.standard.array(forKey: "dualPlace") as? [Double], a.count == 2 else { return CGPoint(x: 1, y: 0) }
        return CGPoint(x: min(max(a[0], 0), 1), y: min(max(a[1], 0), 1))
    }()

    /// `angle`: how the phone was held; the same spot of the screen is elsewhere in the photo when it is sideways.
    static func compose(back: CIImage, front: CIImage, heldAt angle: CGFloat = 90) -> CIImage {
        let b = RecipeRenderer.normalized(back)
        let f = RecipeRenderer.normalized(front)
        let e = b.extent
        let side = min(e.width, e.height)
        let k = side * widthShare / min(f.extent.width, f.extent.height)
        let w = f.extent.width * k, h = f.extent.height * k
        let margin = side * marginShare
        let p = place, at: CGPoint
        switch angle {
        case 180: at = CGPoint(x: 1 - p.y, y: p.x)
        case 270: at = CGPoint(x: 1 - p.x, y: 1 - p.y)
        case 0: at = CGPoint(x: p.y, y: 1 - p.x)
        default: at = p
        }
        let rect = CGRect(x: margin + (e.width - w - margin * 2) * at.x,
                          y: margin + (e.height - h - margin * 2) * (1 - at.y), width: w, height: h)
        guard let shape = shape(Int(w.rounded()), Int(h.rounded())) else { return b }
        let toRect = CGAffineTransform(scaleX: rect.width / shape.mask.extent.width, y: rect.height / shape.mask.extent.height)
            .concatenating(CGAffineTransform(translationX: rect.minX, y: rect.minY))
        let inset = f.transformed(by: CGAffineTransform(scaleX: k, y: k))
            .transformed(by: CGAffineTransform(translationX: rect.minX, y: rect.minY))
        let blend = CIFilter.blendWithAlphaMask()
        blend.inputImage = shape.line.transformed(by: toRect).composited(over: inset)
        blend.backgroundImage = b
        blend.maskImage = shape.mask.transformed(by: toRect)
        return (blend.outputImage ?? b).cropped(to: e)
    }

    private static var shapes: [Int: (mask: CIImage, line: CIImage)] = [:]
    private static let shapeLock = NSLock()

    /// Smooth corners like everywhere in iOS, and no frame: only a hair-thin shade along the edge.
    private static func shape(_ w: Int, _ h: Int) -> (mask: CIImage, line: CIImage)? {
        shapeLock.lock(); defer { shapeLock.unlock() }
        let key = w * 100_000 + h
        if let s = shapes[key] { return s }
        let r = CGRect(x: 0, y: 0, width: w, height: h), short = CGFloat(min(w, h))
        let path = Path(roundedRect: r, cornerRadius: short * 0.14, style: .continuous).cgPath
        func draw(_ paint: (CGContext) -> Void) -> CIImage? {
            guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            paint(c)
            return c.makeImage().map { CIImage(cgImage: $0) }
        }
        guard w > 4, h > 4,
              let mask = draw({ $0.addPath(path); $0.setFillColor(CGColor(gray: 1, alpha: 1)); $0.fillPath() }),
              let line = draw({
                  $0.addPath(path); $0.clip()
                  $0.addPath(path)
                  $0.setStrokeColor(CGColor(gray: 0, alpha: 0.25))
                  $0.setLineWidth(max(short * 0.0065, 1) * 2)       // the outer half is cut off
                  $0.strokePath()
              }) else { return nil }
        if shapes.count > 8 { shapes.removeAll() }
        shapes[key] = (mask, line)
        return shapes[key]
    }
}

extension CIContext {
    /// 10 bits per colour, so dark skies and sunsets stay smooth; 8 bits only when the phone can't.
    func heic(_ image: CIImage, _ space: CGColorSpace, _ options: [CIImageRepresentationOption: Any]) -> Data? {
        (try? heif10Representation(of: image, colorSpace: space, options: options))
            ?? heifRepresentation(of: image, format: .RGBA8, colorSpace: space, options: options)
    }
}
