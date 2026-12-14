import SwiftUI
import AVFoundation
import PhotosUI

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
    @State private var showSettings = false
    @State private var showGallery = false
    @State private var showLooks = false
    @State private var pickerItem: PhotosPickerItem?
    @State private var importing: ImportedPhoto?
    @Environment(\.scenePhase) private var scenePhase

    /// Card shape: Frame style keeps the whole sensor (3:4) and shows the crop as a frame.
    private var cardAspect: CGFloat {
        if camera.captureMode == .video { return 9.0 / 16.0 }
        return camera.zoomStyle == .frame ? 3.0 / 4.0 : CGFloat(camera.ratio.value)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 0) {
                viewfinder
                    .aspectRatio(cardAspect, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .padding(.horizontal, 14)
                    .padding(.top, 8)

                iconRow
                    .padding(.vertical, 14)

                bottomRow
                    .padding(.bottom, 10)
            }

            if let toast = camera.toast {
                ToastView(text: toast)
                    .onAppear {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { camera.toast = nil }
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
                .presentationDetents([.height(300)])
                .presentationDragIndicator(.visible)
                .presentationBackgroundInteraction(.enabled(upThrough: .height(300)))
                .presentationBackground(.ultraThinMaterial)
                .preferredColorScheme(.dark)
        }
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

    // MARK: Viewfinder card
    private var viewfinder: some View {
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
                            if showTemp { withAnimation { showTemp = false }; return }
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
                        onPinchEnded: { camera.pinchEnded() }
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

                topBar
                bottomPills

                Color.black.opacity(flash ? 0.85 : 0).allowsHitTesting(false)
            }
        }
    }

    /// The crop frame (ratio + digital zoom) inside the card, in Frame zoom style.
    private func frameRect(in size: CGSize) -> CGRect? {
        guard camera.captureMode == .photo, camera.zoomStyle == .frame else { return nil }
        if camera.cropFactor < 1.01 && camera.ratio == .r3x4 { return nil }
        let r = CGFloat(camera.ratio.value)
        var w = size.width, h = size.width / r
        if h > size.height { h = size.height; w = h * r }
        w /= camera.cropFactor
        h /= camera.cropFactor
        return CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h)
    }

    private var topBar: some View {
        VStack {
            HStack(alignment: .top) {
                if camera.aeafLocked {
                    Text(L("AE/AF LOCK"))
                        .font(.system(size: 10, weight: .bold))
                        .padding(.horizontal, 7).padding(.vertical, 4)
                        .background(Capsule().fill(Color.yellow))
                        .foregroundStyle(.black)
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
                moreMenu
            }
            .padding(12)
            Spacer()
        }
    }

    private var moreMenu: some View {
        Menu {
            Toggle(isOn: $showGrid) { Label(L("Grid"), systemImage: "grid") }
            Toggle(isOn: $showLevel) { Label(L("Level"), systemImage: "level") }
            if camera.captureMode == .photo {
                Picker(selection: $camera.ratio) {
                    ForEach(AspectRatio.allCases) { Text($0.rawValue).tag($0) }
                } label: { Label(L("Ratio"), systemImage: "aspectratio") }
                Picker(selection: $camera.zoomStyle) {
                    Text(L("Frame")).tag(ZoomStyle.frame)
                    Text(L("Full screen")).tag(ZoomStyle.full)
                } label: { Label(L("Digital zoom"), systemImage: "viewfinder") }
                if camera.proRAWSupported && camera.position == .back {
                    Toggle(isOn: $camera.proRAW) { Label("ProRAW", systemImage: "r.square") }
                }
                Picker(selection: $camera.saveMode) {
                    ForEach(SaveMode.allCases) { Text(L($0.title)).tag($0) }
                } label: { Label(L("Save mode"), systemImage: "square.and.arrow.down") }
                Toggle(isOn: $camera.dateStamp) { Label(L("Date stamp"), systemImage: "calendar") }
            }
            Divider()
            Button { showSettings = true } label: { Label(L("Settings"), systemImage: "gearshape") }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 34, height: 28)
                .shadow(radius: 3)
        }
    }

    private var bottomPills: some View {
        VStack(spacing: 10) {
            Spacer()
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
                    withAnimation(.easeOut(duration: 0.2)) { showTemp.toggle() }
                } label: {
                    pill {
                        Image(systemName: "thermometer.medium").font(.system(size: 15, weight: .semibold))
                    }
                    .foregroundStyle(showTemp || abs(camera.settings.temperature) > 0.02 ? Color.black : .white)
                    .background(Circle().fill(showTemp || abs(camera.settings.temperature) > 0.02 ? Color.white : .clear))
                }
                if camera.position == .back {
                    Button { camera.nextZoomPreset() } label: {
                        pill { Text("\(camera.focalLength)").font(.system(size: 15, weight: .semibold).monospacedDigit()) }
                    }
                }
                Button { camera.resetExposure() } label: {
                    pill(wide: true) {
                        HStack(spacing: 6) {
                            Image(systemName: "sun.max").font(.system(size: 14, weight: .semibold))
                            Text(abs(camera.exposureBias) < 0.05 ? "0" : String(format: "%+.1f", camera.exposureBias))
                                .font(.system(size: 15, weight: .semibold).monospacedDigit())
                        }
                    }
                }
            }
            .padding(.bottom, 14)
        }
    }

    private func pill<Content: View>(wide: Bool = false, @ViewBuilder _ content: () -> Content) -> some View {
        content()
            .foregroundStyle(.white)
            .frame(minWidth: 44, minHeight: 40)
            .padding(.horizontal, wide ? 12 : 2)
            .background(Capsule().fill(.black.opacity(0.42)))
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
                if let thumb = camera.lastThumbnail {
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

            Button(action: shoot) {
                ZStack {
                    Circle().stroke(.white, lineWidth: 4).frame(width: 78, height: 78)
                    if camera.captureMode == .video {
                        RoundedRectangle(cornerRadius: camera.isRecording ? 6 : 32)
                            .fill(Color.red)
                            .frame(width: camera.isRecording ? 30 : 64, height: camera.isRecording ? 30 : 64)
                            .animation(.easeOut(duration: 0.2), value: camera.isRecording)
                    } else {
                        Circle().fill(camera.isCapturing ? Color.gray : .white).frame(width: 64, height: 64)
                        if camera.countdown > 0 {
                            Image(systemName: "xmark").font(.system(size: 20, weight: .bold)).foregroundStyle(.black)
                        }
                    }
                }
            }
            .disabled(camera.isCapturing)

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
            .offset(y: 8)
        }
        .padding(.horizontal, 30)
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
                AdjustPanel(settings: $camera.settings, lookID: camera.look.id, onReset: camera.resetSettings)
            } else {
                LookPicker(selectedID: camera.look.id, activePresetID: camera.activePresetID,
                           onSelect: { camera.select($0) }, onSelectPreset: { camera.apply($0) })
            }
            Spacer(minLength: 0)
        }
        .padding(.top, 22)
        .foregroundStyle(.white)
    }
}
