import CoreImage
import Vision

/// Suggests looks that suit what the camera sees.
enum SceneLooks {
    static func info(_ found: [VNClassificationObservation], hasFace: Bool, image: CGImage) -> SceneInfo {
        var i = SceneInfo()
        for c in found where c.confidence > 0.12 { i.labels[c.identifier.lowercased()] = c.confidence }
        i.hasFace = hasFace
        i.brightness = brightness(image)
        return i
    }

    static func suggest(_ s: SceneInfo) -> [FilmLook] {
        /// Strongest label containing one of the words.
        func seen(_ words: String...) -> Double {
            Double(s.labels.filter { l in words.contains { l.key.contains($0) } }.map(\.value).max() ?? 0)
        }
        let dark = min(max((0.3 - s.brightness) / 0.2, 0), 1)
        let people = max(s.hasFace ? 1 : 0, 0.7 * seen("people", "adult", "child", "portrait"))
        let food = seen("food", "drink", "coffee", "dessert", "fruit", "tableware", "beverage")
        let nature = seen("plant", "tree", "flower", "forest", "grass", "mountain", "garden", "land")
        let water = seen("beach", "ocean", "water", "shore", "lake", "river")
        let sunset = seen("sunset", "sunrise")
        let city = seen("street", "building", "cityscape", "road", "vehicle", "structure", "sign")
        let night = max(dark, seen("night"))

        var v: [String: Double] = [:]
        v["portra_400"] = 1.0 * people + 0.35 * food + 0.2 * sunset
        v["nostalgic_neg"] = 0.55 * food + 0.5 * people + 0.45 * sunset
        v["gold_200"] = 0.9 * sunset + 0.6 * food + 0.3 * water
        v["velvia"] = 0.9 * nature + 0.7 * water + 0.55 * sunset
        v["classic_chrome"] = 0.8 * city + 0.25 * food
        v["classic_neg"] = 0.65 * city + 0.35 * nature
        v["cinestill_800t"] = 1.3 * night
        v["eterna"] = 0.5 * night + 0.3 * city
        v["ccd_2005"] = 0.5 * night * people + 0.25 * people
        v["acros"] = 0.3 * city
        // Warm daylight looks get muddy in the dark.
        for k in ["velvia", "gold_200", "portra_400"] { v[k]! *= 1 - 0.6 * night }
        let best = v.filter { $0.value > 0.2 }.sorted { $0.value > $1.value }.prefix(3).map { FilmLook.find($0.key) }
        return best.isEmpty ? ["classic_chrome", "portra_400"].map(FilmLook.find) : best
    }

    private static let context = CIContext(options: [.cacheIntermediates: false])

    private static func brightness(_ cg: CGImage) -> Double {
        let img = CIImage(cgImage: cg)
        guard let avg = CIFilter(name: "CIAreaAverage", parameters: [
            kCIInputImageKey: img, kCIInputExtentKey: CIVector(cgRect: img.extent)])?.outputImage else { return 0.5 }
        var px = [UInt8](repeating: 0, count: 4)
        context.render(avg, toBitmap: &px, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                       format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        return (0.2126 * Double(px[0]) + 0.7152 * Double(px[1]) + 0.0722 * Double(px[2])) / 255
    }

    /// Looks for a camera frame; calls back on the main thread.
    static func suggest(for frame: CIImage, completion: @escaping ([FilmLook]) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            var img = RecipeRenderer.normalized(frame)
            let k = 480 / max(img.extent.width, img.extent.height)
            img = RecipeRenderer.normalized(img.transformed(by: CGAffineTransform(scaleX: k, y: k)))
            guard let cg = context.createCGImage(img, from: img.extent) else { return }
            let handler = VNImageRequestHandler(cgImage: cg, options: [:])
            let classify = VNClassifyImageRequest(), faces = VNDetectFaceRectanglesRequest()
            try? handler.perform([classify])
            try? handler.perform([faces])
            let looks = suggest(info(classify.results ?? [], hasFace: !(faces.results ?? []).isEmpty, image: cg))
            DispatchQueue.main.async { completion(looks) }
        }
    }
}
