import SwiftUI
import AVFoundation
import AVKit
import PhotosUI

enum ManualControl: String, CaseIterable, Identifiable {
    case iso = "ISO", shutter = "S", wb = "WB", focus = "MF"
    var id: String { rawValue }
}

/// Minimal camera screen: one rounded viewfinder card, one row of thin icons,
/// and thumbnail · shutter · look. Everything else lives in the ••• menu or the look drawer.
struct CameraScreen: View {
    @StateObject private var camera = CameraModel()
    @StateObject private var level = LevelMonitor()
    @AppStorage("showGrid") private var showGrid = false
    @AppStorage("showLevel") private var showLevel = false

    @State private var flash = false
    @State private var focusPoint: CGPoint?
    @State private var focusToken = 0
    @State private var draggingExposure = false
    @State private var showTemp = false
    @State private var showEV = false
    @State private var showSettings = false
    @State private var showGallery = false
    @State private var showLooks = false
    @State private var showQuick = false
    @State private var panelHeight: CGFloat = 400
    @State private var showRoll = false
    @ObservedObject private var rolls = RollStore.shared
    @State private var manualControl: ManualControl? = nil
    @State private var pressStart: Date?
    @State private var burstWork: DispatchWorkItem?
    @State private var pickerItem: PhotosPickerItem?
    @State private var importing: ImportedPhoto?
    @Environment(\.scenePhase) private var scenePhase

    /// Card shape: Frame style keeps the whole sensor (3:4) and shows the crop as a frame.
    private var cardAspect: CGFloat {
        if camera.captureMode == .video { return 9.0 / 16.0 }
        return camera.zoomStyle == .frame ? 3.0 / 4.0 : CGFloat(camera.ratio.value)

    }

    var body: some View {
        GeometryReader { root in
        ZStack {
            Color.black.ignoresSafeArea()

            if camera.fullLayout {
                // Edge-to-edge preview; controls float on top. The photo = what fills the screen.
                viewfinder(topInset: root.safeAreaInsets.top + 4, bottomInset: 210)
                    .ignoresSafeArea()
                VStack(spacing: 14) {
                    Spacer()
                    iconRow
                    bottomRow
                }
                .padding(.bottom, 8)
                .padding(.top, 40)
                .background(alignment: .bottom) {
                    LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .top, endPoint: .bottom)
                        .frame(height: 260)
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }
            } else {
                // Compact: card + icons + shutter row grouped together.
                VStack(spacing: 18) {
                    Spacer(minLength: 0)
                    viewfinder(topInset: 12, bottomInset: 14)
                        .aspectRatio(cardAspect, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                        .padding(.horizontal, 14)
                    iconRow
                    bottomRow
                    Spacer(minLength: 0)
                }
                .padding(.bottom, 6)
            }

            if showQuick {
                Color.black.opacity(0.35).ignoresSafeArea()
                    .onTapGesture { withAnimation(.easeOut(duration: 0.18)) { showQuick = false } }
                VStack {
                    // Scrolls only when the panel is taller than the screen, and never past its end.
                    ScrollView {
                        QuickPanel(camera: camera, showGrid: $showGrid, showLevel: $showLevel, openSettings: {
                            showQuick = false
                            showSettings = true
                        }, openRoll: {
                            showQuick = false
                            showRoll = true
                        })
                        .background(GeometryReader { g in
                            Color.clear.preference(key: PanelHeightKey.self, value: g.size.height)
                        })
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(height: min(panelHeight, root.size.height * 0.8))
                    .onPreferenceChange(PanelHeightKey.self) { panelHeight = $0 }
                    .padding(.top, root.safeAreaInsets.top + 8)
                    .padding(.horizontal, 12)
                    Spacer()
                }
                .ignoresSafeArea(edges: .top)
                .transition(.move(edge: .top).combined(with: .opacity))
            }

            HardwareShutter { if !showGallery && importing == nil { shoot() } }
                .frame(width: 1, height: 1)
                .allowsHitTesting(false)

            if let toast = camera.toast {
                ToastView(text: toast)
                    .onAppear {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { camera.toast = nil }
                    }
            }
        }
        .onAppear { updateScreenAspect(root) }
        .onChange(of: root.size) { _, _ in updateScreenAspect(root) }
        }
        .onAppear {
            camera.start()
            if showLevel { level.start() }
        }
        .onChange(of: showLevel) { _, on in if on { level.start() } else { level.stop() } }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active && camera.isRecording { camera.stopRecording() }
            if phase == .active && !showGallery && importing == nil { camera.start() }
            else if phase == .background { camera.stop() }
        }
        .onChange(of: pickerItem) { _, item in
            guard let item else { return }
            let uti = item.supportedContentTypes.first?.identifier ?? "public.jpeg"
            item.loadTransferable(type: Data.self) { result in
                DispatchQueue.main.async {
                    pickerItem = nil
                    if case .success(let data?) = result { importing = ImportedPhoto(data: data, uti: uti) }
                }
            }
        }
        .sheet(isPresented: $showLooks) {
            LookDrawer(camera: camera)
                .presentationDetents([.height(236)])
                .presentationDragIndicator(.visible)
                .presentationBackgroundInteraction(.enabled(upThrough: .height(236)))
                .presentationBackground(.ultraThinMaterial)
                .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showRoll) { RollSheet(camera: camera) }
        .sheet(isPresented: $showSettings) {
            SettingsSheet(camera: camera)
                .presentationDetents([.medium, .large])
        }
        .fullScreenCover(isPresented: $showGallery, onDismiss: { camera.start() }) {
            GalleryView { showGallery = false }
                .preferredColorScheme(.dark)
        }
        .fullScreenCover(item: $importing, onDismiss: { camera.refreshThumbnail() }) { photo in
            EditorView(source: .imported(photo.data, uti: photo.uti)) {}
        }
    }

