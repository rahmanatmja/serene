import SwiftUI

/// Rule-of-thirds grid.
struct GridOverlay: View {
    var body: some View {
        GeometryReader { g in
            Path { p in
                for i in 1...2 {
                    let x = g.size.width * CGFloat(i) / 3
                    let y = g.size.height * CGFloat(i) / 3
                    p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: g.size.height))
                    p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: g.size.width, y: y))
                }
            }
            .stroke(Color.white.opacity(0.35), lineWidth: 0.6)
        }
        .allowsHitTesting(false)
    }
}

/// Dazz-style crop frame for digital zoom / ratio, with a focal-length label.
struct FrameOverlay: View {
    let rect: CGRect
    let label: String?

    var body: some View {
        GeometryReader { g in
            ZStack {
                // Gently dim what falls outside the shot.
                Path { p in
                    p.addRect(CGRect(origin: .zero, size: g.size))
                    p.addRoundedRect(in: rect, cornerSize: CGSize(width: 18, height: 18))
                }
                .fill(Color.black.opacity(0.22), style: FillStyle(eoFill: true))

                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(Color.white, lineWidth: 2.5)
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX, y: rect.midY)

                if let label {
                    Text(label)
                        .font(.system(size: 15, weight: .bold).monospacedDigit())
                        .foregroundStyle(.white)
                        .shadow(radius: 3)
                        .position(x: rect.midX, y: max(14, rect.minY - 18))
                }
            }
        }
        .allowsHitTesting(false)
        .animation(.easeOut(duration: 0.12), value: rect)
    }
}

/// Horizon level: the two side marks stay fixed as the reference; only the centre
/// line tilts with the phone, and everything turns yellow when level.
struct LevelOverlay: View {
    @ObservedObject var level: LevelMonitor

    var body: some View {
        let isLevel = abs(level.roll) < 1.0
        let color: Color = isLevel ? .yellow : .white.opacity(0.85)
        GeometryReader { g in
            if !level.isFlat {
                ZStack {
                    HStack(spacing: 0) {
                        Rectangle().fill(color).frame(width: g.size.width * 0.10, height: 1.5)
                        Spacer()
                        Rectangle().fill(color).frame(width: g.size.width * 0.10, height: 1.5)
                    }
                    .frame(width: g.size.width * 0.62)

                    Rectangle()
                        .fill(color)
                        .frame(width: g.size.width * 0.30, height: isLevel ? 2 : 1.5)
                        .rotationEffect(.degrees(isLevel ? 0 : -level.roll))
                        .animation(.easeOut(duration: 0.1), value: level.roll)
                }
                .frame(width: g.size.width, height: g.size.height)
            }
        }
        .allowsHitTesting(false)
    }
}

/// Focus square + AE/AF lock badge + exposure sun.
struct FocusIndicator: View {
    let point: CGPoint
    let locked: Bool
    let bias: Float
    let showBias: Bool

    var body: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 3)
                .stroke(Color.yellow, lineWidth: 1.3)
                .frame(width: 70, height: 70)
            if showBias || abs(bias) > 0.05 {
                VStack(spacing: 4) {
                    Image(systemName: "sun.max.fill").font(.system(size: 13))
                    Text(String(format: "%+.1f", bias)).font(.system(size: 10, weight: .semibold).monospacedDigit())
                }
                .foregroundStyle(Color.yellow)
                .offset(x: 78, y: 12)
            }
        }
        .frame(width: 70, height: 70)
        .position(point)
        .allowsHitTesting(false)
    }
}

struct ToastView: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.footnote.weight(.medium))
            .multilineTextAlignment(.center)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(.ultraThinMaterial, in: Capsule())
            .padding(.horizontal, 30)
    }
}

/// The name of the look, for a moment over the picture when another one is chosen.
struct LookNameTag: View {
    let look: FilmLook
    let presetID: String?
    @State private var shown: String?
    @State private var turn = 0

    private var name: String {
        presetID.flatMap { id in PresetStore.shared.presets.first { $0.id == id }?.name } ?? look.name
    }

    var body: some View {
        ZStack {
            if let shown {
                Text(shown)
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .minimumScaleFactor(0.7)
                    .shadow(color: .black.opacity(0.55), radius: 8)
                    .shadow(color: .black.opacity(0.5), radius: 1.5)
                    .padding(.horizontal, 30)
                    .transition(.opacity)
            }
        }
        .allowsHitTesting(false)
        .onChange(of: "\(look.id)|\(presetID ?? "")") { _, _ in
            turn += 1
            let mine = turn
            withAnimation(.easeOut(duration: 0.12)) { shown = name }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                if mine == turn { withAnimation(.easeIn(duration: 0.35)) { shown = nil } }
            }
        }
    }
}
