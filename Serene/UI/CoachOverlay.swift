import SwiftUI

/// Framing helper on the viewfinder: the suggested frame and one thing to do.
struct CoachOverlay: View {
    @ObservedObject var coach: FramingCoach
    @ObservedObject var camera: CameraModel
    /// The part of the viewfinder that ends up in the photo.
    let area: CGRect

    var body: some View {
        let done = coach.phase == .aligned
        ZStack(alignment: .top) {
            if let b = coach.subject {
                // What it thinks the photo is about; tap something else to change it.
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(.white.opacity(0.75), lineWidth: 1.2)
                    .frame(width: max(b.width * area.width, 1), height: max(b.height * area.height, 1))
                    .position(x: area.minX + b.midX * area.width, y: area.minY + b.midY * area.height)
                    .animation(.linear(duration: 0.12), value: b)
                    .allowsHitTesting(false)
            }
            if let b = coach.box {
                let r = CGRect(x: area.minX + b.minX * area.width, y: area.minY + b.minY * area.height,
                               width: b.width * area.width, height: b.height * area.height)
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(done ? Color.green : .yellow, style: StrokeStyle(lineWidth: done ? 4 : 2.5, dash: done ? [] : [9, 6]))
                    .frame(width: max(r.width, 1), height: max(r.height, 1))
                    .position(x: r.midX, y: r.midY)
                    .shadow(color: .black.opacity(0.4), radius: 2)
                    .animation(.linear(duration: 0.12), value: b)
                    .allowsHitTesting(false)
            }
            VStack(spacing: 8) {
                if coach.phase == .choosing { chooser }
                if let a = coach.advice { adviceCard(a) }
                if !coach.hint.isEmpty {
                HStack(spacing: 8) {
                    if coach.phase == .analysing { ProgressView().tint(.white).controlSize(.small) }
                    else { Image(systemName: coach.icon).font(.system(size: 16, weight: .bold)) }
                    Text(coach.hint).font(.system(size: 15, weight: .semibold)).multilineTextAlignment(.center)
                }
                .foregroundStyle(done ? Color.black : .white)
                .padding(.horizontal, 14).padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(done ? Color.green : .black.opacity(0.62)))
                .padding(.horizontal, 16)
                .allowsHitTesting(false)
                }
                if let n = coach.note {
                    Text(n).font(.system(size: 11, weight: .medium)).foregroundStyle(.white.opacity(0.85))
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Capsule().fill(.black.opacity(0.45)))
                        .allowsHitTesting(false)
                }
                if coach.phase == .guiding && coach.advice == nil {
                    Text(L("Wrong subject? Tap the right one."))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.85))
                        .shadow(color: .black.opacity(0.7), radius: 2)
                        .allowsHitTesting(false)
                }

                if let z = coach.zoom, coach.phase == .guiding, coach.advice?.focal == nil {
                    Button { camera.setZoom(z) } label: {
                        Text(LF("Zoom to %dmm", Int((24 * z).rounded())))
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 12).frame(height: 32)
                            .background(Capsule().fill(Color.yellow))
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 58)
        }
    }
}