    private func updateScreenAspect(_ g: GeometryProxy) {
        let w = g.size.width + g.safeAreaInsets.leading + g.safeAreaInsets.trailing
        let h = g.size.height + g.safeAreaInsets.top + g.safeAreaInsets.bottom
        if w > 0, h > 0 { camera.screenAspect = Double(w / h) }
    }

    // MARK: Viewfinder
    private func viewfinder(topInset: CGFloat, bottomInset: CGFloat) -> some View {
        GeometryReader { geo in
            let size = geo.size
            let frame = frameRect(in: size)
            ZStack {
                if camera.permission == .denied || camera.permission == .restricted {
                    VStack(spacing: 12) {
                        Text(L("Camera access denied")).font(.headline)
                        Text(L("Open Settings > Serene and allow Camera."))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(white: 0.08))
                } else {
                    FilmPreview(camera: camera)
                    CameraGestureLayer(
                        onTap: { p, s in
                            if showLooks { showLooks = false; return }
                            if showTemp || showEV { withAnimation { showTemp = false; showEV = false }; return }
                            focus(at: p, in: s, lock: false)
                        },
                        onLongPress: { p, s in focus(at: p, in: s, lock: true) },
                        onExposureDrag: { dy, began in
                            if began {
                                draggingExposure = true
                                if focusPoint == nil { focusPoint = CGPoint(x: size.width / 2, y: size.height / 2) }
                            }
                            focusToken += 1
                            camera.dragExposure(deltaY: dy, began: began)
                            scheduleFocusHide()
                        },
                        onPinch: { scale, began in camera.pinch(scale: scale, began: began) },
                        onPinchEnded: { camera.pinchEnded() },
                        onSwipe: { dir in
                            guard !camera.isRecording else { return }
                            UISelectionFeedbackGenerator().selectionChanged()
                            camera.stepLook(dir)
                        }
                    )
                }

                if let frame {
                    FrameOverlay(rect: frame, label: camera.cropFactor > 1.01 ? "\(camera.focalLength)mm" : nil)
                }
                if showGrid {
                    GridOverlay()
                        .frame(width: (frame ?? CGRect(origin: .zero, size: size)).width,
                               height: (frame ?? CGRect(origin: .zero, size: size)).height)
                        .position(x: (frame ?? CGRect(origin: .zero, size: size)).midX,
                                  y: (frame ?? CGRect(origin: .zero, size: size)).midY)
                }
                if showLevel { LevelOverlay(level: level) }

                if let ghost = camera.firstExposure {
                    Image(uiImage: ghost).resizable().scaledToFill()
                        .frame(width: size.width, height: size.height).clipped()
                        .opacity(0.4)
                        .allowsHitTesting(false)
                }

                if camera.captureMode == .video && camera.cinematic && camera.isLandscape {
                    // 2.39:1 in landscape = a tall strip in this portrait view.
                    let w = min(size.width, size.height / 2.39)
                    HStack(spacing: 0) {
                        Color.black.opacity(0.75)
                        Color.clear.frame(width: w)
                        Color.black.opacity(0.75)
                    }
                    .allowsHitTesting(false)
                }

                if camera.nightProgress > 0 {
                    VStack(spacing: 8) {
                        ProgressView().tint(.white)
                        Text(L("Hold still…")).font(.system(size: 14, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(18)
                    .background(RoundedRectangle(cornerRadius: 16).fill(.black.opacity(0.5)))
                    .allowsHitTesting(false)
                }

                if camera.isBursting {
                    Text("\(camera.burstCount)")
                        .font(.system(size: 44, weight: .semibold, design: .rounded).monospacedDigit())
                        .foregroundStyle(.white)
                        .shadow(radius: 6)
                        .allowsHitTesting(false)
                }

                if let p = focusPoint {
                    FocusIndicator(point: p, locked: camera.aeafLocked, bias: camera.exposureBias,
                                   showBias: draggingExposure)
                }

                if camera.isZooming && (camera.zoomStyle == .full || camera.captureMode == .video) {
                    Text("\(camera.focalLength)mm")
                        .font(.system(size: 15, weight: .bold).monospacedDigit())
                        .foregroundStyle(.white)
                        .shadow(radius: 3)
                        .allowsHitTesting(false)
                }

                if camera.countdown > 0 {
                    Text("\(camera.countdown)")
                        .font(.system(size: 96, weight: .thin, design: .rounded))
                        .foregroundStyle(.white)
                        .shadow(radius: 8)
                        .allowsHitTesting(false)
                }

                if camera.dateStamp && camera.captureMode == .photo {
                    let r = frame ?? CGRect(origin: .zero, size: size)
                    Text(DateStamp.text())
                        .font(.system(size: max(9, r.height * 0.028), weight: .semibold).monospacedDigit())
                        .foregroundStyle(Color(red: 1, green: 0.56, blue: 0.16).opacity(0.92))
                        .shadow(color: .orange.opacity(0.8), radius: 3)
                        .position(x: r.maxX - r.width * 0.2, y: r.maxY - min(r.width, r.height) * 0.06)
                        .allowsHitTesting(false)
                }

                topBar.padding(.top, topInset - 12)
                bottomPills.padding(.bottom, bottomInset - 14)

                Color.black.opacity(flash ? 0.85 : 0).allowsHitTesting(false)
            }
        }
    }

    /// The crop frame (ratio / full-screen shape + digital zoom), in Frame zoom style.
    private func frameRect(in size: CGSize) -> CGRect? {
        guard camera.captureMode == .photo, camera.zoomStyle == .frame, camera.border == nil else { return nil }
        if camera.cropFactor < 1.01 && (camera.fullLayout || camera.ratio == .r3x4) { return nil }
        let r = camera.fullLayout ? size.width / max(size.height, 1) : CGFloat(camera.ratio.value)
        var w = size.width, h = size.width / r
        if h > size.height { h = size.height; w = h * r }
        w /= camera.cropFactor
        h /= camera.cropFactor
        return CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h)
    }

    private var topBar: some View {
        VStack {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 5) {
                    if camera.aeafLocked { badge(L("AE/AF LOCK")) }
                    if let roll = rolls.active, camera.captureMode == .photo {
                        badge("🎞 \(roll.shots.count)/\(roll.size)")
                    }
                    if camera.doubleExposure { badge(camera.firstExposure == nil ? L("DOUBLE 1/2") : L("DOUBLE 2/2")) }
                    if camera.highRes && camera.captureMode == .photo && !camera.portraitMode { badge("48MP", dim: true) }
                    if camera.nightMode && camera.captureMode == .photo { badge(L("NIGHT"), dim: true) }
                    if camera.dualMode && camera.captureMode == .photo { badge(L("DUAL"), dim: true) }
                    if camera.portraitMode && camera.depthSupported && camera.captureMode == .photo { badge(L("PORTRAIT"), dim: true) }
                    if camera.cinematic && camera.captureMode == .video { badge(L("CINEMATIC"), dim: true) }
                    if let b = camera.border.flatMap(FilmBorder.init(rawValue:)), camera.captureMode == .photo {
                        badge(b.label.uppercased(), dim: true)
                    }
                    if camera.showHistogram && !camera.histogram.isEmpty {
                        HistogramView(bins: camera.histogram)
                            .frame(width: 96, height: 44)
                    }
                }
                Spacer()
                if camera.isRecording {
                    HStack(spacing: 5) {
                        Circle().fill(Color.red).frame(width: 7, height: 7)
                        Text(timeString(camera.recordingSeconds))
                            .font(.system(size: 13, weight: .semibold).monospacedDigit())
                    }
                    .padding(.horizontal, 9).padding(.vertical, 4)
                    .background(Capsule().fill(.black.opacity(0.45)))
                    .foregroundStyle(.white)
                }
                Spacer()
                Button {
                    withAnimation(.easeOut(duration: 0.18)) { showQuick.toggle() }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 34)
                        .background(Capsule().fill(.black.opacity(0.55)))
                        .overlay(Capsule().stroke(.white.opacity(0.25), lineWidth: 0.5))
                        .shadow(color: .black.opacity(0.5), radius: 4)
                        .contentShape(Rectangle())
                }
            }
            .padding(12)
            Spacer()
        }
    }

    private func badge(_ text: String, dim: Bool = false) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .bold))
            .padding(.horizontal, 7).padding(.vertical, 4)
            .background(Capsule().fill(dim ? Color.black.opacity(0.45) : Color.yellow))
            .foregroundStyle(dim ? Color.white : .black)
    }

    private var bottomPills: some View {
        VStack(spacing: 10) {
            Spacer()
            if camera.manualMode { manualBar }
            if showEV {
                HStack(spacing: 10) {
                    Text("−2").font(.system(size: 11, weight: .semibold))
                    Slider(value: Binding(
                        get: { Double(camera.exposureBias) },
                        set: { v in
                            let snapped = Float((v * 10).rounded() / 10)
                            if Int((snapped * 3).rounded()) != Int((camera.exposureBias * 3).rounded()) {
                                UISelectionFeedbackGenerator().selectionChanged()
                            }
                            camera.setExposureBias(abs(snapped) < 0.05 ? 0 : snapped)
                        }), in: -2...2)
                        .tint(.yellow)
                    Text("+2").font(.system(size: 11, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(Capsule().fill(.black.opacity(0.5)))
                .padding(.horizontal, 36)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
            if showTemp {
                HStack(spacing: 10) {
                    Image(systemName: "snowflake").font(.system(size: 12))
                    Slider(value: $camera.settings.temperature, in: -1...1)
                        .tint(.white)
                    Image(systemName: "sun.max").font(.system(size: 12))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(Capsule().fill(.black.opacity(0.5)))
                .padding(.horizontal, 36)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
            HStack(spacing: 8) {
                Button {
                    withAnimation(.easeOut(duration: 0.2)) { showTemp.toggle(); showEV = false }
                } label: {
                    pill(active: showTemp || abs(camera.settings.temperature) > 0.02) {
                        Image(systemName: "thermometer.medium").font(.system(size: 15, weight: .semibold))
                    }
                }
                if camera.lensPresets.count > 1 {
                    lensButtons
                }
                pill(wide: true, active: showEV, activeColor: .yellow) {
                    HStack(spacing: 6) {
                        Image(systemName: "plusminus.circle").font(.system(size: 14, weight: .semibold))
                        Text(abs(camera.exposureBias) < 0.05 ? "0" : String(format: "%+.1f", camera.exposureBias))
                            .font(.system(size: 15, weight: .semibold).monospacedDigit())
                    }
                }
                .onTapGesture { withAnimation(.easeOut(duration: 0.2)) { showEV.toggle(); showTemp = false } }
                .onLongPressGesture(minimumDuration: 0.5) {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    camera.resetExposure()
                }
            }
            .padding(.bottom, 14)
        }
    }

    // MARK: Lens buttons (.5 / 1 / 2 / 3)
    private var lensButtons: some View {
        let presets = camera.lensPresets
        let z = camera.zoomDisplay
        let active = presets.last { $0 <= z + 0.02 } ?? presets.first ?? 1
        return HStack(spacing: 2) {
            ForEach(presets, id: \.self) { p in
                let on = p == active
                Button { camera.setZoom(p) } label: {
                    Text(on ? zoomLabel(z, short: false) : zoomLabel(p, short: true))
                        .font(.system(size: on ? 13 : 11, weight: .bold).monospacedDigit())
                        .foregroundStyle(on ? Color.yellow : .white)
                        .frame(width: on ? 38 : 30, height: on ? 38 : 30)
                        .background(Circle().fill(.black.opacity(on ? 0.6 : 0.45)))
                }
            }
        }
        .padding(3)
        .background(Capsule().fill(.black.opacity(0.35)))
        .animation(.easeOut(duration: 0.15), value: active)
    }

    private func zoomLabel(_ z: CGFloat, short: Bool) -> String {
        let r = (z * 10).rounded() / 10
        var t = abs(r - r.rounded()) < 0.05 ? String(Int(r.rounded())) : String(format: "%.1f", r)
        if t.hasPrefix("0.") { t.removeFirst() }
        return short ? t : t + "×"
    }

    // MARK: Manual controls
    private var manualBar: some View {
        VStack(spacing: 8) {
            if let c = manualControl {
                manualSlider(c)
                    .padding(.horizontal, 14).padding(.vertical, 6)
                    .background(Capsule().fill(.black.opacity(0.5)))
                    .padding(.horizontal, 22)
            }
            HStack(spacing: 6) {
                ForEach(ManualControl.allCases) { c in
                    Button {
                        withAnimation(.easeOut(duration: 0.15)) { manualControl = manualControl == c ? nil : c }
                    } label: {
                        VStack(spacing: 1) {
                            Text(c.rawValue).font(.system(size: 9, weight: .bold))
                            Text(manualValue(c)).font(.system(size: 12, weight: .semibold).monospacedDigit())
                        }
                        .foregroundStyle(isManual(c) ? Color.yellow : .white)
                        .frame(width: 58, height: 38)
                        .background(RoundedRectangle(cornerRadius: 10).fill(.black.opacity(manualControl == c ? 0.65 : 0.4)))
                    }
                }
            }
        }
        .foregroundStyle(.white)
    }

    private func isManual(_ c: ManualControl) -> Bool {
        switch c {
        case .iso: return camera.manualISO != nil
        case .shutter: return camera.manualShutter != nil
        case .wb: return camera.manualKelvin != nil
        case .focus: return camera.manualFocus != nil
        }
    }

    private func manualValue(_ c: ManualControl) -> String {
        switch c {
        case .iso: return camera.manualISO.map { String(Int($0)) } ?? "A"
        case .shutter: return camera.manualShutter.map(shutterText) ?? "A"
        case .wb: return camera.manualKelvin.map { "\(Int($0 / 100) * 100)K" } ?? "A"
        case .focus: return camera.manualFocus.map { String(format: "%.2f", $0) } ?? "A"
        }
    }

    private func shutterText(_ s: Double) -> String {
        s >= 0.5 ? String(format: "%.1f\"", s) : "1/\(Int((1 / s).rounded()))"
    }

    @ViewBuilder
    private func manualSlider(_ c: ManualControl) -> some View {
        HStack(spacing: 10) {
            Button { setAuto(c) } label: {
                Text("A").font(.system(size: 13, weight: .bold))
                    .foregroundStyle(isManual(c) ? Color.white : .black)
                    .frame(width: 28, height: 28)
                    .background(Circle().fill(isManual(c) ? Color.white.opacity(0.15) : .yellow))
            }
            switch c {
            case .iso:
                let r = camera.isoRange
                Slider(value: Binding(
                    get: { Double(log2(camera.manualISO ?? camera.liveISO)) },
                    set: { camera.manualISO = Float(pow(2, $0)).rounded() }),
                       in: Double(log2(r.lowerBound))...Double(log2(r.upperBound)))
            case .shutter:
                let r = camera.shutterRange
                Slider(value: Binding(
                    get: { log2(camera.manualShutter ?? camera.liveShutter) },
                    set: { camera.manualShutter = pow(2, $0) }),
                       in: log2(r.lowerBound)...log2(r.upperBound))
            case .wb:
                Slider(value: Binding(
                    get: { Double(camera.manualKelvin ?? 5500) },
                    set: { camera.manualKelvin = Float($0) }), in: 2500...10000)
            case .focus:
                Image(systemName: "camera.macro").font(.system(size: 12))
                Slider(value: Binding(
                    get: { Double(camera.manualFocus ?? 0.5) },
                    set: { camera.manualFocus = Float($0) }), in: 0...1)
                Image(systemName: "mountain.2").font(.system(size: 12))
            }
        }
        .tint(.yellow)
    }

    private func setAuto(_ c: ManualControl) {
        switch c {
        case .iso: camera.manualISO = nil
        case .shutter: camera.manualShutter = nil
        case .wb: camera.manualKelvin = nil
        case .focus: camera.manualFocus = nil
        }
    }

    private func pill<Content: View>(wide: Bool = false, active: Bool = false, activeColor: Color = .white,
                                     @ViewBuilder _ content: () -> Content) -> some View {
        content()
            .foregroundStyle(active ? Color.black : .white)
            .frame(minWidth: 44, minHeight: 40)
            .padding(.horizontal, wide ? 12 : 2)
            .background(Capsule().fill(active ? activeColor : Color.black.opacity(0.5)))
            .overlay(Capsule().stroke(.white.opacity(active ? 0 : 0.18), lineWidth: 0.5))
    }

    private func focus(at p: CGPoint, in size: CGSize, lock: Bool) {
        draggingExposure = false
        focusPoint = p
        focusToken += 1
        let device = devicePoint(p, in: size)
        if lock { camera.lockFocusExposure(at: device) } else { camera.focus(at: device) }
        scheduleFocusHide()
    }

    /// Maps a point in the (aspect-filled) viewfinder to the camera's landscape sensor coordinates.
    private func devicePoint(_ p: CGPoint, in size: CGSize) -> CGPoint {
        let frameAspect: CGFloat = camera.captureMode == .video ? 9.0 / 16.0 : 3.0 / 4.0
        let s = max(size.width / frameAspect, size.height)
        let dw = frameAspect * s, dh = s
        let px = (p.x + (dw - size.width) / 2) / dw
        let py = (p.y + (dh - size.height) / 2) / dh
        return camera.position == .front ? CGPoint(x: py, y: px) : CGPoint(x: py, y: 1 - px)
    }

    private func scheduleFocusHide() {
        let token = focusToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            if token == focusToken && !camera.aeafLocked {
                withAnimation { focusPoint = nil; draggingExposure = false }
            }
        }
    }

    private func timeString(_ s: Int) -> String {
        String(format: "%02d:%02d", s / 60, s % 60)
    }

    // MARK: Icon row
    private var iconRow: some View {
        HStack(spacing: 0) {
            PhotosPicker(selection: $pickerItem, matching: .images, photoLibrary: .shared()) {
                icon("photo.badge.plus")
            }
            Button { camera.cycleTimer() } label: {
                ZStack(alignment: .topTrailing) {
                    icon("timer", on: camera.timerSeconds > 0)
                    if camera.timerSeconds > 0 {
                        Text("\(camera.timerSeconds)")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.black)
                            .padding(3)
                            .background(Circle().fill(Color.yellow))
                            .offset(x: -14, y: -2)
                    }
                }
            }
            .disabled(camera.captureMode != .photo)
            Button { camera.cycleBurst() } label: {
                ZStack(alignment: .topTrailing) {
                    icon("square.stack.3d.down.right", on: camera.burstShots > 0)
                    if camera.burstShots > 0 {
                        Text("\(camera.burstShots)")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.black)
                            .padding(3)
                            .background(Circle().fill(Color.yellow))
                            .offset(x: -12, y: -2)
                    }
                }
            }
            .disabled(camera.captureMode != .photo)
            if camera.livePhotoSupported {
                Button {
                    camera.livePhoto.toggle()
                    camera.toast = camera.livePhoto ? L("Live Photo on") : L("Live Photo off")
                } label: {
                    icon(camera.livePhoto ? "livephoto" : "livephoto.slash", on: camera.livePhoto)
                }
                .disabled(camera.captureMode != .photo)
            }
            Button {
                camera.cycleFlash()
                camera.toast = L(flashName)
            } label: {
                icon(flashIcon, on: camera.flashMode != .off)
            }
            .disabled(!camera.flashSupported || camera.captureMode != .photo)
            Button {
                camera.setCaptureMode(camera.captureMode == .photo ? .video : .photo)
            } label: {
                icon(camera.captureMode == .photo ? "video" : "camera", on: camera.captureMode == .video)
            }
            .disabled(camera.isRecording)
            Button { camera.flipCamera() } label: {
                icon("arrow.triangle.2.circlepath")
            }
            .disabled(camera.isRecording)
        }
        .padding(.horizontal, 20)
    }

    private func icon(_ name: String, on: Bool = false) -> some View {
        Image(systemName: name)
            .font(.system(size: 21, weight: .light))
            .foregroundStyle(on ? Color.yellow : .white)
            .frame(maxWidth: .infinity, minHeight: 40)
    }

    private var flashIcon: String {
        switch camera.flashMode {
        case .auto: return "bolt.badge.automatic"
        case .on: return "bolt.fill"
        default: return "bolt.slash"
        }
    }

    private var flashName: String {
        switch camera.flashMode {
        case .auto: return "Flash auto"
        case .on: return "Flash on"
        default: return "Flash off"
        }
    }

    // MARK: Bottom row
    private var bottomRow: some View {
        HStack {
            Group {
                if let roll = rolls.active, camera.captureMode == .photo {
                    // Film loaded: show the canister and counter instead of the last photo.
                    ZStack {
                        Color(red: 0.16, green: 0.13, blue: 0.1)
                        VStack(spacing: 1) {
                            Image(systemName: "film").font(.system(size: 18))
                            Text("\(roll.size - roll.shots.count)")
                                .font(.system(size: 12, weight: .bold).monospacedDigit())
                        }
                        .foregroundStyle(Color(red: 1, green: 0.75, blue: 0.35))
                    }
                } else if let thumb = camera.lastThumbnail {
                    Image(uiImage: thumb).resizable().scaledToFill()
                } else {
                    Color.white.opacity(0.08)
                }
            }
            .frame(width: 60, height: 60)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .onTapGesture {
                guard !camera.isRecording else { return }
                camera.stop()
                showGallery = true
            }

            Spacer()

            ZStack {
                Circle().stroke(.white, lineWidth: 4).frame(width: 78, height: 78)
                if camera.captureMode == .video {
                    RoundedRectangle(cornerRadius: camera.isRecording ? 6 : 32)
                        .fill(Color.red)
                        .frame(width: camera.isRecording ? 30 : 64, height: camera.isRecording ? 30 : 64)
                        .animation(.easeOut(duration: 0.2), value: camera.isRecording)
                } else {
                    Circle().fill(camera.isCapturing || camera.isBursting ? Color.gray : .white).frame(width: 64, height: 64)
                    if camera.countdown > 0 {
                        Image(systemName: "xmark").font(.system(size: 20, weight: .bold)).foregroundStyle(.black)
                    }
                }
            }
            .frame(width: 84, height: 84)
            .contentShape(Circle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in shutterDown() }
                    .onEnded { _ in shutterUp() }
            )

            Spacer()

            Button { showLooks = true } label: {
                VStack(spacing: 5) {
                    LookSwatch(look: camera.look)
                        .frame(width: 60, height: 60)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    Text(camera.look.name)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.8))
                        .lineLimit(1)
                        .frame(maxWidth: 70)
                }
            }
        }
        .padding(.horizontal, 30)
    }

    /// Tap = one photo; hold (photo mode, no timer) = burst.
    private func shutterDown() {
        guard pressStart == nil else { return }
        pressStart = Date()
        guard camera.captureMode == .photo, camera.timerSeconds == 0, camera.countdown == 0,
              !camera.doubleExposure else { return }
        let work = DispatchWorkItem {
            UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
            camera.startBurst()
        }
        burstWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: work)
    }

    private func shutterUp() {
        pressStart = nil
        burstWork?.cancel()
        burstWork = nil
        if camera.isBursting {
            camera.stopBurst()
        } else if !camera.isCapturing {
            shoot()
        }
    }

    private func shoot() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        let willCaptureNow = camera.captureMode == .photo && camera.countdown == 0 && camera.timerSeconds == 0
            && camera.burstShots == 0
        camera.shutter()
        if willCaptureNow {
            flash = true
            withAnimation(.easeOut(duration: 0.25)) { flash = false }
        }
    }
}

