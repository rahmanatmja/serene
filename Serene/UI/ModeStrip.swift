import SwiftUI

/// The modes in one row, the current one in the middle. Swipe the row or tap a name.
struct ModeStrip: View {
    let modes: [ShootMode]
    let selected: ShootMode
    let locked: Bool
    var pick: (ShootMode) -> Void

    @State private var widths: [ShootMode: CGFloat] = [:]
    @State private var drag: CGFloat = 0
    @State private var hover: ShootMode?
    private let gap: CGFloat = 20

    var body: some View {
        GeometryReader { g in
            HStack(spacing: gap) {
                ForEach(modes) { m in
                    Text(m.title)
                        .font(.system(size: 12, weight: .bold))
                        .kerning(1)
                        .foregroundStyle(m == (hover ?? selected) ? Color.yellow : .white.opacity(0.6))
                        .fixedSize()
                        .background(GeometryReader { t in Color.clear.preference(key: ModeWidths.self, value: [m: t.size.width]) })
                        .frame(height: g.size.height)
                        .contentShape(Rectangle().inset(by: -10))
                        .onTapGesture { choose(m) }
                        .accessibilityAddTraits(m == selected ? [.isButton, .isSelected] : .isButton)
                }
            }
            .fixedSize()
            .offset(x: g.size.width / 2 - centre(selected) + drag)
            .frame(width: g.size.width, height: g.size.height, alignment: .leading)
            .animation(.easeOut(duration: 0.22), value: selected)
        }
        .onPreferenceChange(ModeWidths.self) { widths = $0 }
        .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.14),
                                     .init(color: .black, location: 0.86), .init(color: .clear, location: 1)],
                             startPoint: .leading, endPoint: .trailing))
        .contentShape(Rectangle().inset(by: -12))
        .gesture(
            DragGesture(minimumDistance: 10)
                .onChanged { v in
                    guard !locked else { return }
                    drag = held(v.translation.width)
                    let m = nearest(drag)
                    if m != (hover ?? selected) { UISelectionFeedbackGenerator().selectionChanged() }
                    hover = m
                }
                .onEnded { v in
                    guard !locked else { return }
                    // A flick carries on a little.
                    let m = nearest(held(v.translation.width + (v.predictedEndTranslation.width - v.translation.width) * 0.35))
                    withAnimation(.easeOut(duration: 0.22)) { drag = 0 }
                    hover = nil
                    if m != selected { pick(m) }
                }
        )
        .opacity(locked ? 0.35 : 1)
    }

    private func choose(_ m: ShootMode) {
        guard !locked, m != selected else { return }
        UISelectionFeedbackGenerator().selectionChanged()
        pick(m)
    }

    /// Middle of a name, from the start of the row.
    private func centre(_ m: ShootMode) -> CGFloat {
        var x: CGFloat = 0
        for k in modes {
            let w = widths[k] ?? 60
            if k == m { return x + w / 2 }
            x += w + gap
        }
        return x / 2
    }

    /// The row stops (softly) at its ends.
    private func held(_ d: CGFloat) -> CGFloat {
        guard let a = modes.first, let b = modes.last else { return 0 }
        let most = centre(selected) - centre(a), least = centre(selected) - centre(b)
        if d > most { return most + (d - most) * 0.25 }
        if d < least { return least + (d - least) * 0.25 }
        return d
    }

    private func nearest(_ d: CGFloat) -> ShootMode {
        let x = centre(selected) - d
        return modes.min { abs(centre($0) - x) < abs(centre($1) - x) } ?? selected
    }
}

private struct ModeWidths: PreferenceKey {
    static let defaultValue: [ShootMode: CGFloat] = [:]
    static func reduce(value: inout [ShootMode: CGFloat], nextValue: () -> [ShootMode: CGFloat]) {
        value.merge(nextValue()) { $1 }
    }
}
