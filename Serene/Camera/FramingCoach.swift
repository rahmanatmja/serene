import CoreImage
import SwiftUI
import UIKit
import Vision

/// "Help me frame": looks at the viewfinder once, picks the best crop in it, then follows the subject
/// and tells you how to move until the shot matches. Runs fully on the phone (Vision).
final class FramingCoach: ObservableObject {
    enum Phase: Equatable { case off, analysing, guiding, aligned }

    @Published private(set) var phase: Phase = .off
    /// Suggested framing inside the visible picture, 0…1 from its top-left corner.
    @Published private(set) var box: CGRect?
    @Published private(set) var hint = ""
    @Published private(set) var icon = "sparkles"
    /// Zoom that would make the suggested framing fill the picture.
    @Published private(set) var zoom: CGFloat?

    private weak var camera: CameraModel?
    private let queue = DispatchQueue(label: "serene.coach", qos: .userInitiated)
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var timer: Timer?
    private var startedAt = Date()
    private var run = 0                 // main thread; results of an older run are ignored
    private var busy = false
    private var angle: CGFloat = 90
    // One instruction at a time — main thread.
    private enum Step { case sideways, updown, size, tilt }
    private var step: Step?
    private var direction: CGFloat = 0
    private var steady: CGRect?
    private var alignedSince: Date?

    // Tracking — queue only.
    private var plan: FramingPlan?
    private var sequence = VNSequenceRequestHandler()
    private var observation: VNDetectedObjectObservation?
    private var smooth: CGRect?
    private var lost = 0
    private var lastCrop: CGFloat = 1

    /// One look at the camera, taken on the main thread.
    private struct Sample {
        let frame: CIImage
        let aspect: Double
        let crop: CGFloat
        let zoom: CGFloat
        let angle: CGFloat
        let roll: Double
    }

    func toggle(_ camera: CameraModel) {
        if phase == .off { start(camera) } else { stop() }
    }

    func stop() {
        run += 1
        timer?.invalidate()
        timer = nil
        phase = .off
        box = nil
        zoom = nil
        step = nil
        steady = nil
        alignedSince = nil
        hint = ""
    }