/// Look + adjust drawer that slides up over the controls while the preview stays visible.
struct LookDrawer: View {
    @ObservedObject var camera: CameraModel
    @State private var adjust = false

    var body: some View {
        VStack(spacing: 10) {
            Picker("", selection: $adjust) {
                Text(L("Look")).tag(false)
                Text(L("Adjust")).tag(true)
            }
            .pickerStyle(.segmented)
            .frame(width: 200)

            if adjust {
                AdjustPanel(settings: $camera.settings, lookID: camera.look.id, onReset: camera.resetSettings,
                            showPortrait: camera.portraitMode,
                            onCreatedLook: { camera.select($0) })
            } else {
                LookPicker(selectedID: camera.look.id, activePresetID: camera.activePresetID,
                           onSelect: { camera.select($0) }, onSelectPreset: { camera.apply($0) },
                           referenceSource: { camera.latestFrame })
            }
            Spacer(minLength: 0)
        }
        .padding(.top, 20)
        .foregroundStyle(.white)
    }
}

/// Quick settings (replaces the old ••• menu): plain buttons, stable while the preview redraws.
struct QuickPanel: View {
    @ObservedObject var camera: CameraModel
    @Binding var showGrid: Bool
    @Binding var showLevel: Bool
    let openSettings: () -> Void
    var openRoll: () -> Void = {}

