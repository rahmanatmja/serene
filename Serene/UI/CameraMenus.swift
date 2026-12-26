import SwiftUI

// MARK: - ••• popover (few big buttons, like Dazz)
struct MorePopover: View {
    @ObservedObject var camera: CameraModel
    @Binding var showGrid: Bool
    var openRatio: () -> Void
    var openModes: () -> Void
    var openSettings: () -> Void

    private var modeActive: Bool {
        camera.manualMode || camera.colorLock || (camera.captureMode == .photo
            ? RollStore.shared.active != nil
            : camera.antiFlicker || camera.autoZoom || camera.clipSeconds > 0)
    }

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 14) {
                round("grid", L("Grid"), on: showGrid) { showGrid.toggle() }
                if camera.livePhotoSupported && camera.captureMode == .photo {
                    round(camera.livePhoto ? "livephoto" : "livephoto.slash", "Live", on: camera.livePhoto) {
                        camera.livePhoto.toggle()
                    }
                }
                if camera.captureMode == .photo {
                    round("square.stack.3d.down.right",
                          camera.burstShots == 0 ? L("Burst") : "Burst \(camera.burstShots)",
                          on: camera.burstShots > 0) { camera.cycleBurst() }
                }
            }
            HStack(spacing: 14) {
                if camera.captureMode == .photo {
                    round("crop", L("Ratio & frame"), on: false, action: openRatio)
                }
                round("sparkles", L("Options"), on: modeActive, action: openModes)
                round("gearshape.fill", L("Settings"), on: false, action: openSettings)
            }
            if camera.captureMode == .photo {
                Button {
                    UISelectionFeedbackGenerator().selectionChanged()
                    camera.zoomStyle = camera.zoomStyle == .frame ? .full : .frame
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: camera.zoomStyle == .frame ? "viewfinder" : "plus.magnifyingglass")
                            .font(.system(size: 20))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(L("Zoom mode")).font(.system(size: 14, weight: .semibold))
                            Text(camera.zoomStyle == .frame ? L("Frame") : L("Zoom in"))
                                .font(.system(size: 13)).foregroundStyle(.white.opacity(0.65))
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 18)
                    .frame(height: 56)
                    .background(Capsule().fill(Color.black.opacity(0.35)))
                }
                .buttonStyle(.plain)
            }
        }
        .foregroundStyle(.white)
        .padding(18)
        .frame(width: 270)
        .background(RoundedRectangle(cornerRadius: 34, style: .continuous).fill(.ultraThinMaterial))
        .environment(\.colorScheme, .dark)
        .shadow(color: .black.opacity(0.35), radius: 18, y: 6)
    }

    private func round(_ icon: String, _ label: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button {
            UISelectionFeedbackGenerator().selectionChanged()
            action()
        } label: {
            VStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(on ? Color.black : .white)
                    .frame(width: 62, height: 62)
                    .background(Circle().fill(on ? Color.yellow : Color.black.opacity(0.35)))
                Text(label)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white.opacity(0.8))
                    .lineLimit(1).minimumScaleFactor(0.7)
                    .frame(width: 70)
            }
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Ratio, border and date stamp (bottom sheet with visual choices)
struct RatioSheet: View {
    @ObservedObject var camera: CameraModel
    @State private var editingText = false
    @State private var draft = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                section(L("Ratio")) {
                    HStack(spacing: 12) {
                        ForEach(AspectRatio.allCases) { r in
                            tile(selected: !camera.fullLayout && camera.ratio == r) {
                                camera.fullLayout = false
                                camera.ratio = r
                            } content: {
                                ratioShape(r.value).frame(height: 44)
                                Text(r.rawValue).font(.system(size: 14, weight: .semibold))
                            }
                        }
                        tile(selected: camera.fullLayout) {
                            camera.fullLayout = true
                        } content: {
                            Image(systemName: "iphone").font(.system(size: 30, weight: .light)).frame(height: 44)
                            Text(L("Screen")).font(.system(size: 14, weight: .semibold))
                        }
                    }
                }

                Divider().overlay(Color.white.opacity(0.1))

