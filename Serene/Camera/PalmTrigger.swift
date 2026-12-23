import CoreImage
import Vision

/// Hands-free shutter: hold an open palm towards the camera for a moment.
final class PalmTrigger {
    private weak var camera: CameraModel?
    private let queue = DispatchQueue(label: "serene.palm", qos: .utility)
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var timer: Timer?
    private var busy = false
    private var seen = 0
    private var quietUntil = Date.distantPast

    func set(_ on: Bool, camera: CameraModel) {
        self.camera = camera
        timer?.invalidate()
        timer = nil
        seen = 0
        guard on else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in self?.look() }
    }

    private func look() {
        guard !busy, Date() > quietUntil, let c = camera, c.countdown == 0, let frame = c.latestFrame else { return }
        let frames = [frame, c.dualInset].compactMap { $0 }
        let angle = c.captureAngle
        busy = true
        queue.async {
            let palm = frames.contains { self.openPalm($0, angle: angle) }
            DispatchQueue.main.async {
                self.busy = false
                self.seen = palm ? self.seen + 1 : 0
                // Two looks in a row, so a passing hand doesn't count.
                if self.seen >= 2 {
                    self.seen = 0
                    self.quietUntil = Date().addingTimeInterval(5)
                    self.camera?.palmShutter()
                }
            }
        }
    }

    private func openPalm(_ frame: CIImage, angle: CGFloat) -> Bool {
        var img = CameraModel.turned(RecipeRenderer.normalized(frame), heldAt: angle)
        let k = 640 / max(img.extent.width, img.extent.height)
        img = img.transformed(by: CGAffineTransform(scaleX: k, y: k))
        guard let cg = context.createCGImage(img, from: img.extent.integral) else { return false }
        let request = VNDetectHumanHandPoseRequest()
        request.maximumHandCount = 2
        try? VNImageRequestHandler(cgImage: cg, options: [:]).perform([request])
        return (request.results ?? []).contains(where: Self.isOpen)
    }

    private static func isOpen(_ hand: VNHumanHandPoseObservation) -> Bool {
        guard let p = try? hand.recognizedPoints(.all), let wrist = p[.wrist], wrist.confidence > 0.4 else { return false }
        func far(_ j: VNRecognizedPoint) -> CGFloat { hypot(j.location.x - wrist.location.x, j.location.y - wrist.location.y) }
        let fingers: [(VNHumanHandPoseObservation.JointName, VNHumanHandPoseObservation.JointName)] = [
            (.indexTip, .indexPIP), (.middleTip, .middlePIP), (.ringTip, .ringPIP), (.littleTip, .littlePIP)]
        for (tip, pip) in fingers {
            guard let t = p[tip], let m = p[pip], t.confidence > 0.4, m.confidence > 0.4, far(t) > far(m) * 1.2 else { return false }
            // Pointing up, and close enough to be meant for the camera.
            guard t.location.y > wrist.location.y, far(t) > 0.1 else { return false }
        }
        return true
    }
}