    private let cols = [GridItem(.adaptive(minimum: 96), spacing: 8)]
    @State private var editingText = false
    @State private var draftText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            section(L("Viewfinder")) {
                chip(L("Card"), "rectangle.portrait", !camera.fullLayout) { camera.fullLayout = false }
                chip(L("Full screen"), "iphone", camera.fullLayout) { camera.fullLayout = true }
                chip(L("Grid"), "grid", showGrid) { showGrid.toggle() }
                chip(L("Level"), "level", showLevel) { showLevel.toggle() }
            }
            if camera.captureMode == .photo {
                section(L("Digital zoom")) {
                    chip(L("Frame"), "viewfinder", camera.zoomStyle == .frame) { camera.zoomStyle = .frame }
                    chip(L("Zoom in"), "plus.magnifyingglass", camera.zoomStyle == .full) { camera.zoomStyle = .full }
                }
                if !camera.fullLayout {
                    section(L("Ratio")) {
                        ForEach(AspectRatio.allCases) { r in
                            chip(r.rawValue, nil, camera.ratio == r) { camera.ratio = r }
                        }
                    }
                }
                section(L("Photo")) {
                    if camera.proRAWSupported && camera.position == .back {
                        chip("ProRAW", "r.square", camera.proRAW) { camera.proRAW.toggle() }
                    }
                    if camera.position == .back {
                        chip("48MP", "square.grid.3x3", camera.highRes) { camera.highRes.toggle() }
                    }
                    chip(L("Editable"), "slider.horizontal.3", camera.saveMode == .editable) {
                        camera.saveMode = camera.saveMode == .editable ? .bake : .editable
                    }
                    chip(L("Date stamp"), "calendar", camera.dateStamp) { camera.dateStamp.toggle() }
                    chip(L("Double exposure"), "circle.circle", camera.doubleExposure) { camera.doubleExposure.toggle() }
                    chip(L("Night"), "moon.stars", camera.nightMode) { camera.nightMode.toggle() }
                    chip(L("Film roll"), "film", RollStore.shared.active != nil) { openRoll() }
                    if camera.position == .back {
                        chip(L("Dual"), "person.crop.rectangle.stack", camera.dualMode) { camera.dualMode.toggle() }
                    }
                    if camera.depthSupported {
                        chip(L("Portrait"), "person.and.background.dotted", camera.portraitMode) { camera.portraitMode.toggle() }
                    }
                    chip(L("Manual"), "dial.medium", camera.manualMode) { camera.manualMode.toggle() }
                }
            } else {
                section(L("Video")) {
                    chip(L("Cinematic"), "film", camera.cinematic) { camera.cinematic.toggle() }
                    chip("4K", "4k.tv", camera.video4K) { camera.video4K.toggle() }
                    ForEach([24, 30, 60], id: \.self) { f in
                        chip("\(f) fps", nil, !camera.cinematic && camera.videoFPS == f) {
                            camera.cinematic = false
                            camera.videoFPS = f
                        }
                    }
                    chip(L("Manual"), "dial.medium", camera.manualMode) { camera.manualMode.toggle() }
                }
            }
            if camera.position == .front {
                section(L("Front camera")) {
                    chip(L("Mirror"), "arrow.left.and.right.righttriangle.left.righttriangle.right", camera.mirrorFront) {
                        camera.mirrorFront.toggle()
                    }
                }
            }
            section(L("Viewfinder aids")) {
                chip(L("Histogram"), "chart.bar.fill", camera.showHistogram) { camera.showHistogram.toggle() }
                chip(L("Zebra"), "line.diagonal", camera.showZebra) { camera.showZebra.toggle() }
                chip(L("Peaking"), "scope", camera.peaking) { camera.peaking.toggle() }
            }
            if camera.captureMode == .photo {
                section(L("Border")) {
                    chip(L("None"), "nosign", camera.border == nil) { camera.border = nil }
                    ForEach(FilmBorder.allCases) { b in
                        chip(b.label, b.icon, camera.border == b.rawValue) { camera.border = b.rawValue }
                    }
                    if camera.border != nil {
                        chip(L("Text"), "text.below.photo", camera.borderInfo) { camera.borderInfo.toggle() }
                        chip(camera.borderCustomText.isEmpty ? L("Edit text") : camera.borderCustomText,
                             "pencil", false) {
                            draftText = camera.borderCustomText
                            editingText = true
                        }
                    }
                }
            }
            Button(action: openSettings) {
                Label(L("Settings"), systemImage: "gearshape")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(maxWidth: .infinity, minHeight: 40)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.08)))
            }
        }
        .padding(14)
        .foregroundStyle(.white)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(.ultraThinMaterial))
        .environment(\.colorScheme, .dark)
        .alert(L("Border text"), isPresented: $editingText) {
            TextField(L("Empty = look · date"), text: $draftText)
            Button(L("Cancel"), role: .cancel) {}
            Button(L("Save")) { camera.borderCustomText = draftText }
        } message: {
            Text(L("Printed on the border instead of the look name and date."))
        }
    }

    private func section<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title.uppercased())
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.white.opacity(0.5))
            LazyVGrid(columns: cols, alignment: .leading, spacing: 8) { content() }
        }
    }

    private func chip(_ title: String, _ icon: String?, _ on: Bool, _ action: @escaping () -> Void) -> some View {
        Button {
            UISelectionFeedbackGenerator().selectionChanged()
            action()
        } label: {
            HStack(spacing: 5) {
                if let icon { Image(systemName: icon).font(.system(size: 12, weight: .semibold)) }
                Text(title).font(.system(size: 12, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.8)
            }
            .foregroundStyle(on ? Color.black : .white)
            .frame(maxWidth: .infinity, minHeight: 34)
            .padding(.horizontal, 6)
            .background(RoundedRectangle(cornerRadius: 10).fill(on ? Color.yellow : Color.white.opacity(0.1)))
        }
        .buttonStyle(.plain)
    }
}