                section(L("Border")) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            tile(selected: camera.border == nil, width: 86) {
                                camera.border = nil
                            } content: {
                                Image(systemName: "nosign").font(.system(size: 26, weight: .light)).frame(height: 56)
                                Text(L("None")).font(.system(size: 12, weight: .semibold))
                            }
                            ForEach(FilmBorder.allCases) { b in
                                tile(selected: camera.border == b.rawValue, width: 86) {
                                    camera.border = b.rawValue
                                } content: {
                                    BorderThumb(border: b).frame(height: 56)
                                    Text(b.label).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                                }
                            }
                        }
                    }
                    if camera.border != nil {
                        checkRow(L("Print look and date on the border"), on: camera.borderInfo) { camera.borderInfo.toggle() }
                        Button {
                            draft = camera.borderCustomText
                            editingText = true
                        } label: {
                            HStack {
                                Image(systemName: "pencil")
                                Text(camera.borderCustomText.isEmpty ? L("Write your own text…") : camera.borderCustomText)
                                    .lineLimit(1)
                                Spacer()
                            }
                            .font(.system(size: 15))
                            .foregroundStyle(.white.opacity(0.85))
                        }
                    }
                }

                Divider().overlay(Color.white.opacity(0.1))

                section(L("Date stamp")) {
                    HStack(spacing: 12) {
                        tile(selected: !camera.dateStamp, width: 86) {
                            camera.dateStamp = false
                        } content: {
                            Image(systemName: "nosign").font(.system(size: 26, weight: .light)).frame(height: 44)
                        }
                        tile(selected: camera.dateStamp, width: 150) {
                            camera.dateStamp = true
                        } content: {
                            Text(DateStamp.text())
                                .font(.system(size: 20, weight: .semibold, design: .monospaced))
                                .foregroundStyle(Color(red: 1, green: 0.45, blue: 0.25))
                                .shadow(color: .orange.opacity(0.7), radius: 4)
                                .frame(height: 44)
                        }
                    }
                }
            }
            .padding(24)
        }
        .foregroundStyle(.white)
        .alert(L("Border text"), isPresented: $editingText) {
            TextField(L("Empty = look · date"), text: $draft)
            Button(L("Cancel"), role: .cancel) {}
            Button(L("Save")) { camera.borderCustomText = draft }
        }
    }

    private func section<C: View>(_ title: String, @ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.system(size: 20, weight: .semibold))
            c()
        }
    }

    private func tile<C: View>(selected: Bool, width: CGFloat? = nil, action: @escaping () -> Void,
                               @ViewBuilder content: () -> C) -> some View {
        Button {
            UISelectionFeedbackGenerator().selectionChanged()
            action()
        } label: {
            VStack(spacing: 6) { content() }
                .frame(width: width, height: 96)
                .frame(maxWidth: width == nil ? .infinity : nil)
                .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Color.white.opacity(0.1)))
                .overlay(alignment: .bottomTrailing) {
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 24))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.black, .white)
                            .offset(x: 6, y: 6)
                    }
                }
        }
        .buttonStyle(.plain)
    }

    private func ratioShape(_ r: Double) -> some View {
        let h: CGFloat = 40
        return RoundedRectangle(cornerRadius: 4).stroke(.white, lineWidth: 2)
            .frame(width: min(h * CGFloat(r), 44), height: min(h, 44 / CGFloat(r)))
    }

    private func checkRow(_ title: String, on: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: on ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 22))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(on ? Color.black : .white.opacity(0.4), on ? .white : .clear)
                Text(title).font(.system(size: 15)).foregroundStyle(.white.opacity(0.85))
                Spacer()
            }
        }
        .buttonStyle(.plain)
    }
}

