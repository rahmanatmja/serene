import AVFoundation
import CoreImage
import ImageIO
import UIKit

enum SaveMode: String, CaseIterable, Identifiable {
    case bake, editable
    var id: String { rawValue }
    var title: String { self == .bake ? "Bake" : "Editable" }
    var badge: String { self == .bake ? "BAKE" : "EDIT" }
}

enum CaptureError: LocalizedError {
    case noData, renderFailed
    var errorDescription: String? {
        switch self {
        case .noData: return "Foto gagal diambil"
        case .renderFailed: return "Gagal memproses foto"
        }
    }
}

/// Receives one capture (processed HEIC, plus an Apple ProRAW DNG when RAW is on),
/// applies the film look at full resolution and saves it.
/// Bake: only the filtered HEIC is stored (developed from the RAW when there is one).
/// Editable: the untouched original (HEIC or DNG) is stored with the recipe + a rendered JPEG.
final class PhotoCaptureProcessor: NSObject, AVCapturePhotoCaptureDelegate {
    private let recipe: FilmRecipe
    private let mode: SaveMode
    private let context: CIContext
    private let queue: DispatchQueue
    private let completion: (Result<UIImage, Error>) -> Void

    private var processedData: Data?
    private var rawData: Data?
    private var captureError: Error?

    init(recipe: FilmRecipe, mode: SaveMode, context: CIContext, queue: DispatchQueue,
         completion: @escaping (Result<UIImage, Error>) -> Void) {
        self.recipe = recipe
        self.mode = mode
        self.context = context
        self.queue = queue
        self.completion = completion
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error { captureError = error; return }
        if photo.isRawPhoto {
            rawData = photo.fileDataRepresentation()
        } else {
            processedData = photo.fileDataRepresentation()
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
                     error: Error?) {
        if let e = error ?? captureError, processedData == nil && rawData == nil {
            completion(.failure(e)); return
        }
        guard processedData != nil || rawData != nil else { completion(.failure(CaptureError.noData)); return }
        queue.async { self.process() }
    }

    private func process() {
        // Reference image: the processed photo, oriented upright.
        var processed: CIImage?
        if let d = processedData { processed = CIImage(data: d, options: [.applyOrientationProperty: true]) }

        // Develop from RAW when we have it (more highlight/shadow detail for the look).
        var image: CIImage?
        if let raw = rawData, let f = CIRAWFilter(imageData: raw, identifierHint: nil), var out = f.outputImage {
            if let p = processed, (p.extent.width > p.extent.height) != (out.extent.width > out.extent.height) {
                out = out.oriented(.right)
            }
            image = out
        }
        if image == nil { image = processed }
        guard var base = image else { completion(.failure(CaptureError.renderFailed)); return }
        base = base.transformed(by: CGAffineTransform(translationX: -base.extent.minX, y: -base.extent.minY))

        let look = FilmLook.find(recipe.lookID)
        let filtered = FilmPipeline.apply(base, look: look, settings: recipe.settings,
                                          grainSeed: CGFloat.random(in: 0...500))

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
            case .success: self.completion(.success(thumb))
            case .failure(let e): self.completion(.failure(e))
            }
        }

        switch mode {
        case .bake:
            guard let heic = context.heifRepresentation(of: final, format: .RGBA8, colorSpace: colorSpace, options: quality) else {
                completion(.failure(CaptureError.renderFailed)); return
            }
            PhotoLibrary.shared.saveBaked(heic, uti: "public.heic", completion: finish)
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

    private func makeThumbnail(_ image: CIImage) -> UIImage? {
        let s = 200 / max(image.extent.width, image.extent.height)
        let small = image.transformed(by: CGAffineTransform(scaleX: s, y: s))
        guard let cg = context.createCGImage(small, from: small.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
