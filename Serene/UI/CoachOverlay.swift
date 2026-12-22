import SwiftUI

/// Framing helper on the viewfinder: the suggested frame, what to do, and one-tap zoom / looks.
struct CoachOverlay: View {
    @ObservedObject var coach: FramingCoach
    @ObservedObject var camera: CameraModel
    /// The part of the viewfinder that ends up in the photo.
    let area: CGRect

    var body: some View {
        let done = coach.phase == .aligned
        ZStack(alignment: .top) {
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
                HStack(spacing: 8) {
                    if coach.phase == .analysing { ProgressView().tint(.white).controlSize(.small) }
                    else { Image(systemName: coach.icon).font(.system(size: 16, weight: .bold)) }
                    Text(coach.hint).font(.system(size: 16, weight: .semibold))
                }
                .foregroundStyle(done ? Color.black : .white)
                .padding(.horizontal, 14).padding(.vertical, 9)
                .background(Capsule().fill(done ? Color.green : .black.opacity(0.62)))
                .allowsHitTesting(false)

                HStack(spacing: 8) {
                    if let z = coach.zoom, coach.phase == .guiding {
                        Button { camera.setZoom(z) } label: {
                            Text(LF("Zoom to %dmm", Int((24 * z).rounded())))
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 12).frame(height: 32)
                                .background(Capsule().fill(Color.yellow))
                        }
                        .buttonStyle(.plain)
                    }
                    if let s = coach.score {
                        Text(LF("Scene score %d", s))
                            .font(.system(size: 11, weight: .medium).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.75))
                            .padding(.horizontal, 9).frame(height: 24)
                            .background(Capsule().fill(.black.opacity(0.45)))
                            .allowsHitTesting(false)
                    }
                }
                if !coach.looks.isEmpty && !camera.isRecording {
                    LookChips(looks: coach.looks, selected: camera.look.id) { camera.select($0) }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 58)
        }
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
