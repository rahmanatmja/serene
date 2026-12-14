import AVFoundation
import CoreImage
import ImageIO
import UIKit

enum CaptureError: LocalizedError {
    case noData, renderFailed
    var errorDescription: String? {
        switch self {
        case .noData: return "Foto gagal diambil"
        case .renderFailed: return "Gagal memproses foto"
        }
    }
}

/// Receives one photo, applies the film look at full resolution and saves it.
/// v0.1 = "Bake" mode: only the filtered photo is kept.
final class PhotoCaptureProcessor: NSObject, AVCapturePhotoCaptureDelegate {
    private let recipe: FilmRecipe
    private let context: CIContext
    private let queue: DispatchQueue
    private let completion: (Result<UIImage, Error>) -> Void

    init(recipe: FilmRecipe, context: CIContext, queue: DispatchQueue,
         completion: @escaping (Result<UIImage, Error>) -> Void) {
        self.recipe = recipe
        self.context = context
        self.queue = queue
        self.completion = completion
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error { completion(.failure(error)); return }
        guard let data = photo.fileDataRepresentation() else { completion(.failure(CaptureError.noData)); return }
        queue.async { self.process(data) }
    }

    private func process(_ data: Data) {
        guard var image = CIImage(data: data, options: [.applyOrientationProperty: true]) else {
            completion(.failure(CaptureError.renderFailed)); return
        }
        // Normalise origin after orientation is applied.
        image = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))

        let look = FilmLook.find(recipe.lookID)
        let output = FilmPipeline.apply(image, look: look, settings: recipe.settings,
                                        grainSeed: CGFloat.random(in: 0...500))

        // Keep EXIF etc., but orientation is now baked in.
        var props = image.properties
        props[kCGImagePropertyOrientation as String] = 1
        if var tiff = props[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
            tiff[kCGImagePropertyTIFFOrientation as String] = 1
            props[kCGImagePropertyTIFFDictionary as String] = tiff
        }
        let final = output.settingProperties(props)

        let colorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        let quality = [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.92]
        guard let heic = context.heifRepresentation(of: final, format: .RGBA8, colorSpace: colorSpace, options: quality) else {
            completion(.failure(CaptureError.renderFailed)); return
        }

        let thumb = makeThumbnail(output)
        PhotoSaver.save(heic, uti: "public.heic") { result in
            switch result {
            case .success: self.completion(.success(thumb ?? UIImage()))
            case .failure(let e): self.completion(.failure(e))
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
