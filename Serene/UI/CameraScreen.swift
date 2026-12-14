import SwiftUI
import AVFoundation

struct CameraScreen: View {
    @StateObject private var camera = CameraModel()
    @StateObject private var level = LevelMonitor()
    @AppStorage("showGrid") private var showGrid = false
    @AppStorage("showLevel") private var showLevel = false
    @AppStorage("fullView") private var fullView = false

    @State private var showAdjust = false
    @State private var flash = false
    @State private var focusPoint: CGPoint?
    @State private var focusToken = 0
    @State private var draggingExposure = false
    @State private var showSettings = false
    @State private var showGallery = false
    @Environment(\.scenePhase) private var scenePhase

    private var aspect: CGFloat {
        camera.captureMode == .video ? 9.0 / 16.0 : CGFloat(camera.ratio.value)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if fullView {
                VStack(spacing: 0) {
                    viewfinder
                        .aspectRatio(aspect, contentMode: .fit)
                        .frame(maxWidth: .infinity)
                    Spacer(minLength: 0)
                }
                .ignoresSafeArea(edges: .top)
            }

            VStack(spacing: 0) {
                header
                quickBar
                if fullView {
                    Spacer(minLength: 0)
                } else {
                    viewfinder
                        .aspectRatio(aspect, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(.horizontal, 4)
                        .padding(.bottom, 6)
                }
                bottomPanel
            }

            if let toast = camera.toast {
                ToastView(text: toast)
                    .onAppear {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { camera.toast = nil }
                    }
            }
        }
        .onAppear {
            camera.start()
            if showLevel { level.start() }
        }
        .onChange(of: showLevel) { _, on in if on { level.start() } else { level.stop() } }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active && camera.isRecording { camera.stopRecording() }
            if phase == .active && !showGallery { camera.start() } else if phase == .background { camera.stop() }
        }
        .sheet(isPresented: $showSettings) {
            SettingsSheet(camera: camera)
                .presentationDetents([.medium, .large])
        }
        .fullScreenCover(isPresented: $showGallery, onDismiss: {
            camera.start()
        }) {
            GalleryView { showGallery = false }
                .preferredColorScheme(.dark)
        }
    }

    // MARK: Header
    private var header: some View {
        HStack(spacing: 10) {
            Text("serene")
                .font(.system(size: 20, weight: .semibold, design: .serif))
                .italic()
            Spacer()
            if camera.isRecording {
                HStack(spacing: 6) {
                    Circle().fill(Color.red).frame(width: 8, height: 8)
                    Text(timeString(camera.recordingSeconds))
                        .font(.system(size: 15, weight: .semibold).monospacedDigit())
                }
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(Capsule().fill(Color.red.opacity(0.25)))
                Spacer()
            }
            if camera.captureMode == .photo && camera.proRAWSupported && camera.position == .back {
                Button { withAnimation(.easeOut(duration: 0.15)) { camera.toggleRAW() } } label: {
                    badge("RAW", on: camera.proRAW)
                }
            }
            if camera.captureMode == .photo {
                Button { withAnimation(.easeOut(duration: 0.15)) { camera.toggleSaveMode() } } label: {
                    badge(camera.saveMode.badge, on: camera.saveMode == .editable)
                }
            }
            Button { showSettings = true } label: {
                Image(systemName: "gearshape").font(.system(size: 17)).frame(width: 34, height: 34)
            }
            .foregroundStyle(.white.opacity(0.9))
        }
        .padding(.horizontal, 18)
        .frame(height: 44)
        .background(fullView ? LinearGradient(colors: [.black.opacity(0.55), .clear], startPoint: .top, endPoint: .bottom) : nil)
    }

    private var quickBar: some View {
        HStack(spacing: 0) {
            quickButton(flashIcon, on: camera.flashMode != .off,
                        enabled: camera.flashSupported && camera.captureMode == .photo) {
                camera.cycleFlash()
                camera.toast = L(flashName)
            }
            quickButton("timer", text: camera.timerSeconds > 0 ? "\(camera.timerSeconds)s" : nil,
                        on: camera.timerSeconds > 0, enabled: camera.captureMode == .photo) {
                camera.cycleTimer()
            }
            Button {
                camera.ratio = camera.ratio.next
            } label: {
                Text(camera.captureMode == .video ? "9:16" : camera.ratio.rawValue)
                    .font(.system(size: 12, weight: .bold))
                    .frame(maxWidth: .infinity, minHeight: 34)
                    .foregroundStyle(.white.opacity(camera.captureMode == .photo ? 0.9 : 0.35))
            }
            .disabled(camera.captureMode != .photo)
            quickButton("grid", on: showGrid) { showGrid.toggle() }
            quickButton("level", on: showLevel) { showLevel.toggle() }
            quickButton(fullView ? "rectangle.inset.filled" : "arrow.up.left.and.arrow.down.right", on: fullView) {
                withAnimation(.easeOut(duration: 0.2)) { fullView.toggle() }
            }
            quickButton("arrow.triangle.2.circlepath.camera", on: false, enabled: !camera.isRecording) {
                camera.flipCamera()
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 36)
        .background(fullView ? Color.black.opacity(0.25) : .clear)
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

    private func quickButton(_ icon: String, text: String? = nil, on: Bool, enabled: Bool = true,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 2) {
                Image(systemName: icon).font(.system(size: 15))
                if let text { Text(text).font(.system(size: 10, weight: .bold)) }
            }
            .frame(maxWidth: .infinity, minHeight: 34)
            .foregroundStyle(on ? Color.yellow : .white.opacity(enabled ? 0.9 : 0.3))
        }
        .disabled(!enabled)
    }

    private func badge(_ text: String, on: Bool) -> some View {
        Text(text)
            .font(.caption2.weight(.bold)).tracking(1.5)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Capsule().fill(on ? Color.yellow.opacity(0.18) : .clear))
            .overlay(Capsule().stroke(on ? Color.yellow : .white.opacity(0.4)))
            .foregroundStyle(on ? Color.yellow : .white.opacity(0.8))
    }

    private func timeString(_ s: Int) -> String {
        String(format: "%02d:%02d", s / 60, s % 60)
    }

    // MARK: Viewfinder
    private var viewfinder: some View {
        GeometryReader { geo in
            ZStack {
                if camera.permission == .denied || camera.permission == .restricted {
                    VStack(spacing: 12) {
                        Text(L("Camera access denied")).font(.headline)
                        Text(L("Open Settings > Serene and allow Camera."))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    FilmPreview(camera: camera)
                    CameraGestureLayer(
                        onTap: { p, size in focus(at: p, in: size, lock: false) },
                        onLongPress: { p, size in focus(at: p, in: size, lock: true) },
                        onExposureDrag: { dy, began in
                            if began {
                                draggingExposure = true
                                if focusPoint == nil {
                                    focusPoint = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
                                }
                            }
                            focusToken += 1
                            camera.dragExposure(deltaY: dy, began: began)
                            scheduleFocusHide()
                        },
                        onPinch: { scale, began in camera.pinch(scale: scale, began: began) },
                        onPinchEnded: { camera.pinchEnded() }
                    )
                }

                if showGrid { GridOverlay() }
                if showLevel { LevelOverlay(level: level) }

                if let p = focusPoint {
                    FocusIndicator(point: p, locked: camera.aeafLocked, bias: camera.exposureBias,
                                   showBias: draggingExposure)
                }

                VStack {
                    HStack {
                        if camera.aeafLocked {
                            Text(L("AE/AF LOCK"))
                                .font(.system(size: 11, weight: .bold))
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .background(Capsule().fill(Color.yellow))
                                .foregroundStyle(.black)
                        }
                        Spacer()
                    }
                    .padding(10)
                    .padding(.top, fullView ? 84 : 0)
                    Spacer()
                }
                .allowsHitTesting(false)

                if camera.isZooming {
                    Text(String(format: "%.1f×", camera.zoomDisplay))
                        .font(.system(size: 15, weight: .bold).monospacedDigit())
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Capsule().fill(.black.opacity(0.5)))
                        .foregroundStyle(.yellow)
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
                    VStack {
                        Spacer()
                        HStack {
                            Spacer()
                            Text(DateStamp.text())
                                .font(.system(size: max(10, geo.size.height * 0.028), weight: .semibold).monospacedDigit())
                                .foregroundStyle(Color(red: 1, green: 0.56, blue: 0.16).opacity(0.92))
                                .shadow(color: .orange.opacity(0.8), radius: 3)
                                .padding(min(geo.size.width, geo.size.height) * 0.045)
                        }
                    }
                    .allowsHitTesting(false)
                }

                Color.black.opacity(flash ? 0.85 : 0).allowsHitTesting(false)

                VStack {
                    Spacer()
                    if camera.position == .back { zoomPills.padding(.bottom, fullView ? 250 : 12) }
                }
            }
        }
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

    private var zoomPills: some View {
        HStack(spacing: 6) {
            ForEach(Array(camera.zoomLabels.enumerated()), id: \.offset) { i, label in
                let selected = i == camera.zoomIndex
                Button {
                    camera.selectZoom(i)
                } label: {
                    Text(selected ? (camera.isZooming ? String(format: "%.1f×", camera.zoomDisplay) : "\(label)×") : label)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(selected ? Color.yellow : .white)
                        .frame(minWidth: 36, minHeight: 36)
                        .padding(.horizontal, selected && camera.isZooming ? 4 : 0)
                        .background(Capsule().fill(.black.opacity(0.45)))
                }
            }
        }
        .padding(4)
        .background(Capsule().fill(.black.opacity(0.25)))
    }

    // MARK: Bottom panel
    private var bottomPanel: some View {
        VStack(spacing: 4) {
            if showAdjust {
                AdjustPanel(settings: $camera.settings, lookID: camera.look.id, onReset: camera.resetSettings)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else {
                LookPicker(selectedID: camera.look.id, activePresetID: camera.activePresetID,
                           onSelect: { camera.select($0) }, onSelectPreset: { camera.apply($0) })
                    .transition(.opacity)
            }
            modeSwitch
            controls
        }
        .padding(.top, 8)
        .background(fullView ? LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .top, endPoint: .bottom) : nil)
    }

    private var modeSwitch: some View {
        HStack(spacing: 26) {
            ForEach([CaptureMode.photo, .video], id: \.self) { m in
                Button {
                    withAnimation(.easeOut(duration: 0.2)) { camera.setCaptureMode(m) }
                } label: {
                    Text(m == .photo ? L("PHOTO") : L("VIDEO"))
                        .font(.system(size: 13, weight: .bold)).tracking(1.5)
                        .foregroundStyle(camera.captureMode == m ? Color.yellow : .white.opacity(0.6))
                }
                .disabled(camera.isRecording)
            }
        }
        .padding(.top, 2)
    }

    private var controls: some View {
        HStack {
            Group {
                if let thumb = camera.lastThumbnail {
                    Image(uiImage: thumb).resizable().scaledToFill()
                } else {
                    Color.white.opacity(0.08)
                }
            }
            .frame(width: 52, height: 52)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .onTapGesture {
                guard !camera.isRecording else { return }
                camera.stop()
                showGallery = true
            }

            Spacer()

            Button(action: shoot) {
                ZStack {
                    Circle().stroke(.white, lineWidth: 4).frame(width: 76, height: 76)
                    if camera.captureMode == .video {
                        RoundedRectangle(cornerRadius: camera.isRecording ? 6 : 31)
                            .fill(Color.red)
                            .frame(width: camera.isRecording ? 30 : 62, height: camera.isRecording ? 30 : 62)
                            .animation(.easeOut(duration: 0.2), value: camera.isRecording)
                    } else {
                        Circle().fill(camera.isCapturing ? Color.gray : .white).frame(width: 62, height: 62)
                        if camera.countdown > 0 {
                            Image(systemName: "xmark").font(.system(size: 20, weight: .bold)).foregroundStyle(.black)
                        }
                    }
                }
            }
            .disabled(camera.isCapturing)

            Spacer()

            Button {
                withAnimation(.spring(duration: 0.3)) { showAdjust.toggle() }
            } label: {
                Image(systemName: showAdjust ? "camera.filters" : "slider.horizontal.3")
                    .font(.system(size: 22))
                    .frame(width: 52, height: 52)
                    .background(Circle().fill(.white.opacity(showAdjust ? 0.2 : 0.08)))
            }
            .foregroundStyle(.white)
        }
        .padding(.horizontal, 28)
        .padding(.top, 6)
        .padding(.bottom, 12)
    }

    private func shoot() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        let willCaptureNow = camera.captureMode == .photo && camera.countdown == 0 && camera.timerSeconds == 0
        camera.shutter()
        if willCaptureNow {
            flash = true
            withAnimation(.easeOut(duration: 0.25)) { flash = false }
        }
    }
}