/// Small luminance histogram for the viewfinder.
struct HistogramView: View {
    let bins: [Float]

    var body: some View {
        GeometryReader { g in
            Path { p in
                let w = g.size.width / CGFloat(max(bins.count - 1, 1))
                p.move(to: CGPoint(x: 0, y: g.size.height))
                for (i, b) in bins.enumerated() {
                    p.addLine(to: CGPoint(x: CGFloat(i) * w, y: g.size.height * (1 - CGFloat(min(b, 1)))))
                }
                p.addLine(to: CGPoint(x: g.size.width, y: g.size.height))
                p.closeSubpath()
            }
            .fill(Color.white.opacity(0.75))
        }
        .padding(4)
        .background(RoundedRectangle(cornerRadius: 6).fill(.black.opacity(0.45)))
        .overlay(alignment: .trailing) {
            // Right edge turns red when highlights clip.
            if (bins.last ?? 0) > 0.05 {
                Rectangle().fill(Color.red).frame(width: 2).padding(.vertical, 4)
            }
        }
        .allowsHitTesting(false)
        .animation(.linear(duration: 0.15), value: bins)
    }
}

/// Volume buttons (and the Action button) take a photo / start-stop recording, like the native camera.
/// Uses AVCaptureEventInteraction (iOS 17.2+); does nothing on older systems.
struct HardwareShutter: UIViewRepresentable {
    var action: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(action: action) }

    func makeUIView(context: Context) -> UIView {
        let v = UIView()
        if #available(iOS 17.2, *) {
            let c = context.coordinator
            let interaction = AVCaptureEventInteraction { event in
                if event.phase == .ended { c.action() }
            }
            interaction.isEnabled = true
            v.addInteraction(interaction)
        }
        return v
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.action = action
    }

    final class Coordinator {
        var action: () -> Void
        init(action: @escaping () -> Void) { self.action = action }
    }
}

struct PanelHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 400
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}
