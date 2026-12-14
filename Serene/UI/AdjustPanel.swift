import SwiftUI

struct AdjustPanel: View {
    @Binding var settings: FilmSettings
    var onReset: () -> Void

    private struct Row: Identifiable {
        let id: String
        let label: String
        let path: WritableKeyPath<FilmSettings, Double>
        let range: ClosedRange<Double>
    }

    private let rows: [Row] = [
        Row(id: "intensity", label: "Look", path: \.intensity, range: 0...1),
        Row(id: "exposure", label: "Exposure", path: \.exposure, range: -2...2),
        Row(id: "temperature", label: "Temp", path: \.temperature, range: -1...1),
        Row(id: "contrast", label: "Contrast", path: \.contrast, range: -1...1),
        Row(id: "saturation", label: "Saturation", path: \.saturation, range: -1...1),
        Row(id: "fade", label: "Fade", path: \.fade, range: 0...1),
        Row(id: "grain", label: "Grain", path: \.grain, range: 0...1),
        Row(id: "halation", label: "Halation", path: \.halation, range: 0...1),
        Row(id: "vignette", label: "Vignette", path: \.vignette, range: 0...1),
        Row(id: "lightLeak", label: "Light leak", path: \.lightLeak, range: 0...1),
    ]

    @State private var selected = "intensity"

    var body: some View {
        let row = rows.first { $0.id == selected } ?? rows[0]
        VStack(spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(rows) { r in
                        Button {
                            selected = r.id
                        } label: {
                            Text(r.label)
                                .font(.system(size: 12, weight: r.id == selected ? .bold : .regular))
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .background(Capsule().fill(.white.opacity(r.id == selected ? 0.2 : 0.06)))
                                .foregroundStyle(r.id == selected ? Color.yellow : .white)
                        }
                    }
                    Button("Reset", action: onReset)
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .foregroundStyle(.white.opacity(0.6))
                }
                .padding(.horizontal, 16)
            }

            HStack(spacing: 12) {
                Slider(value: Binding(
                    get: { settings[keyPath: row.path] },
                    set: { settings[keyPath: row.path] = $0 }
                ), in: row.range)
                .tint(.yellow)
                Text(display(settings[keyPath: row.path], range: row.range))
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .frame(width: 40, alignment: .trailing)
            }
            .padding(.horizontal, 20)
        }
        .frame(height: 84)
    }

    private func display(_ v: Double, range: ClosedRange<Double>) -> String {
        if range.lowerBound < 0 {
            let n = Int((v / range.upperBound * 100).rounded())
            return n > 0 ? "+\(n)" : "\(n)"
        }
        return "\(Int((v * 100).rounded()))"
    }
}
