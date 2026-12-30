import SwiftUI
import AVFoundation

/// Small pictures of the film with the chosen piece on top: drag the ends, the piece (Live) or the white line.
struct VideoStrip: View {
    @ObservedObject var model: VideoFilterModel
    /// The seconds that are visible.
    let shown: ClosedRange<Double>
    @State private var grip: Grip?

    private enum Grip { case start, end, piece(Double), head }
    private let height: CGFloat = 52, bar: CGFloat = 14

    var body: some View {
        GeometryReader { g in
            let w = g.size.width
            let head = x(min(max(model.seconds, shown.lowerBound), shown.upperBound), w)
            ZStack(alignment: .topLeading) {
                Thumbs(source: model.source?.asset, shown: shown)
                    .frame(width: w, height: height)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                if model.output != .photo {
                    let a = x(max(model.span.lo, shown.lowerBound), w), b = x(min(model.span.hi, shown.upperBound), w)
                    Color.black.opacity(0.6).frame(width: max(a, 0), height: height)
                    Color.black.opacity(0.6).frame(width: max(w - b, 0), height: height).offset(x: b)
                    // Frame with the two ends outside the piece, so nothing of it is hidden.
                    RoundedRectangle(cornerRadius: 7, style: .continuous).fill(.yellow)
                        .frame(width: b - a + bar * 2, height: height + 6)
                        .mask {
                            ZStack {
                                Rectangle()
                                Rectangle().frame(width: max(b - a, 0), height: height).blendMode(.destinationOut)
                            }
                            .compositingGroup()
                        }
                        .overlay {
                            HStack {
                                Image(systemName: "chevron.compact.left").frame(width: bar)
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.compact.right").frame(width: bar)
                            }
                            .font(.system(size: 15, weight: .bold)).foregroundStyle(.black)
                        }
                        .offset(x: a - bar, y: -3)
                }
                Capsule().fill(.white).frame(width: 3, height: height + 12)
                    .shadow(color: .black.opacity(0.5), radius: 2)
                    .offset(x: head - 1.5, y: -6)
            }
            // A little more than the strip itself, for thumbs.
            .contentShape(Rectangle().inset(by: -22))
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { v in
                    if grip == nil {
                        grip = choose(v.startLocation.x, w)
                        model.pause()
                    }
                    let t = seconds(v.location.x, w)
                    switch grip {
                    case .start: model.moveStart(t)
                    case .end: model.moveEnd(t)
                    case .piece(let off): model.movePiece(t - off)
                    default: model.scrub(t)
                    }
                }
                .onEnded { _ in
                    var whole = false
                    if case .head = grip { whole = true }
                    grip = nil
                    // A new piece for a Live Photo plays at once: that is what it will look like.
                    if model.output == .live && !whole { model.playPiece() }
                })
        }
        .frame(height: height)
        .padding(.horizontal, 30)
        .padding(.vertical, 8)
    }

    private func x(_ t: Double, _ w: CGFloat) -> CGFloat {
        CGFloat((t - shown.lowerBound) / max(shown.upperBound - shown.lowerBound, 0.001)) * w
    }

    private func seconds(_ x: CGFloat, _ w: CGFloat) -> Double {
        shown.lowerBound + Double(min(max(x / max(w, 1), 0), 1)) * (shown.upperBound - shown.lowerBound)
    }

    private func choose(_ p: CGFloat, _ w: CGFloat) -> Grip {
        guard model.output != .photo else { return .head }
        let a = x(model.span.lo, w), b = x(model.span.hi, w), inside = min((b - a) / 4, 10)
        if p > a - 34 && p < a + inside { return .start }
        if p < b + 34 && p > b - inside { return .end }
        if model.output == .live { return .piece(seconds(p, w) - model.span.lo) }
        return .head
    }

    private struct Thumbs: View {
        let source: AVAsset?
        let shown: ClosedRange<Double>
        @State private var images: [Int: CGImage] = [:]
        private let count = 10

        var body: some View {
            HStack(spacing: 0) {
                ForEach(0..<count, id: \.self) { i in
                    Color.white.opacity(0.08)
                        .overlay { if let c = images[i] { Image(decorative: c, scale: 1).resizable().scaledToFill() } }
                        .clipped()
                }
            }
            .task(id: "\(shown)|\(source == nil)") {
                guard let source else { return }
                // Not while the overview is still being dragged.
                try? await Task.sleep(nanoseconds: 120_000_000)
                guard !Task.isCancelled else { return }
                let g = AVAssetImageGenerator(asset: source)
                g.appliesPreferredTrackTransform = true
                g.maximumSize = CGSize(width: 160, height: 160)
                let step = (shown.upperBound - shown.lowerBound) / Double(count)
                let gap = CMTime(seconds: step / 2, preferredTimescale: 600)
                g.requestedTimeToleranceBefore = gap
                g.requestedTimeToleranceAfter = gap
                for i in 0..<count {
                    if Task.isCancelled { return }
                    let t = CMTime(seconds: shown.lowerBound + (Double(i) + 0.5) * step, preferredTimescale: 600)
                    if let c = try? await g.image(at: t).image { images[i] = c }
                }
            }
        }
    }
}

