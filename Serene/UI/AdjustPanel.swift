import SwiftUI

struct AdjustPanel: View {
    @Binding var settings: FilmSettings
    var lookID: String
    var onReset: () -> Void
    /// Show the background-blur row (photo has depth / portrait mode is on).
    var showPortrait: Bool = false
    /// Called with a look made by "Save as look" (so the caller can switch to it).
    var onCreatedLook: ((FilmLook) -> Void)? = nil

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
            Row(id: "highlights", label: L("Highlights"), path: \.highlights, range: -1...1),
            Row(id: "shadows", label: L("Shadows"), path: \.shadows, range: -1...1),
            Row(id: "contrast", label: L("Contrast"), path: \.contrast, range: -1...1),
            Row(id: "curve", label: L("Curve"), path: nil, range: 0...1),
            Row(id: "temperature", label: L("Temp"), path: \.temperature, range: -1...1),
            Row(id: "saturation", label: L("Saturation"), path: \.saturation, range: -1...1),
            Row(id: "hsl", label: "HSL", path: nil, range: 0...1),
            Row(id: "split", label: L("Split tone"), path: nil, range: 0...1),
            Row(id: "clarity", label: L("Clarity"), path: \.clarity, range: -1...1),
            Row(id: "sharpen", label: L("Sharpen"), path: \.sharpen, range: 0...1),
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
    @State private var namingLook = false
    @State private var lookName = ""
    @State private var lookResult: String?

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
                        lookName = ""
                        namingLook = true
                    } label: {
                        Label(L("Save as look"), systemImage: "wand.and.stars")
                            .font(.system(size: 12, weight: .semibold))
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(Capsule().fill(Color.yellow.opacity(0.2)))
                            .foregroundStyle(.yellow)
                    }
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
                .contentShape(Rectangle())
                // Double-tap the slider to put it back to the look's value.
                .simultaneousGesture(TapGesture(count: 2).onEnded {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    withAnimation(.easeOut(duration: 0.15)) {
                        settings[keyPath: path] = FilmLook.find(lookID).defaults[keyPath: path]
                    }
                })
                .padding(.horizontal, 20)
            } else if row.id == "curve" {
                CurveEditor(values: $settings.curve)
            } else if row.id == "hsl" {
                HSLEditor(values: $settings.hsl)
            } else if row.id == "split" {
                SplitToneEditor(settings: $settings)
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
        .frame(height: ["curve", "hsl", "split"].contains(selected) ? 214 : 84, alignment: .top)
        .clipped()
        .animation(.easeOut(duration: 0.15), value: selected)
        .alert(L("Save preset"), isPresented: $naming) {
            TextField(L("Preset name"), text: $presetName)
            Button(L("Cancel"), role: .cancel) {}
            Button(L("Save")) {
                PresetStore.shared.addPreset(name: presetName, lookID: lookID, settings: settings)
            }
        } message: {
            Text(L("Saves the current look and all slider values."))
        }
        .alert(L("Save as look"), isPresented: $namingLook) {
            TextField(L("Look name"), text: $lookName)
            Button(L("Cancel"), role: .cancel) {}
            Button(L("Save")) {
                let base = FilmLook.find(lookID)
                let s = settings
                let name = lookName
                DispatchQueue.global(qos: .userInitiated).async {
                    let made = LookBuilder.save(name: name, base: base, settings: s)
                    DispatchQueue.main.async {
                        if let made {
                            lookResult = LF("\"%@\" added to your looks (Import tab).", made.name)
                            onCreatedLook?(made)
                        } else {
                            lookResult = L("Could not save the look.")
                        }
                    }
                }
            }
        } message: {
            Text(L("Colours (curve, HSL, split tone, contrast…) become a new LUT; grain and other effects stay adjustable."))
        }
        .alert(L("Save as look"), isPresented: Binding(get: { lookResult != nil }, set: { if !$0 { lookResult = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(lookResult ?? "") }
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

// MARK: - Curve (5 points)
struct CurveEditor: View {
    @Binding var values: [Double]
    private let labels = ["Blacks", "Shadows", "Mids", "Lights", "Whites"]

    var body: some View {
        HStack(alignment: .bottom, spacing: 14) {
            CurvePreview(values: values).frame(width: 92, height: 92)
            HStack(spacing: 6) {
                ForEach(0..<5, id: \.self) { i in
                    VStack(spacing: 4) {
                        VerticalSlider(value: Binding(get: { values[i] }, set: { values[i] = $0 }), range: -0.25...0.25)
                            .frame(width: 30, height: 96)
                        Text(L(labels[i])).font(.system(size: 9)).foregroundStyle(.white.opacity(0.7))
                            .lineLimit(1).minimumScaleFactor(0.7)
                    }
                }
            }
        }
        .padding(.horizontal, 16)
    }
}

struct CurvePreview: View {
    let values: [Double]
    var body: some View {
        GeometryReader { g in
            let w = g.size.width, h = g.size.height
            let pts = (0..<5).map { i -> CGPoint in
                let x = CGFloat(i) / 4
                return CGPoint(x: x * w, y: h - min(max(x + CGFloat(values[i]), 0), 1) * h)
            }
            ZStack {
                RoundedRectangle(cornerRadius: 8).fill(.white.opacity(0.06))
                Path { p in p.move(to: CGPoint(x: 0, y: h)); p.addLine(to: CGPoint(x: w, y: 0)) }
                    .stroke(.white.opacity(0.15), style: StrokeStyle(lineWidth: 1, dash: [3]))
                Path { p in
                    p.move(to: pts[0])
                    for i in 1..<5 {
                        let a = pts[i - 1], b = pts[i]
                        p.addQuadCurve(to: CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2), control: a)
                        if i == 4 { p.addLine(to: b) }
                    }
                }
                .stroke(Color.yellow, lineWidth: 2)
            }
        }
    }
}

struct VerticalSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    var body: some View {
        GeometryReader { g in
            let h = g.size.height
            let t = (value - range.lowerBound) / (range.upperBound - range.lowerBound)
            ZStack(alignment: .bottom) {
                Capsule().fill(.white.opacity(0.12)).frame(width: 4)
                Rectangle().fill(.white.opacity(0.3)).frame(width: 12, height: 1).offset(y: -h / 2)
                Circle().fill(abs(value) > 0.001 ? Color.yellow : .white).frame(width: 16, height: 16)
                    .offset(y: -CGFloat(t) * (h - 16))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                let t = 1 - min(max((v.location.y - 8) / (h - 16), 0), 1)
                value = range.lowerBound + Double(t) * (range.upperBound - range.lowerBound)
            })
            .onTapGesture(count: 2) { value = 0 }
        }
    }
}

// MARK: - HSL (8 colours × hue / saturation / luminance)
struct HSLEditor: View {
    @Binding var values: [Double]
    @State private var colour = 0
    static let colours: [(String, Color)] = [
        ("Red", .red), ("Orange", .orange), ("Yellow", .yellow), ("Green", .green),
        ("Aqua", .cyan), ("Blue", .blue), ("Purple", .purple), ("Magenta", .pink),
    ]

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                ForEach(0..<8, id: \.self) { i in
                    let edited = (0..<3).contains { abs(values[i * 3 + $0]) > 0.001 }
                    Circle().fill(Self.colours[i].1)
                        .frame(width: 26, height: 26)
                        .overlay(Circle().stroke(.white, lineWidth: colour == i ? 2.5 : 0))
                        .overlay(alignment: .topTrailing) {
                            if edited { Circle().fill(.white).frame(width: 6, height: 6) }
                        }
                        .onTapGesture { colour = i }
                }
            }
            row(L("Hue"), 0)
            row(L("Saturation"), 1)
            row(L("Luminance"), 2)
        }
        .padding(.horizontal, 18)
    }

    private func row(_ title: String, _ k: Int) -> some View {
        let idx = colour * 3 + k
        return HStack(spacing: 10) {
            Text(title).font(.system(size: 11)).frame(width: 74, alignment: .leading)
            Slider(value: Binding(get: { values[idx] }, set: { values[idx] = $0 }), in: -1...1)
                .tint(Self.colours[colour].1)
            Text("\(Int((values[idx] * 100).rounded()))")
                .font(.system(size: 11).monospacedDigit()).frame(width: 34, alignment: .trailing)
        }
        .foregroundStyle(.white)
    }
}