    private func start(_ camera: CameraModel) {
        self.camera = camera
        guard let s = sample() else { return }
        run += 1
        let id = run
        phase = .analysing
        hint = L("Looking at the scene…")
        icon = "sparkles"
        startedAt = Date()
        angle = s.angle
        busy = false
        queue.async {
            guard let cg = self.picture(s) else { DispatchQueue.main.async { if id == self.run { self.stop() } }; return }
            let found = FramingAnalyzer.analyse(cg)
            self.plan = found.plan
            self.observation = found.plan.map { VNDetectedObjectObservation(boundingBox: Self.flip($0.subject)) }
            self.sequence = VNSequenceRequestHandler()
            self.smooth = found.plan?.subject
            self.lost = 0
            self.lastCrop = s.crop
            DispatchQueue.main.async {
                guard id == self.run else { return }
                if found.alreadyGood {
                    self.finish(L("Looks good — shoot"), icon: "checkmark.circle.fill", good: true)
                    return
                }
                guard found.plan != nil else {
                    self.finish(L("No clear subject. Point at something and try again."), icon: "questionmark.circle")
                    return
                }
                self.phase = .guiding
                self.timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.tick(id) }
            }
        }
    }

    /// Shows a last message, then switches off.
    private func finish(_ text: String, icon: String, good: Bool = false) {
        timer?.invalidate()
        timer = nil
        hint = text
        self.icon = icon
        box = nil
        zoom = nil
        phase = good ? .aligned : .guiding
        if good { UINotificationFeedbackGenerator().notificationOccurred(.success) }
        let id = run
        DispatchQueue.main.asyncAfter(deadline: .now() + (good ? 2.5 : 4)) { if id == self.run { self.stop() } }
    }

    private func sample() -> Sample? {
        guard let c = camera, let f = c.latestFrame else { return nil }
        let video = c.captureMode == .video
        let aspect = c.fullLayout ? c.screenAspect : (video ? 9.0 / 16.0 : c.ratio.value)
        return Sample(frame: f, aspect: aspect, crop: max(c.cropFactor, 1), zoom: c.zoomDisplay,
                      angle: c.captureAngle, roll: c.rollDegrees)
    }

    /// The visible part of the frame, upright and small.
    private func picture(_ s: Sample) -> CGImage? {
        var img = RecipeRenderer.crop(RecipeRenderer.normalized(s.frame), aspect: s.aspect)
        if s.crop > 1.01 { img = RecipeRenderer.zoomCrop(img, factor: Double(s.crop)) }
        img = CameraModel.turned(RecipeRenderer.normalized(img), heldAt: s.angle)
        let k = 640 / max(img.extent.width, img.extent.height)
        img = RecipeRenderer.normalized(img.transformed(by: CGAffineTransform(scaleX: k, y: k)))
        return context.createCGImage(img, from: img.extent.integral.intersection(img.extent))
    }

    private func tick(_ id: Int) {
        guard id == run, !busy, let s = sample() else { return }
        if s.angle != angle || Date().timeIntervalSince(startedAt) > 45 { stop(); return }
        busy = true
        queue.async {
            let state = self.follow(s)
            DispatchQueue.main.async {
                self.busy = false
                guard id == self.run else { return }
                switch state {
                case .some(let g): self.show(g, s)
                case .none:
                    self.finish(L("Lost the subject. Tap the wand to look again."), icon: "arrow.clockwise")
                }
            }
        }
    }

    /// Where the suggested framing is now. nil = subject lost. queue.
    private func follow(_ s: Sample) -> CGRect? {
        guard let plan, var obs = observation, let cg = picture(s) else { return nil }
        // Zoomed since the last look: the subject grew around the middle; tell the tracker.
        if abs(s.crop / lastCrop - 1) > 0.02 {
            let k = s.crop / lastCrop, r = Self.flip(obs.boundingBox)
            let moved = CGRect(x: 0.5 + (r.minX - 0.5) * k, y: 0.5 + (r.minY - 0.5) * k, width: r.width * k, height: r.height * k)
                .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            guard !moved.isNull, moved.width > 0.02, moved.height > 0.02 else { return nil }
            obs = VNDetectedObjectObservation(boundingBox: Self.flip(moved))
            sequence = VNSequenceRequestHandler()
            smooth = moved
            lastCrop = s.crop
        }
        let request = VNTrackObjectRequest(detectedObjectObservation: obs)
        request.trackingLevel = .accurate
        try? sequence.perform([request], on: cg)
        if let new = request.results?.first as? VNDetectedObjectObservation, new.confidence > 0.3 {
            observation = new
            lost = 0
            let r = Self.flip(new.boundingBox)
            if let o = smooth {
                let a: CGFloat = 0.45
                smooth = CGRect(x: o.minX + (r.minX - o.minX) * a, y: o.minY + (r.minY - o.minY) * a,
                                width: o.width + (r.width - o.width) * a, height: o.height + (r.height - o.height) * a)
            } else { smooth = r }
        } else {
            lost += 1
            if lost > 10 { return nil }
        }
        guard let now = smooth else { return nil }
        return plan.box(subjectNow: now)
    }

    /// One instruction at a time: it stays until that part is right, then comes the next one.
    private func show(_ raw: CGRect, _ s: Sample) {
        // Calm the box down; hand shake shouldn't move it.
        var b = raw
        if let o = steady {
            let a: CGFloat = 0.35
            b = CGRect(x: o.minX + (raw.minX - o.minX) * a, y: o.minY + (raw.minY - o.minY) * a,
                       width: o.width + (raw.width - o.width) * a, height: o.height + (raw.height - o.height) * a)
        }
        steady = b
        let dx = b.midX - 0.5, dy = b.midY - 0.5
        func off(_ st: Step) -> CGFloat {
            switch st {
            case .sideways: return abs(dx) / 0.05
            case .updown: return abs(dy) / 0.05
            case .size: return abs(b.width - 1) / 0.1
            case .tilt: return abs(s.roll) < 20 ? CGFloat(abs(s.roll)) / 2.5 : 0
            }
        }
        func way(_ st: Step) -> CGFloat {
            switch st {
            case .sideways: return dx < 0 ? -1 : 1
            case .updown: return dy < 0 ? -1 : 1
            default: return b.width < 1 ? -1 : 1
            }
        }

        // Matched: say so and keep saying so, unless you clearly move away.
        if let since = alignedSince {
            let away = max(off(.sideways), off(.updown), off(.size))
            if away < 3 {
                if Date().timeIntervalSince(since) > 6 { stop() }
                return
            }
            alignedSince = nil
            phase = .guiding
        }
        // Current instruction done (or overshot)? Something new only starts when it is clearly off.
        if let st = step, off(st) < 1 || (way(st) != direction && off(st) < 2.2) { step = nil }
        if step == nil {
            let order: [Step] = [.sideways, .updown, .size, .tilt]
            step = order.filter { off($0) > 1.6 }.max { off($0) < off($1) }
            if let st = step { direction = way(st) }
        } else if let st = step { direction = way(st) }

        guard let st = step else {
            alignedSince = Date()
            phase = .aligned
            box = CGRect(x: 0.02, y: 0.02, width: 0.96, height: 0.96)
            zoom = nil
            hint = L("That's it — shoot")
            icon = "checkmark.circle.fill"
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            return
        }
        box = Self.toScreen(b, angle: s.angle)
        zoom = st == .size && b.width < 0.9 ? s.zoom / b.width : nil
        switch st {
        case .sideways:
            hint = direction > 0 ? L("Move right") : L("Move left")
            icon = direction > 0 ? "arrow.right" : "arrow.left"
        case .updown:
            hint = direction > 0 ? L("Move down") : L("Move up")
            icon = direction > 0 ? "arrow.down" : "arrow.up"
        case .size:
            hint = direction > 0 ? L("Step back a little") : L("Get closer or zoom in")
            icon = direction > 0 ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
        case .tilt:
            hint = L("Straighten the phone")
            icon = "level"
        }
    }

    /// Vision counts y from the bottom.
    static func flip(_ r: CGRect) -> CGRect { CGRect(x: r.minX, y: 1 - r.maxY, width: r.width, height: r.height) }

    /// Upright picture → the portrait screen, for a phone held sideways.
    private static func toScreen(_ r: CGRect, angle: CGFloat) -> CGRect {
        switch angle {
        case 0: return CGRect(x: 1 - r.maxY, y: r.minX, width: r.height, height: r.width)
        case 180: return CGRect(x: r.minY, y: 1 - r.maxX, width: r.height, height: r.width)
        case 270: return CGRect(x: 1 - r.maxX, y: 1 - r.maxY, width: r.width, height: r.height)
        default: return r
        }
    }
}