/// Tiny drawing of each border style.
struct BorderThumb: View {
    let border: FilmBorder
    var body: some View {
        let photo = LinearGradient(colors: [Color(red: 0.5, green: 0.6, blue: 0.7), Color(red: 0.8, green: 0.6, blue: 0.4)],
                                   startPoint: .top, endPoint: .bottom)
        switch border {
        case .polaroid:
            VStack(spacing: 0) { photo.frame(width: 32, height: 32).padding([.top, .horizontal], 3); Spacer(minLength: 0) }
                .frame(width: 38, height: 48).background(Color(white: 0.95)).clipShape(RoundedRectangle(cornerRadius: 2))
        case .instax:
            VStack(spacing: 0) { photo.frame(width: 28, height: 36).padding(.top, 4); Spacer(minLength: 0) }
                .frame(width: 34, height: 52).background(Color.white).clipShape(RoundedRectangle(cornerRadius: 2))
        case .white:
            photo.frame(width: 34, height: 44).padding(2).background(Color.white)
        case .film35:
            VStack(spacing: 2) {
                HStack(spacing: 3) { ForEach(0..<6, id: \.self) { _ in Rectangle().fill(.white.opacity(0.8)).frame(width: 3, height: 3) } }
                photo.frame(width: 44, height: 30)
                HStack(spacing: 3) { ForEach(0..<6, id: \.self) { _ in Rectangle().fill(.white.opacity(0.8)).frame(width: 3, height: 3) } }
            }
            .padding(.vertical, 3).background(Color(red: 0.1, green: 0.08, blue: 0.06))
        case .info:
            VStack(spacing: 0) {
                photo.frame(width: 40, height: 34)
                HStack { Rectangle().fill(.black).frame(width: 12, height: 2); Spacer(); Rectangle().fill(.gray).frame(width: 10, height: 2) }
                    .padding(.horizontal, 3).frame(width: 40, height: 9).background(Color.white)
            }
        }
    }
}