extension CoachOverlay {
    private var chooser: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                choice(L("Ask Gemini"), "sparkles", main: true) { coach.choose(gemini: true) }
                choice(L("On the iPhone"), "iphone", main: false) { coach.choose(gemini: false) }
            }
            Text(L("Gemini gets one picture and uses one of today's requests."))
                .font(.system(size: 11, weight: .medium)).foregroundStyle(.white.opacity(0.75))
                .multilineTextAlignment(.center)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(.black.opacity(0.62)))
        .padding(.horizontal, 14)
    }

    private func choice(_ title: String, _ icon: String, main: Bool, _ action: @escaping () -> Void) -> some View {
        Button {
            UISelectionFeedbackGenerator().selectionChanged()
            action()
        } label: {
            Label(title, systemImage: icon)
                .font(.system(size: 14, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.8)
                .foregroundStyle(main ? Color.black : .white)
                .padding(.horizontal, 14).frame(height: 40)
                .background(Capsule().fill(main ? Color.yellow : .white.opacity(0.18)))
        }
        .buttonStyle(.plain)
    }

    private func adviceCard(_ a: FramingAdvice) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: a.good ? "checkmark.circle.fill" : "sparkles")
                    .foregroundStyle(a.good ? Color.green : .yellow)
                Text(a.summary).font(.system(size: 15, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            ForEach(Array(a.steps.enumerated()), id: \.offset) { i, step in
                HStack(alignment: .top, spacing: 8) {
                    Text("\(i + 1)").font(.system(size: 11, weight: .bold)).foregroundStyle(.black)
                        .frame(width: 18, height: 18).background(Circle().fill(Color.yellow))
                    Text(step).font(.system(size: 13, weight: .medium)).fixedSize(horizontal: false, vertical: true)
                }
            }
            if a.focal != nil || a.lookID != nil {
                HStack(spacing: 8) {
                    if let mm = a.focal, abs(CGFloat(mm) / 24 - camera.zoomDisplay) > 0.08, !camera.mainIsFront {
                        Button { camera.setZoom(CGFloat(mm) == 77 ? 3 : CGFloat(mm) == 13 ? 0.5 : CGFloat(mm) / 24) } label: {
                            Text(LF("Zoom to %dmm", mm))
                                .font(.system(size: 12, weight: .semibold)).foregroundStyle(.black)
                                .padding(.horizontal, 10).frame(height: 30)
                                .background(Capsule().fill(Color.yellow))
                        }
                        .buttonStyle(.plain)
                    }
                    if let id = a.lookID, !camera.isRecording {
                        LookChips(looks: [FilmLook.find(id)], selected: camera.look.id) { camera.select($0) }
                    }
                }
            }
        }
        .foregroundStyle(.white)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(.black.opacity(0.62)))
        .padding(.horizontal, 14)
        .contentShape(Rectangle())
        .onTapGesture { coach.stop() }
    }
}

/// 9:16: what Reels and TikTok cover with buttons and the caption (approximate, both apps together).
struct ReelsOverlay: View {
    var body: some View {
        GeometryReader { g in
            let w = g.size.width, h = g.size.height
            ZStack(alignment: .topLeading) {
                Path { p in
                    p.addRect(CGRect(x: 0, y: 0, width: w, height: h * 0.12))
                    p.addRect(CGRect(x: 0, y: h * 0.78, width: w, height: h * 0.22))
                    p.addRect(CGRect(x: w * 0.86, y: h * 0.45, width: w * 0.14, height: h * 0.33))
                }
                .fill(Color.red.opacity(0.13))
                Path { p in
                    // The free area.
                    p.move(to: CGPoint(x: 0, y: h * 0.12)); p.addLine(to: CGPoint(x: w, y: h * 0.12))
                    p.move(to: CGPoint(x: w, y: h * 0.45)); p.addLine(to: CGPoint(x: w * 0.86, y: h * 0.45))
                    p.addLine(to: CGPoint(x: w * 0.86, y: h * 0.78)); p.addLine(to: CGPoint(x: 0, y: h * 0.78))
                }
                .stroke(Color.white.opacity(0.7), style: StrokeStyle(lineWidth: 1, dash: [6, 5]))
            }
        }
        .allowsHitTesting(false)
    }
}

/// Small row of suggested looks.
struct LookChips: View {
    let looks: [FilmLook]
    let selected: String
    var pick: (FilmLook) -> Void

    var body: some View {
        HStack(spacing: 6) {
            ForEach(looks) { look in
                let on = look.id == selected
                Button {
                    UISelectionFeedbackGenerator().selectionChanged()
                    pick(look)
                } label: {
                    HStack(spacing: 6) {
                        LookIcon(look: look, size: 20)
                        Text(look.name).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                    }
                    .foregroundStyle(on ? Color.black : .white)
                    .padding(.leading, 5).padding(.trailing, 10).frame(height: 30)
                    .background(Capsule().fill(on ? Color.yellow : .black.opacity(0.5)))
                }
                .buttonStyle(.plain)
            }
        }
    }
}