// MARK: - Split toning
struct SplitToneEditor: View {
    @Binding var settings: FilmSettings

    var body: some View {
        VStack(spacing: 8) {
            hueRow(L("Shadows"), hue: $settings.splitShadowHue, sat: $settings.splitShadowSat)
            hueRow(L("Highlights"), hue: $settings.splitHighHue, sat: $settings.splitHighSat)
            HStack(spacing: 10) {
                Text(L("Balance")).font(.system(size: 11)).frame(width: 74, alignment: .leading)
                Slider(value: $settings.splitBalance, in: -1...1).tint(.white)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 18)
    }

    private func hueRow(_ title: String, hue: Binding<Double>, sat: Binding<Double>) -> some View {
        VStack(spacing: 2) {
            HStack(spacing: 10) {
                Text(title).font(.system(size: 11, weight: .semibold)).frame(width: 74, alignment: .leading)
                ZStack {
                    LinearGradient(colors: (0...6).map { Color(hue: Double($0) / 6, saturation: 0.8, brightness: 1) },
                                   startPoint: .leading, endPoint: .trailing)
                        .frame(height: 6).clipShape(Capsule())
                    Slider(value: hue, in: 0...1).tint(.clear)
                }
                Circle().fill(Color(hue: hue.wrappedValue, saturation: max(sat.wrappedValue, 0.15), brightness: 1))
                    .frame(width: 18, height: 18)
            }
            HStack(spacing: 10) {
                Text(L("Amount")).font(.system(size: 10)).foregroundStyle(.white.opacity(0.6))
                    .frame(width: 74, alignment: .leading)
                Slider(value: sat, in: 0...1).tint(Color(hue: hue.wrappedValue, saturation: 0.7, brightness: 1))
                Color.clear.frame(width: 18, height: 1)
            }
        }
    }
}