/// Below the picture: which piece, which moment, and the sound.
struct VideoTimePanel: View {
    @ObservedObject var model: VideoFilterModel
    /// Start of the visible part when a Live Photo is taken from a long film.
    @State private var from = 0.0
    private let window = 15.0

    private var zoomed: Bool { model.output == .live && model.length > window * 1.2 }
    private var shown: ClosedRange<Double> {
        zoomed ? from...(from + window) : 0...max(model.length, 0.1)
    }

    var body: some View {
        VStack(spacing: 10) {
            if zoomed {
                HStack(spacing: 10) {
                    Text(L("Part of the video"))
                    Slider(value: Binding(get: { from }, set: { v in
                        from = v
                        model.pause()
                        model.movePiece(min(max(model.span.lo, v), v + window - model.span.duration))
                    }), in: 0...max(model.length - window, 0.1)).tint(.white)
                }
                .padding(.horizontal, 20)
            }
            VideoStrip(model: model, shown: shown)
            switch model.output {
            case .video:
                HStack {
                    step(model.span.lo) { model.moveStart(model.span.lo + $0) }
                    Spacer()
                    Text(seconds(model.span.duration)).foregroundStyle(.yellow)
                    Spacer()
                    step(model.span.hi) { model.moveEnd(model.span.hi + $0) }
                }
                .padding(.horizontal, 16)
                sound
            case .live:
                HStack(spacing: 10) {
                    Text(L("Still photo"))
                    Slider(value: Binding(get: { min(max(model.still, model.span.lo), model.span.hi) }, set: { model.pickStill($0) }),
                           in: model.span.lo...max(model.span.hi, model.span.lo + 0.01)).tint(.yellow)
                    Text(seconds(model.span.duration)).foregroundStyle(.yellow)
                }
                .padding(.horizontal, 20)
                sound
            case .photo:
                HStack(spacing: 26) {
                    arrow("chevron.left") { model.stepFrame(-1) }
                    Text("\(model.frame + 1) / \(model.frames)")
                    arrow("chevron.right") { model.stepFrame(1) }
                }
                Text(L("One picture at a time with the arrows."))
                    .foregroundStyle(.white.opacity(0.6))
            }
        }
        .font(.system(size: 13, weight: .medium).monospacedDigit())
        .padding(.vertical, 6)
        .onAppear(perform: centre)
        .onChange(of: model.output) { _, _ in centre() }
    }

    private func centre() {
        from = min(max(model.span.lo + model.span.duration / 2 - window / 2, 0), max(model.length - window, 0))
    }

    private var sound: some View {
        HStack(spacing: 10) {
            Button { model.volume = model.volume > 0 ? 0 : 1 } label: {
                Image(systemName: model.volume > 0 ? "speaker.wave.2.fill" : "speaker.slash.fill")
                    .foregroundStyle(model.volume > 0 ? .white : .yellow)
                    .frame(width: 34, height: 34)
            }
            .accessibilityLabel(L("Sound"))
            Slider(value: $model.volume, in: 0...1).tint(.white)
            Text("\(Int((model.volume * 100).rounded()))%").frame(width: 44, alignment: .trailing)
        }
        .padding(.horizontal, 20)
    }

    private func step(_ t: Double, _ move: @escaping (Double) -> Void) -> some View {
        HStack(spacing: 2) {
            arrow("chevron.left") { move(-0.1) }
            Text(seconds(t)).frame(minWidth: 50)
            arrow("chevron.right") { move(0.1) }
        }
    }

