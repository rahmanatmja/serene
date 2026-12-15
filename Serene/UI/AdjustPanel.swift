import SwiftUI

struct AdjustPanel: View {
    @Binding var settings: FilmSettings
    var lookID: String
    var onReset: () -> Void
    /// Show the background-blur row (photo has depth / portrait mode is on).
    var showPortrait: Bool = false

    private struct Row: Identifiable {
        let id: String
        let label: String
        let path: WritableKeyPath<FilmSettings, Double>?
        let range: ClosedRange<Double>
    }

    private var rows: [Row] {
        (showPortrait ? [Row(id: "portraitBlur", label: L("Background blur"), path: \.portraitBlur, range: 0...1)] : [])
        + [
            Row(id: "intensity", label: L("Look"), path: \.intensity, range: 0...1),
            Row(id: "exposure", label: L("Exposure"), path: \.exposure, range: -2...2),
            Row(id: "temperature", label: L("Temp"), path: \.temperature, range: -1...1),
            Row(id: "contrast", label: L("Contrast"), path: \.contrast, range: -1...1),
            Row(id: "saturation", label: L("Saturation"), path: \.saturation, range: -1...1),
            Row(id: "fade", label: L("Fade"), path: \.fade, range: 0...1),
            Row(id: "grain", label: L("Grain"), path: \.grain, range: 0...1),
            Row(id: "grainType", label: L("Grain type"), path: nil, range: 0...1),
            Row(id: "grainSize", label: L("Grain size"), path: \.grainSize, range: 0.5...2),
            Row(id: "grainColor", label: L("Grain colour"), path: \.grainColor, range: 0...1),
            Row(id: "halation", label: L("Halation"), path: \.halation, range: 0...1),
            Row(id: "vignette", label: L("Vignette"), path: \.vignette, range: 0...1),
            Row(id: "bloom", label: L("Bloom"), path: \.bloom, range: 0...1),
            Row(id: "lightLeak", label: L("Light leak"), path: \.lightLeak, range: 0...1),
            Row(id: "filmBurn", label: L("Film burn"), path: \.filmBurn, range: 0...1),
            Row(id: "dust", label: L("Dust"), path: \.dust, range: 0...1),
            Row(id: "scratches", label: L("Scratches"), path: \.scratches, range: 0...1),
        ]
    }

    @State private var selected = "intensity"
    @State private var naming = false
    @State private var presetName = ""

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
                    Button(L("Reset"), action: onReset)
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .foregroundStyle(.white.opacity(0.6))
                    Button {
                        presetName = ""
                        naming = true
                    } label: {
                        Label(L("Save preset"), systemImage: "plus.square.on.square")
                            .font(.system(size: 12, weight: .semibold))
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(Capsule().stroke(.white.opacity(0.3)))
                            .foregroundStyle(.white)
                    }
                }
                .padding(.horizontal, 16)
            }

            if let path = row.path {
                HStack(spacing: 12) {
                    Slider(value: Binding(
                        get: { settings[keyPath: path] },
                        set: { settings[keyPath: path] = $0 }
                    ), in: row.range)
                    .tint(.yellow)
                    Text(display(settings[keyPath: path], range: row.range, id: row.id))
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                        .frame(width: 44, alignment: .trailing)
                }
                .padding(.horizontal, 20)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(GrainType.allCases) { g in
                            let on = settings.grainType == g.rawValue
                            Button {
                                settings.grainType = g.rawValue
                            } label: {
                                Text(g.label)
                                    .font(.system(size: 12, weight: on ? .bold : .regular))
                                    .padding(.horizontal, 12).padding(.vertical, 7)
                                    .background(Capsule().fill(.white.opacity(on ? 0.2 : 0.06)))
                                    .foregroundStyle(on ? Color.yellow : .white)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                }
            }
        }
        .frame(height: 84)
        .alert(L("Save preset"), isPresented: $naming) {
            TextField(L("Preset name"), text: $presetName)
            Button(L("Cancel"), role: .cancel) {}
            Button(L("Save")) {
                PresetStore.shared.addPreset(name: presetName, lookID: lookID, settings: settings)
            }
        } message: {
            Text(L("Saves the current look and all slider values."))
        }
    }

    private func display(_ v: Double, range: ClosedRange<Double>, id: String) -> String {
        if id == "grainSize" { return String(format: "%.1f×", v) }
        if range.lowerBound < 0 {
            let n = Int((v / range.upperBound * 100).rounded())
            return n > 0 ? "+\(n)" : "\(n)"
        }
        return "\(Int((v * 100).rounded()))"
    }
}