/// The chosen framing, stored relative to the subject so it can be followed while the phone moves.
struct FramingPlan {
    let subject: CGRect     // in the analysed picture, top-left origin
    let crop: CGRect        // the best framing in that picture (same shape as the picture)

    func box(subjectNow s: CGRect) -> CGRect {
        let grow = sqrt((s.width * s.height) / max(subject.width * subject.height, 1e-6))
        let size = crop.width * grow
        // Where the subject's centre should be inside the framing.
        let ax = (subject.midX - crop.minX) / crop.width, ay = (subject.midY - crop.minY) / crop.height
        return CGRect(x: s.midX - ax * size, y: s.midY - ay * size, width: size, height: size)
    }
}

/// What Vision found in the scene (also used to suggest looks).
struct SceneInfo {
    var labels: [String: Float] = [:]
    var hasFace = false
    var brightness: Double = 0.5
}

enum FramingAnalyzer {
    private struct Subject {
        var rect: CGRect        // what to follow
        var keep: CGRect        // must not be cut
        var anchor: CGPoint     // the eye-catcher
        var isPerson: Bool
        var facing: CGFloat = 0 // -1 looks left … +1 looks right
    }

    /// `alreadyGood`: nothing found that is clearly better than the current framing.
    static func analyse(_ cg: CGImage) -> (plan: FramingPlan?, alreadyGood: Bool) {
        let handler = VNImageRequestHandler(cgImage: cg, options: [:])
        let faces = VNDetectFaceLandmarksRequest()
        let people = VNDetectHumanRectanglesRequest()
        people.upperBodyOnly = false
        let animals = VNRecognizeAnimalsRequest()
        let objects = VNGenerateObjectnessBasedSaliencyImageRequest()
        let attention = VNGenerateAttentionBasedSaliencyImageRequest()
        // One failing request must not take the others down.
        for r in [faces, people, animals, objects, attention] as [VNRequest] { try? handler.perform([r]) }

        let quality = aesthetics(cg)

        guard let subject = findSubject(faces.results ?? [], people.results ?? [], animals.results ?? [],
                                        objects.results?.first, attention.results?.first) else { return (nil, false) }

        let now = CGRect(x: 0, y: 0, width: 1, height: 1)
        var options: [(crop: CGRect, value: Double)] = [(now, value(now, subject))]
        // Same size, slightly moved camera.
        for dx in stride(from: -0.16, through: 0.16, by: 0.08) {
            for dy in stride(from: -0.16, through: 0.16, by: 0.08) where abs(dx) + abs(dy) > 0.01 {
                let r = now.offsetBy(dx: dx, dy: dy)
                options.append((r, value(r, subject) - 0.12 - 0.5 * hypot(dx, dy)))
            }
        }
        // Tighter framings inside the picture.
        for size in [0.86, 0.74, 0.64, 0.55] {
            for i in 0...6 {
                for j in 0...6 {
                    let r = CGRect(x: (1 - size) * Double(i) / 6, y: (1 - size) * Double(j) / 6, width: size, height: size)
                    options.append((r, value(r, subject) - 0.12 - 0.35 * (1 - size)))
                }
            }
        }
        // The best few by composition; the phone's photo-quality model has the last word where it exists.
        let inside = CGRect(x: -0.001, y: -0.001, width: 1.002, height: 1.002)
        var final = Array(options.sorted { $0.value > $1.value }.prefix(6))
        if !final.contains(where: { $0.crop == now }) { final.append(options[0]) }
        if let base = quality {
            for i in final.indices {
                let r = final[i].crop
                var q = base
                if r != now, inside.contains(r),
                   let part = cg.cropping(to: CGRect(x: r.minX * CGFloat(cg.width), y: r.minY * CGFloat(cg.height),
                                                     width: r.width * CGFloat(cg.width), height: r.height * CGFloat(cg.height))) {
                    q = aesthetics(part) ?? base
                }
                final[i].value += 0.5 * Double(q)
            }
        }
        guard let best = final.max(by: { $0.value < $1.value }) else { return (nil, false) }
        let current = final.first { $0.crop == now }?.value ?? options[0].value
        let shift = max(abs(best.crop.midX - 0.5), abs(best.crop.midY - 0.5))
        // Only bother you when it really makes a difference.
        if best.value - current < 0.2 || (shift < 0.07 && best.crop.width > 0.8) { return (nil, true) }
        return (FramingPlan(subject: subject.rect, crop: best.crop), false)
    }