    private func arrow(_ icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 14, weight: .bold))
                .frame(width: 36, height: 34)
                .background(Capsule().fill(.white.opacity(0.12)))
        }
        .buttonRepeatBehavior(.enabled)
    }

    private func seconds(_ s: Double) -> String {
        let t = max(s, 0)
        return String(format: "%d:%04.1f", Int(t) / 60, (t.truncatingRemainder(dividingBy: 60) * 10).rounded(.down) / 10)
    }
}

/// Ratio and quarter turns.
struct VideoCropPanel: View {
    @ObservedObject var model: VideoFilterModel
    private let ratios: [(String, Double?)] = [("Original", nil), ("9:16", 9.0 / 16), ("4:5", 4.0 / 5), ("1:1", 1), ("3:4", 3.0 / 4), ("16:9", 16.0 / 9)]

    var body: some View {
        VStack(spacing: 16) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(ratios, id: \.0) { r in
                        let on = model.shape.aspect == r.1
                        Button { model.shape.aspect = r.1 } label: {
                            Text(r.1 == nil ? L("Original") : r.0)
                                .font(.system(size: 13, weight: .semibold))
                                .padding(.horizontal, 12).frame(height: 32)
                                .foregroundStyle(on ? Color.black : .white)
                                .background(Capsule().fill(on ? Color.yellow : Color.white.opacity(0.1)))
                        }
                    }
                }
                .padding(.horizontal, 16)
            }
            HStack(spacing: 28) {
                Button { model.shape.turns = (model.shape.turns + 1) % 4 } label: { Label(L("Rotate"), systemImage: "rotate.right") }
                Button { model.shape = VideoShape() } label: { Label(L("Reset"), systemImage: "arrow.counterclockwise") }
                    .disabled(model.shape == VideoShape())
            }
            .font(.system(size: 14, weight: .medium))
            Text(L("Drag the picture to move the crop, pinch to zoom."))
                .font(.system(size: 12)).foregroundStyle(.white.opacity(0.6))
        }
        .padding(.vertical, 12)
    }
}

/// The cut-out over the whole picture.
struct VideoCropOverlay: View {
    @ObservedObject var model: VideoFilterModel
    @State private var start: CGPoint?
    @State private var startZoom: Double?

    var body: some View {
        GeometryReader { g in
            let full = model.shape.turned(model.natural), k = min(g.size.width / max(full.width, 1), g.size.height / max(full.height, 1))
            let size = CGSize(width: full.width * k, height: full.height * k)
            let origin = CGPoint(x: (g.size.width - size.width) / 2, y: (g.size.height - size.height) / 2)
            let r = model.shape.rect(in: size)
            ZStack(alignment: .topLeading) {
                Path { p in
                    p.addRect(CGRect(origin: origin, size: size))
                    p.addRect(r.offsetBy(dx: origin.x, dy: origin.y))
                }
                .fill(Color.black.opacity(0.6), style: FillStyle(eoFill: true))
                Path { p in
                    let q = r.offsetBy(dx: origin.x, dy: origin.y)
                    for i in 1..<3 {
                        let x = q.minX + q.width * CGFloat(i) / 3, y = q.minY + q.height * CGFloat(i) / 3
                        p.move(to: CGPoint(x: x, y: q.minY)); p.addLine(to: CGPoint(x: x, y: q.maxY))
                        p.move(to: CGPoint(x: q.minX, y: y)); p.addLine(to: CGPoint(x: q.maxX, y: y))
                    }
                }
                .stroke(.white.opacity(0.6), lineWidth: 0.7)
                Path(r.offsetBy(dx: origin.x, dy: origin.y)).stroke(.white, lineWidth: 1.5)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 3)
                .onChanged { v in
                    if start == nil { start = CGPoint(x: model.shape.x, y: model.shape.y) }
                    guard let start else { return }
                    let roomX = size.width - r.width, roomY = size.height - r.height
                    if roomX > 1 { model.shape.x = min(max(start.x + v.translation.width / roomX, 0), 1) }
                    if roomY > 1 { model.shape.y = min(max(start.y + v.translation.height / roomY, 0), 1) }
                }
                .onEnded { _ in start = nil }
                .simultaneously(with: MagnifyGesture()
                    .onChanged { v in
                        if startZoom == nil { startZoom = model.shape.zoom }
                        model.shape.zoom = min(max((startZoom ?? 1) / v.magnification, 1), 4)
                    }
                    .onEnded { _ in startZoom = nil; start = nil }))
        }
    }
}
