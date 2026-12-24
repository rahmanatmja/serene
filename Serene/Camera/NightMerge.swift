import CoreImage
import Vision

/// Night mode: aligns several handheld frames to the first and averages them (less noise, same detail). People and cars that moved stay as in the first frame.
enum NightMerge {
    static func merge(_ reference: CIImage, _ others: [CIImage]) -> CIImage {
        let ref = RecipeRenderer.normalized(reference)
        let e = ref.extent
        guard let still = FilmKernels.still, !others.isEmpty else { return ref }
        // Compared slightly blurred, so noise doesn't count as movement.
        let blur = Double(max(e.width, e.height)) / 900
        func soft(_ i: CIImage) -> CIImage { i.clampedToExtent().applyingGaussianBlur(sigma: blur).cropped(to: e) }
        let refSoft = soft(ref)
        // Alignment runs on small copies; the shift is scaled back up.
        let s = min(1, 1024 / max(e.width, e.height))
        let small = { (i: CIImage) in i.transformed(by: CGAffineTransform(scaleX: s, y: s)) }
        let refSmall = small(ref)

        var acc = ref
        var count = 1
        for o in others {
            var img = RecipeRenderer.normalized(o)
            if img.extent.size != e.size {
                img = img.transformed(by: CGAffineTransform(scaleX: e.width / img.extent.width,
                                                            y: e.height / img.extent.height))
            }
            let req = VNTranslationalImageRegistrationRequest(targetedCIImage: small(img), options: [:])
            try? VNImageRequestHandler(ciImage: refSmall, options: [:]).perform([req])
            guard let obs = req.results?.first as? VNImageTranslationAlignmentObservation else { continue }
            let t = obs.alignmentTransform
            // Skip frames that moved too much (blur / big shake).
            if abs(t.tx) / s > e.width * 0.05 || abs(t.ty) / s > e.height * 0.05 { continue }
            let aligned = img.transformed(by: CGAffineTransform(translationX: t.tx / s, y: t.ty / s))
                .clampedToExtent().cropped(to: e)
            count += 1
            if let next = still.apply(extent: e, arguments: [acc, aligned, refSoft, soft(aligned), Float(1.0 / Double(count))]) {
                acc = next
            }
        }
        return acc
    }
}
