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

/// Horizon level: a line that tilts with the phone and turns yellow when level.
struct LevelOverlay: View {
    @ObservedObject var level: LevelMonitor

    var body: some View {
        let isLevel = abs(level.roll) < 1.0
        GeometryReader { g in
            ZStack {
                if !level.isFlat {
                    HStack(spacing: 0) {
                        Rectangle().frame(width: g.size.width * 0.12, height: 1.5)
                        Spacer().frame(width: g.size.width * 0.06)
                        Rectangle().frame(width: g.size.width * 0.24, height: isLevel ? 2 : 1.2)
                        Spacer().frame(width: g.size.width * 0.06)
                        Rectangle().frame(width: g.size.width * 0.12, height: 1.5)
                    }
                    .foregroundStyle(isLevel ? Color.yellow : .white.opacity(0.85))
                    .rotationEffect(.degrees(isLevel ? 0 : -level.roll))
                    .animation(.easeOut(duration: 0.1), value: level.roll)
                }
            }
            .frame(width: g.size.width, height: g.size.height)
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