// MARK: - Modes: special ways of shooting, each explained in one line
struct ModeSheet: View {
    @ObservedObject var camera: CameraModel
    var openRoll: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(L("Options")).font(.system(size: 20, weight: .semibold)).padding(.bottom, 4)
                if camera.captureMode == .photo { photoModes } else { videoModes }
                sharedModes
            }
            .padding(24)
        }
        .foregroundStyle(.white)
        // The camera is set for the whole clip.
        .disabled(camera.isRecording)
    }

    @ViewBuilder
    private var photoModes: some View {
        if camera.moonMode {
            row("cloud.moon", L("Clouds"), L("One longer photo as well, so the clouds around the moon show."),
                on: camera.moonClouds) { camera.moonClouds.toggle() }
        }
        if camera.panMode {
            row("wind", L("Motion") + ": 1/\(Int((1 / CameraModel.panShutters[camera.panLevel]).rounded()))",
                L("Tap to change: 1/30 gentle, 1/15 clear, 1/8 strong."), on: true) {
                camera.panLevel = (camera.panLevel + 1) % CameraModel.panShutters.count
            }
        }
        if !camera.moonMode && !camera.panMode && !camera.dualMode {
            row("sun.horizon", L("Silhouette"), L("Exposes for the sky, buildings and people turn dark. Tap the viewfinder to switch it off."),
                on: camera.silhouette) { camera.silhouette.toggle() }
        }
        row("film", L("Film roll"),
            RollStore.shared.active.map { LF("%d of %d shots taken", $0.shots.count, $0.size) }
                ?? L("Photos stay hidden until the roll is developed."),
            on: RollStore.shared.active != nil, action: openRoll)
    }

    @ViewBuilder
    private var videoModes: some View {
        if !camera.dualMode {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("Stabilisation")).font(.system(size: 16, weight: .semibold))
            Picker(L("Stabilisation"), selection: $camera.steady) {
                ForEach(CameraModel.Steady.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.white.opacity(0.06)))
        }
        VStack(alignment: .leading, spacing: 10) {
            Text(L("Video size")).font(.system(size: 16, weight: .semibold))
            Picker(L("Video size"), selection: $camera.smallVideo) {
                Text(L("High")).tag(false)
                Text(L("Small")).tag(true)
            }
            .pickerStyle(.segmented)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.white.opacity(0.06)))
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L("Microphone")).font(.system(size: 16, weight: .semibold))
                Spacer()
                Picker(L("Microphone"), selection: $camera.mic) {
                    ForEach(MicRoute.allCases) { Text($0.label).tag($0) }
                }
                .tint(.white)
            }
            Text(L("Bluetooth sounds like a phone call. A plugged-in microphone is clearer."))
                .font(.system(size: 12)).foregroundStyle(.white.opacity(0.6))
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.white.opacity(0.06)))
        if !camera.dualMode {
            row("lightbulb.led", L("Anti-flicker"), L("No bands or flicker under cafe LED lamps (50 Hz)."),
                on: camera.antiFlicker) { camera.antiFlicker.toggle() }
        }
        row("arrow.up.left.and.arrow.down.right", L("Auto zoom"), L("Zooms smoothly by itself while recording."),
            on: camera.autoZoom) { camera.autoZoom.toggle() }
        if camera.autoZoom { zoomOptions }
        VStack(alignment: .leading, spacing: 10) {
            Text(L("Clip length")).font(.system(size: 16, weight: .semibold))
            Picker(L("Clip length"), selection: $camera.clipSeconds) {
                Text(L("Free")).tag(0)
                ForEach([2, 3, 5, 10], id: \.self) { Text("\($0) s").tag($0) }
            }
            .pickerStyle(.segmented)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.white.opacity(0.06)))
    }

    @ViewBuilder
    private var sharedModes: some View {
        if camera.dualMode && camera.captureMode == .photo { dualOptions }
        row("dial.medium", L("Manual"), L("Set ISO, shutter, white balance and focus yourself."),
            on: camera.manualMode) { camera.manualMode.toggle() }
        row("lock.circle", L("Colour lock"), L("Keeps brightness and white balance the same between shots and clips."),
            on: camera.colorLock) { camera.colorLock.toggle() }
    }

    private var zoomOptions: some View {
        VStack(alignment: .leading, spacing: 10) {
            stops(L("From"), $camera.autoZoomFrom)
            stops(L("To"), $camera.autoZoomTo)
            HStack {
                Text(L("Duration")).font(.system(size: 14, weight: .medium)).frame(width: 60, alignment: .leading)
                Picker("", selection: $camera.autoZoomSeconds) {
                    ForEach([2.0, 3, 5, 8], id: \.self) { Text("\(Int($0)) s").tag($0) }
                }
                .pickerStyle(.segmented)
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.white.opacity(0.06)))
    }

    private func stops(_ title: String, _ value: Binding<Double>) -> some View {
        HStack {
            Text(title).font(.system(size: 14, weight: .medium)).frame(width: 60, alignment: .leading)
            Picker(title, selection: value) {
                ForEach([(0.5, "13"), (1.0, "24"), (1.5, "35"), (2.0, "50"), (3.0, "77")], id: \.0) { Text($0.1).tag($0.0) }
            }
            .pickerStyle(.segmented)
        }
    }

    private var dualOptions: some View {
        VStack(alignment: .leading, spacing: 10) {
            option(L("Take"), $camera.dualStep, L("Together"), L("One by one"))
            option(L("Viewfinder"), Binding(get: { !camera.dualShowBoth }, set: { camera.dualShowBoth = !$0 }),
                   L("Both"), L("Only one"))
            Text(camera.dualStep ? L("First press: the big picture, which then stays frozen. Second press: the small one.")
                                 : L("One press takes both at the same moment."))
                .font(.system(size: 12)).foregroundStyle(.white.opacity(0.55))
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.white.opacity(0.06)))
    }

    private func option(_ title: String, _ value: Binding<Bool>, _ off: String, _ on: String) -> some View {
        HStack {
            Text(title).font(.system(size: 14, weight: .medium)).frame(width: 84, alignment: .leading)
            Picker(title, selection: value) {
                Text(off).tag(false)
                Text(on).tag(true)
            }
            .pickerStyle(.segmented)
        }
    }

    fileprivate func row(_ icon: String, _ title: String, _ detail: String, on: Bool,
                     action: @escaping () -> Void) -> some View {
        Button {
            UISelectionFeedbackGenerator().selectionChanged()
            action()
        } label: {
            HStack(spacing: 14) {
                Image(systemName: icon)
                    .font(.system(size: 20))
                    .foregroundStyle(on ? Color.black : .white)
                    .frame(width: 48, height: 48)
                    .background(Circle().fill(on ? Color.yellow : Color.white.opacity(0.1)))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 16, weight: .semibold))
                    Text(detail).font(.system(size: 13)).foregroundStyle(.white.opacity(0.6))
                        .multilineTextAlignment(.leading)
                }
                Spacer()
                Image(systemName: on ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 22))
                    .foregroundStyle(on ? Color.yellow : .white.opacity(0.3))
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.white.opacity(0.06)))
        }
        .buttonStyle(.plain)
    }
}