    /// Composition value of a framing.
    private static func value(_ r: CGRect, _ s: Subject) -> Double {
        let a = CGPoint(x: (s.anchor.x - r.minX) / r.width, y: (s.anchor.y - r.minY) / r.height)
        // Subject cut off?
        let cut = s.keep.intersection(r)
        let whole = cut.isNull ? 0 : Double((cut.width * cut.height) / max(s.keep.width * s.keep.height, 1e-6))
        // On a third, or cleanly in the middle.
        let rows: [CGFloat] = s.isPerson ? [1.0 / 3] : [1.0 / 3, 2.0 / 3]
        var third = CGFloat.greatestFiniteMagnitude
        let columns: [CGFloat] = [1.0 / 3, 2.0 / 3]
        for x in columns {
            for y in rows { third = min(third, hypot(a.x - x, a.y - y)) }
        }
        let middle = hypot(a.x - 0.5, a.y - (s.isPerson ? 0.38 : 0.5))
        let place = max(exp(-pow(Double(third) / 0.13, 2)), 0.8 * exp(-pow(Double(middle) / 0.10, 2)))
        // Neither lost in the frame nor squeezed.
        let share = Double((s.rect.width * s.rect.height) / (r.width * r.height))
        let ideal = s.isPerson ? 0.07 : 0.24
        let size = exp(-pow(log(max(share, 1e-4) / ideal) / 1.1, 2))
        // Room in the direction the person looks.
        let room = Double(s.facing * (0.5 - a.x)) * 0.8
        return place + 0.6 * size + room - 1.6 * (1 - whole)
    }

    private static func findSubject(_ faces: [VNFaceObservation], _ people: [VNHumanObservation],
                                    _ animals: [VNRecognizedObjectObservation], _ objects: VNSaliencyImageObservation?,
                                    _ attention: VNSaliencyImageObservation?) -> Subject? {
        func area(_ r: CGRect) -> CGFloat { r.width * r.height }
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        if let main = faces.max(by: { area($0.boundingBox) < area($1.boundingBox) }) {
            // A group counts as one subject.
            let group = faces.filter { area($0.boundingBox) > area(main.boundingBox) * 0.45 }.map { FramingCoach.flip($0.boundingBox) }
            let rect = group.dropFirst().reduce(group[0]) { $0.union($1) }
            let head = rect.insetBy(dx: -rect.width * 0.25, dy: -rect.height * 0.4).intersection(unit)
            var facing: CGFloat = 0
            if group.count == 1, let lm = main.landmarks, let l = lm.leftEye, let r = lm.rightEye, let n = lm.nose {
                func mid(_ g: VNFaceLandmarkRegion2D) -> CGFloat {
                    g.normalizedPoints.map(\.x).reduce(0, +) / CGFloat(max(g.pointCount, 1))
                }
                let turn = mid(n) - (mid(l) + mid(r)) / 2
                facing = abs(turn) > 0.05 ? min(max(turn * 6, -1), 1) : 0
            }
            return Subject(rect: rect, keep: head, anchor: CGPoint(x: rect.midX, y: rect.midY - rect.height * 0.1),
                           isPerson: true, facing: facing)
        }
        if let p = people.filter({ $0.confidence > 0.5 }).max(by: { area($0.boundingBox) < area($1.boundingBox) }) {
            let r = FramingCoach.flip(p.boundingBox)
            return Subject(rect: r, keep: r, anchor: CGPoint(x: r.midX, y: r.midY), isPerson: false)
        }
        if let p = animals.max(by: { area($0.boundingBox) < area($1.boundingBox) }) {
            let r = FramingCoach.flip(p.boundingBox)
            return Subject(rect: r, keep: r, anchor: CGPoint(x: r.midX, y: r.midY), isPerson: false)
        }
        let things = (objects?.salientObjects ?? []).filter { $0.confidence > 0.3 && area($0.boundingBox) < 0.75 }
        let pick = things.max(by: { area($0.boundingBox) * CGFloat($0.confidence) < area($1.boundingBox) * CGFloat($1.confidence) })
            ?? attention?.salientObjects?.first
        guard let pick, area(pick.boundingBox) > 0.004 else { return nil }
        let r = FramingCoach.flip(pick.boundingBox).intersection(unit)
        return Subject(rect: r, keep: r, anchor: CGPoint(x: r.midX, y: r.midY), isPerson: false)
    }

    /// -1 … 1, iOS 18+.
    private static func aesthetics(_ cg: CGImage) -> Float? {
        guard #available(iOS 18.0, *) else { return nil }
        let r = VNCalculateImageAestheticsScoresRequest()
        try? VNImageRequestHandler(cgImage: cg, options: [:]).perform([r])
        return r.results?.first?.overallScore
    }
}
