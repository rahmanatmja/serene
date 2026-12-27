import SwiftUI
import AVFoundation
import AVKit
import PhotosUI

enum Tray { case focal, ev, temp, aperture }

enum ManualControl: String, CaseIterable, Identifiable {
    case iso = "ISO", shutter = "S", wb = "WB", focus = "MF"
    var id: String { rawValue }
}

/// Minimal camera screen: one rounded viewfinder card, one row of thin icons,
/// and thumbnail · shutter · look. Everything else lives in the ••• menu or the look drawer.
struct CameraScreen: View {
    @StateObject private var camera = CameraModel()
    @StateObject private var level = LevelMonitor()
    @StateObject private var coach = FramingCoach()
    @AppStorage("showGrid") private var showGrid = false
    @AppStorage("showLevel") private var showLevel = false

    @State private var flash = false
    @State private var focusPoint: CGPoint?
    @State private var focusToken = 0
    @State private var draggingExposure = false
    /// Which control is open below the card (Dazz-style): focal lengths, exposure or temperature.
    @State private var tray: Tray? = nil
    @State private var showRatio = false
    @State private var showModes = false
    @State private var showSettings = false
    @State private var showGallery = false
    @State private var showLooks = false
    @State private var drawerHeight: CGFloat = 276
    @State private var showQuick = false
    @State private var dualDragStart: CGPoint?
    @State private var showRoll = false
    @ObservedObject private var rolls = RollStore.shared
    @State private var manualControl: ManualControl? = nil
    @State private var pressStart: Date?
    @State private var thumbPop = false
    @AppStorage("tipsSeen") private var tipsSeen = false
    @State private var burstWork: DispatchWorkItem?
    @State private var pickerItem: PhotosPickerItem?
    @State private var importing: ImportedPhoto?
    @State private var importingVideo: ImportedVideo?
    @State private var loadingVideo = false
    @Environment(\.scenePhase) private var scenePhase

    /// Where everything goes. The controls sit in exactly the same place for every ratio; only the card changes.
    /// Coordinates: inside the safe area, y = 0 just under the clock.
    private struct Layout {
        var card = CGRect.zero
        var radius: CGFloat = 28
        /// Top of the icon row.
        var controlsTop: CGFloat = 0
        /// Free space under the mode switch.
        var below: CGFloat = 0
        /// Room for the clock inside the card (full screen only).
        var topInset: CGFloat = 0
        /// Part of the card that lies behind the controls.
        var covered: CGFloat = 0
    }

    private static let iconsH: CGFloat = 52, shutterH: CGFloat = 84, modesH: CGFloat = 22

    private func layout(_ root: GeometryProxy) -> Layout {
        let size = root.size, safe = root.safeAreaInsets
        var l = Layout()
        // 9:16 and video: full width, from the clock down to just below the shutter.
        let tallH = max(min(size.width * 16 / 9, size.height - Self.modesH - 18), 1)
        l.controlsTop = tallH - 12 - Self.shutterH - 8 - Self.iconsH
        l.below = max(size.height - tallH - 10 - Self.modesH, 0)
        if camera.fullLayout {
            l.card = CGRect(x: -safe.leading, y: -safe.top, width: size.width + safe.leading + safe.trailing,
                            height: size.height + safe.top + safe.bottom)
            l.radius = 0
            l.topInset = safe.top
        } else if camera.captureMode == .video || camera.ratio == .r9x16 {
            let w = tallH * 9 / 16
            l.card = CGRect(x: (size.width - w) / 2, y: 0, width: w, height: tallH)
            l.radius = 24
        } else {
            let a = CGFloat(camera.ratio.value), room = max(l.controlsTop - 10, 1)
            let w = min(size.width - 24, room * a)
            l.card = CGRect(x: (size.width - w) / 2, y: (room - w / a) / 2, width: w, height: w / a)
        }
        if showLooks {
            // The whole picture stays visible above the drawer, whatever its height.
            let room = max(size.height + safe.bottom - drawerHeight - 34 - 12, 80)
            let a = l.card.width / max(l.card.height, 1)
            let h = min(l.card.height, room, (size.width - 24) / a)
            l.card = CGRect(x: (size.width - h * a) / 2, y: max((room - h) / 2, 0), width: h * a, height: h)
            l.radius = 24
            l.topInset = 0
            return l
        }
        l.covered = max(l.card.maxY - l.controlsTop, 0)
        return l
    }

    var body: some View {
        GeometryReader { root in
        ZStack {
            Color.black.ignoresSafeArea()

            let l = layout(root)
            viewfinder(topInset: l.topInset + 12, bottomInset: l.covered + 14)
                .frame(width: l.card.width, height: l.card.height)
                .clipShape(RoundedRectangle(cornerRadius: l.radius, style: .continuous))
                .position(x: l.card.midX, y: l.card.midY)
                .animation(.easeInOut(duration: 0.28), value: l.card)
            controls.padding(.bottom, l.below)
                .opacity(showLooks ? 0 : 1)
                .allowsHitTesting(!showLooks)
                .animation(.easeOut(duration: 0.2), value: showLooks)

            if showQuick {
                Color.black.opacity(0.001).ignoresSafeArea()
                    .onTapGesture { withAnimation(.easeOut(duration: 0.15)) { showQuick = false } }
                VStack {
                    HStack {
                        if !buttonsLeft { Spacer() }
                        MorePopover(camera: camera, showGrid: $showGrid,
                                    openRatio: { showQuick = false; showRatio = true },
                                    openModes: { showQuick = false; showModes = true },
                                    openSettings: { showQuick = false; showSettings = true })
                        if buttonsLeft { Spacer() }
                    }
                    Spacer()
                }
                .padding(.top, l.card.minY + l.topInset + 54)
                .padding(.horizontal, 22)
                .transition(.scale(scale: 0.85, anchor: buttonsLeft ? .topLeading : .topTrailing).combined(with: .opacity))
            }

            if !tipsSeen && camera.permission == .authorized {
                FirstRunTips { withAnimation(.easeOut(duration: 0.2)) { tipsSeen = true } }
                    .transition(.opacity)
            }

            HardwareShutter { if !showGallery && importing == nil && importingVideo == nil { shoot() } }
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
        .onChange(of: camera.apertureActive) { _, on in if !on && tray == .aperture { tray = nil } }
        .onChange(of: showLevel) { _, on in if on { level.start() } else { level.stop() } }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active && camera.isRecording { camera.stopRecording() }
            if phase == .active && !showGallery && importing == nil && importingVideo == nil { camera.start() }
            else if phase == .background { camera.stop() }
        }
        .onChange(of: camera.captureMode) { _, _ in coach.stop(); camera.updateMinutesLeft() }
        .onChange(of: camera.isRecording) { _, _ in camera.updateMinutesLeft() }
        .onChange(of: camera.position) { _, _ in coach.stop() }
        .onChange(of: camera.dualLive) { _, _ in coach.stop() }
        .onChange(of: camera.dualSwapped) { _, _ in coach.stop() }
        .onChange(of: pickerItem) { _, item in
            guard let item else { return }
            if item.isMovie {
                loadingVideo = true
                let picked = Date()
                item.loadTransferable(type: MovieFile.self) { result in
                    // Not before the photo library has closed completely.
                    DispatchQueue.main.asyncAfter(deadline: .now() + max(1 + picked.timeIntervalSinceNow, 0)) {
                        loadingVideo = false
                        pickerItem = nil
                        if case .success(let film?) = result {
                            camera.stop()
                            importingVideo = ImportedVideo(url: film.url)
                        } else { camera.toast = L("Could not open the video") }
                    }
                }
                return
            }
            let uti = item.supportedContentTypes.first?.identifier ?? "public.jpeg"
            item.loadTransferable(type: Data.self) { result in
                DispatchQueue.main.async {
                    pickerItem = nil
                    if case .success(let data?) = result { importing = ImportedPhoto(data: data, uti: uti) }
                }
            }
        }
        .sheet(isPresented: $showLooks) {
            LookDrawer(camera: camera, height: $drawerHeight)
                .presentationDetents([.height(drawerHeight)])
                .presentationDragIndicator(.visible)
                .presentationBackgroundInteraction(.enabled)
                .presentationBackground(.ultraThinMaterial)
                .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showRoll) { RollSheet(camera: camera) }
        .sheet(isPresented: $showRatio) {
            RatioSheet(camera: camera)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showModes) {
            ModeSheet(camera: camera, openRoll: { showModes = false; DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { showRoll = true } })
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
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
        .overlay { if loadingVideo { VideoLoading() } }
        .fullScreenCover(item: $importingVideo, onDismiss: { camera.start(); camera.refreshThumbnail() }) { film in
            VideoFilterView(url: film.url, onSaved: { camera.toast = L("Video saved to the Serene album") }, onClose: { importingVideo = nil })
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

    /// Icons (or the open tray), shutter row and mode switch.
    private var controls: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            iconRow.frame(height: Self.iconsH)
            bottomRow.frame(height: Self.shutterH).padding(.top, 8)
            modeSwitch.frame(height: Self.modesH).padding(.top, 22)
        }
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
                            if coach.phase != .off {
                                let a = frame ?? CGRect(origin: .zero, size: s)
                                if a.contains(p) {
                                    UISelectionFeedbackGenerator().selectionChanged()
                                    coach.pick(CGPoint(x: (p.x - a.minX) / a.width, y: (p.y - a.minY) / a.height))
                                }
                            }
                            if tray != nil { withAnimation(.easeOut(duration: 0.2)) { tray = nil }; return }
                            if camera.dualLive && camera.dualInset != nil && dualInsetRect(in: s).contains(p) { camera.flipCamera(); return }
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

                if camera.dualLive && camera.dualShowBoth && coach.phase == .off {
                    dualHandle(in: size, covered: bottomInset > 20 ? bottomInset : 0)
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
                if bottomInset > 20 {
                    // The card continues behind the controls: darken it, all the way to its edge.
                    LinearGradient(stops: [.init(color: .clear, location: 0),
                                           .init(color: .black.opacity(0.42), location: 0.4),
                                           .init(color: .black.opacity(0.68), location: 1)],
                                   startPoint: .top, endPoint: .bottom)
                        .frame(height: bottomInset + 70)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .allowsHitTesting(false)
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
                        Text(L("Hold still…") + " \(camera.nightProgress)").font(.system(size: 14, weight: .semibold).monospacedDigit())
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

                if camera.isZooming && (camera.zoomStyle == .full || camera.moonMode || camera.captureMode == .video) {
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
                        .position(x: r.maxX - r.width * 0.2, // Stays readable above the controls (in the photo it sits in the corner).
                                  y: min(r.maxY - min(r.width, r.height) * 0.06,
                                         bottomInset > 20 ? size.height - bottomInset - 18 : .infinity))
                        .allowsHitTesting(false)
                }

                if coach.phase != .off {
                    CoachOverlay(coach: coach, camera: camera, area: frame ?? CGRect(origin: .zero, size: size))
                        .padding(.top, topInset - 12)
                }
                topBar.padding(.top, topInset - 12)
                if !showLooks { bottomPills.padding(.bottom, bottomInset - 14) }

                LookNameTag(look: camera.look, presetID: camera.activePresetID)
                    .position(x: size.width / 2, y: size.height * 0.4)

                Color.black.opacity(flash ? 0.85 : 0).allowsHitTesting(false)
            }
        }
    }

    /// Dual: where the small picture is drawn (tap it to swap the cameras).
    private func dualInsetRect(in size: CGSize) -> CGRect {
        let w = size.width * DualComposer.widthShare, m = size.width * DualComposer.marginShare
        let h = w * 4 / 3, p = camera.dualPlace
        return CGRect(x: m + (size.width - w - m * 2) * p.x, y: m + (size.height - h - m * 2) * p.y, width: w, height: h)
    }

    /// Drag the small picture anywhere (not under the controls); close to an edge it settles on it. Tap: swap.
    private func dualHandle(in size: CGSize, covered: CGFloat) -> some View {
        let r = dualInsetRect(in: size), m = size.width * DualComposer.marginShare
        let across = max(size.width - r.width - m * 2, 1), down = max(size.height - r.height - m * 2, 1)
        let lowest = min(max((size.height - covered - r.height - m * 2) / down, 0), 1)
        func moved(_ d: CGSize) -> CGPoint {
            let from = dualDragStart ?? camera.dualPlace
            return CGPoint(x: min(max(from.x + d.width / across, 0), 1), y: min(max(from.y + d.height / down, 0), lowest))
        }
        return Color.clear
            .contentShape(Rectangle())
            .frame(width: r.width, height: r.height)
            .onTapGesture { camera.flipCamera() }
            .gesture(DragGesture(minimumDistance: 6, coordinateSpace: .global)
                .onChanged { g in
                    if dualDragStart == nil { dualDragStart = camera.dualPlace }
                    camera.dualPlace = moved(g.translation)
                }
                .onEnded { g in
                    var p = moved(g.translation)
                    let near: CGFloat = 0.12
                    p.x = p.x < near ? 0 : p.x > 1 - near ? 1 : p.x
                    p.y = p.y < near ? 0 : p.y > lowest - near ? lowest : p.y
                    camera.dualPlace = p
                    camera.keepDualPlace()
                    dualDragStart = nil
                    UISelectionFeedbackGenerator().selectionChanged()
                })
            .accessibilityLabel(L("Small picture"))
            .position(x: r.midX, y: r.midY)
    }

    /// The crop frame (ratio / full-screen shape + digital zoom), in Frame zoom style.
    private func frameRect(in size: CGSize) -> CGRect? {
        guard camera.captureMode == .photo, camera.zoomStyle == .frame, !camera.moonMode, camera.border == nil,
              camera.cropFactor >= 1.01 else { return nil }
        // Only digital zoom (35, 50, pinch) shows a frame; real lenses (13, 24, 77) fill the card.
        let w = size.width / camera.cropFactor
        let h = size.height / camera.cropFactor
        return CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h)
    }

    /// Dual: the other camera's picture is in the corner.
    private var smallPicture: Bool { camera.dualLive || camera.dualHolding }

    /// The small picture is where the buttons usually are: they change sides.
    private var buttonsLeft: Bool {
        smallPicture && camera.dualShowBoth && camera.dualPlace.x > 0.45 && camera.dualPlace.y < 0.15
    }

    private var cornerButtons: some View {
        HStack(spacing: 0) {
            Button {
                UISelectionFeedbackGenerator().selectionChanged()
                coach.toggle(camera)
            } label: { cornerIcon("wand.and.stars", on: coach.phase != .off) }
            .accessibilityLabel(L("Help me frame"))
            Button {
                withAnimation(.easeOut(duration: 0.18)) { showQuick.toggle() }
            } label: { cornerIcon("ellipsis") }
        }
    }

    private var topBar: some View {
        VStack {
            HStack(alignment: .top) {
                if buttonsLeft { cornerButtons.padding(.top, -6).padding(.leading, -6) }
                VStack(alignment: .leading, spacing: 5) {
                    if smallPicture { EmptyView() } else {
                    if camera.aeafLocked { badge(L("AE/AF LOCK")) }
                    if let roll = rolls.active, camera.captureMode == .photo {
                        badge("🎞 \(roll.shots.count)/\(roll.size)")
                    }
                    if camera.doubleExposure { badge(camera.firstExposure == nil ? L("DOUBLE 1/2") : L("DOUBLE 2/2")) }
                    if camera.highRes && camera.captureMode == .photo && !camera.portraitMode { badge("48MP", dim: true) }
                    if camera.silhouette { badge(L("SILHOUETTE")) }
                    if camera.panMode {
                        Button {
                            UISelectionFeedbackGenerator().selectionChanged()
                            camera.panLevel = (camera.panLevel + 1) % CameraModel.panShutters.count
                        } label: {
                            badge(camera.panTooBright ? L("TOO BRIGHT") : "1/\(Int((1 / CameraModel.panShutters[camera.panLevel]).rounded()))")
                        }
                        .buttonStyle(.plain)
                    }
                    if camera.moonMode {
                        badge(camera.moonFound ? L("MOON READY") : L("AIM AT THE MOON"), dim: !camera.moonFound)
                    }
                    if camera.captureMode == .video {
                        if camera.antiFlicker { badge("50 Hz", dim: true) }
                        if camera.clipSeconds > 0 { badge(LF("CLIP %d s", camera.clipSeconds), dim: true) }
                        if camera.autoZoom { badge(L("AUTO ZOOM"), dim: true) }
                    }
                    if camera.colorLock { badge(L("COLOUR LOCK")) }
                    if let b = camera.border.flatMap(FilmBorder.init(rawValue:)), camera.captureMode == .photo {
                        badge(b.label.uppercased(), dim: true)
                    }
                    if camera.showHistogram && !camera.histogram.isEmpty {
                        HistogramView(bins: camera.histogram)
                            .frame(width: 96, height: 44)
                    }
                    }
                }
                Spacer()
                VStack(spacing: 6) {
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
                if camera.captureMode == .video {
                    AudioMeterView()
                    if let m = camera.minutesLeft { badge(LF("%d MIN LEFT", m)) }
                }
                if camera.tooHot { badge(L("HOT")) }
                }
                Spacer()
                if !buttonsLeft { cornerButtons.padding(.top, -6).padding(.trailing, -6) } else { Color.clear.frame(width: 84, height: 1) }
            }
            .padding(12)
            Spacer()
        }
    }

    /// Small round button; the touch area is larger than what you see.
    private func cornerIcon(_ name: String, on: Bool = false) -> some View {
        Image(systemName: name)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(on ? Color.black : .white)
            .frame(width: 32, height: 32)
            .background(Circle().fill(on ? Color.yellow : .black.opacity(0.42)))
            .frame(width: 42, height: 44)
            .contentShape(Rectangle())
    }

    private func badge(_ text: String, dim: Bool = false) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .bold))
            .padding(.horizontal, 7).padding(.vertical, 4)
            .background(Capsule().fill(dim ? Color.black.opacity(0.45) : Color.yellow))
            .foregroundStyle(dim ? Color.white : .black)
    }

    /// Three small controls in the card. Tapping one opens its control below the card (where the icons are).
    private var bottomPills: some View {
        VStack(spacing: 10) {
            Spacer()
            if camera.manualMode { manualBar }
            if camera.dualHolding {
                Button { camera.retakeDual() } label: {
                    Label(L("Retake first photo"), systemImage: "arrow.counterclockwise")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 12).frame(height: 32)
                        .background(Capsule().fill(Color.yellow))
                }
                .buttonStyle(.plain)
            }
            HStack(spacing: 8) {
                trayButton(.temp, tint: abs(camera.settings.temperature) > 0.02) {
                    if tray == .temp {
                        Text(verbatim: "\(kelvin(camera.settings.temperature))K")
                    } else {
                        Image(systemName: "thermometer.medium")
                    }
                }
                if camera.lensPresets.count > 1 || camera.position == .back {
                    trayButton(.focal) { Text(focalLabel(camera.zoomDisplay)) }
                }
                if camera.apertureActive {
                    trayButton(.aperture) { Text(verbatim: "ƒ\(fText(camera.aperture))") }
                }
                trayButton(.ev, tint: abs(camera.exposureBias) >= 0.05) {
                    HStack(spacing: 4) {
                        Image(systemName: "sun.max").font(.system(size: 12, weight: .semibold))
                        Text(abs(camera.exposureBias) < 0.05 ? "0" : String(format: "%+.1f", camera.exposureBias))
                    }
                }
            }
            .padding(.bottom, 9)
        }
    }

    /// Small control in the card. White while its tray is open (it then shows the live value); yellow when changed.
    private func trayButton<C: View>(_ t: Tray, tint: Bool = false, @ViewBuilder _ label: () -> C) -> some View {
        let open = tray == t
        return Button {
            UISelectionFeedbackGenerator().selectionChanged()
            withAnimation(.easeOut(duration: 0.2)) { tray = open ? nil : t }
        } label: {
            label()
                .font(.system(size: 14, weight: .semibold).monospacedDigit())
                .foregroundStyle(open ? Color.black : tint ? .yellow : .white)
                .padding(.horizontal, 10)
                .frame(minWidth: 34, minHeight: 34)
                .background(Capsule().fill(open ? Color.white : .black.opacity(0.42)))
                .frame(height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func fText(_ f: Double) -> String { f < 9.95 ? String(format: "%.1f", f) : String(Int(f.rounded())) }

    /// 35mm-equivalent name for a zoom: 13 / 24 / 35 / 50 / 77 on the back camera.
    private func focalLabel(_ z: CGFloat) -> String {
        if camera.mainIsFront { return "\(Int((23 * z).rounded()))" }
        if abs(z - 0.5) < 0.03 { return "13" }
        if abs(z - 3) < 0.05 { return "77" }
        return "\(Int((24 * z).rounded()))"
    }

    /// Focal stops offered in the tray: the lenses plus 35 and 50 (digital).
    private var focalStops: [(z: CGFloat, mult: String?)] {
        let lenses = camera.lensPresets
        if camera.mainIsFront { return lenses.map { ($0, nil) } }
        var out: [(CGFloat, String?)] = []
        if lenses.contains(where: { abs($0 - 0.5) < 0.01 }) { out.append((0.5, ".5x")) }
        out.append((1, "1x"))
        out.append((35.0 / 24, nil))
        out.append((50.0 / 24, nil))
        if lenses.contains(where: { abs($0 - 3) < 0.01 }) { out.append((3, "3x")) }
        else if lenses.contains(where: { abs($0 - 2) < 0.01 }) { out.append((2, "2x")) }
        return out
    }

    // MARK: Trays (below the card)
    @ViewBuilder
    private var trayView: some View {
        switch tray {
        case .focal:
            HStack(spacing: 14) {
                ForEach(focalStops, id: \.z) { stop in
                    let on = abs(camera.zoomDisplay - stop.z) < 0.03
                    Button { camera.setZoom(stop.z) } label: {
                        VStack(spacing: -2) {
                            Text(focalLabel(stop.z)).font(.system(size: 17, weight: .medium).monospacedDigit())
                            if let m = stop.mult { Text(m).font(.system(size: 9, weight: .semibold)) }
                        }
                        .foregroundStyle(on ? Color.black : .white)
                        .frame(width: 48, height: 48)
                        .background(Circle().fill(on ? Color.white : Self.toolFill))
                    }
                    .buttonStyle(.plain)
                }
            }
        case .ev:
            HStack(spacing: 12) {
                roundTool("arrow.uturn.backward") { camera.resetExposure() }
                roundTool(nil, text: "A", on: abs(camera.exposureBias) < 0.05) { camera.setExposureBias(0) }
                    Slider(value: Binding(
                        get: { Double(camera.exposureBias) },
                        set: { v in
                            let snapped = Float((v * 10).rounded() / 10)
                            if Int((snapped * 3).rounded()) != Int((camera.exposureBias * 3).rounded()) {
                                UISelectionFeedbackGenerator().selectionChanged()
                            }
                            camera.setExposureBias(abs(snapped) < 0.05 ? 0 : snapped)
                        }), in: -2...2)
                        .tint(.white)
            }
            .padding(.horizontal, 22)
        case .aperture:
            HStack(spacing: 12) {
                Image(systemName: "camera.aperture").font(.system(size: 18))
                // Left = open lens, strong blur.
                Slider(value: Binding(get: { log2(camera.aperture) }, set: { camera.aperture = pow(2, $0) }), in: log2(1.4)...4)
                    .tint(.white)
                    .disabled(camera.isRecording)
                roundTool(nil, text: "A", on: camera.captureMode == .photo && camera.portraitFocus == nil) {
                    if camera.captureMode == .photo { camera.setPortraitFocus(nil) } else { camera.autoCinematicFocus() }
                }
            }
            .padding(.horizontal, 22)
        case .temp:
            HStack(spacing: 12) {
                ZStack {
                    LinearGradient(colors: [Color(red: 0.4, green: 0.5, blue: 1), Color(red: 0.95, green: 0.6, blue: 0.35)],
                                   startPoint: .leading, endPoint: .trailing)
                        .frame(height: 32).clipShape(Capsule())
                    Slider(value: $camera.settings.temperature, in: -1...1).tint(.clear).padding(.horizontal, 6)
                }
                roundTool(nil, text: "A", on: abs(camera.settings.temperature) < 0.02) { camera.settings.temperature = 0 }
                roundTool("sun.max", on: abs(camera.settings.temperature - 0.25) < 0.02) { camera.settings.temperature = 0.25 }
                roundTool("lightbulb", on: abs(camera.settings.temperature + 0.5) < 0.02) { camera.settings.temperature = -0.5 }
            }
            .padding(.horizontal, 22)
        case .none:
            EmptyView()
        }
    }

    /// Works on black and on top of the picture.
    private static let toolFill = Color(white: 0.17).opacity(0.88)

    /// Kelvin shown for the look's warmth slider (warmer look = lower colour temperature light).
    private func kelvin(_ t: Double) -> Int { Int((5500 + t * 2500) / 50) * 50 }

    private func roundTool(_ icon: String?, text: String? = nil, on: Bool = false,
                           _ action: @escaping () -> Void) -> some View {
        Button {
            UISelectionFeedbackGenerator().selectionChanged()
            action()
        } label: {
            Group {
                if let icon { Image(systemName: icon).font(.system(size: 18, weight: .semibold)) }
                else { Text(text ?? "").font(.system(size: 20, weight: .medium)) }
            }
            .foregroundStyle(on ? Color.black : .white)
            .frame(width: 42, height: 42)
            .background(Circle().fill(on ? Color.white : Self.toolFill))
        }
        .buttonStyle(.plain)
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
        if camera.moonMode { focusPoint = nil; return }
        if camera.apertureActive { camera.setPortraitFocus(framePoint(p, in: size)) }
        if lock { camera.lockFocusExposure(at: device) } else { camera.focus(at: device) }
        scheduleFocusHide()
    }

    /// Maps a point in the (aspect-filled) viewfinder to the camera's landscape sensor coordinates.
    private func devicePoint(_ p: CGPoint, in size: CGSize) -> CGPoint {
        let f = framePoint(p, in: size)
        return camera.mainIsFront ? CGPoint(x: f.y, y: f.x) : CGPoint(x: f.y, y: 1 - f.x)
    }

    /// The same point in the camera's upright frame, 0…1.
    private func framePoint(_ p: CGPoint, in size: CGSize) -> CGPoint {
        let frameAspect: CGFloat = camera.captureMode == .video && !camera.dualLive ? 9.0 / 16.0 : 3.0 / 4.0
        let s = max(size.width / frameAspect, size.height)
        let dw = frameAspect * s, dh = s
        let px = (p.x + (dw - size.width) / 2) / dw
        let py = (p.y + (dh - size.height) / 2) / dh
        return CGPoint(x: min(max(px, 0), 1), y: min(max(py, 0), 1))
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

    // MARK: Icon row (5 icons, like Dazz) — replaced by the open tray
    @ViewBuilder
    private var iconRow: some View {
        if tray != nil {
            trayView.transition(.opacity)
        } else {
            HStack(spacing: 0) {
                PhotosPicker(selection: $pickerItem, matching: .any(of: [.images, .videos]), preferredItemEncoding: .current, photoLibrary: .shared()) {
                    icon("photo.badge.plus")
                }
                .accessibilityLabel(L("Import photo or video"))
                Button { camera.doubleExposure.toggle() } label: {
                    icon("square.on.square", on: camera.doubleExposure)
                }
                .disabled(camera.captureMode != .photo)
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
                Button { camera.flipCamera() } label: {
                    icon("arrow.triangle.2.circlepath")
                }
                .disabled((camera.isRecording && !camera.dualLive) || camera.dualHolding)
            }
            .padding(.horizontal, 24)
        }
    }

    /// All modes, under the shutter: swipe or tap.
    private var modeSwitch: some View {
        ModeStrip(modes: ShootMode.available, selected: camera.shootMode, locked: camera.isRecording || camera.isCapturing) { m in
            tray = nil
            coach.stop()
            camera.setMode(m)
        }
    }

    private func icon(_ name: String, on: Bool = false) -> some View {
        Image(systemName: name)
            .font(.system(size: 23, weight: .light))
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
        ZStack {
            shutterButton
            HStack {
                galleryButton
                Spacer()
                lookButton
            }
            .padding(.horizontal, 30)
        }
    }

    private var galleryButton: some View {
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
            .scaleEffect(thumbPop ? 1.15 : 1)
            .onChange(of: camera.lastThumbnail) { _, _ in
                // The new photo "lands" in the corner.
                withAnimation(.spring(response: 0.25, dampingFraction: 0.45)) { thumbPop = true }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) { thumbPop = false }
                }
            }
            .onTapGesture {
                guard !camera.isRecording else { return }
                coach.stop()
                camera.stop()
                showGallery = true
            }
    }

    private var shutterButton: some View {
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
            .scaleEffect(pressStart != nil ? 0.9 : 1)
            .animation(.easeOut(duration: 0.12), value: pressStart != nil)
            .contentShape(Circle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in shutterDown() }
                    .onEnded { _ in shutterUp() }
            )
    }

    private var lookButton: some View {
        Button { showLooks = true } label: {
            LookIcon(look: camera.look, size: 60)
                .overlay(alignment: .bottom) {
                    // Hangs below the icon, so the icon lines up with the last photo.
                    Text(camera.look.name)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.85))
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .frame(width: 88)
                        .offset(y: 18)
                }
        }
    }

    /// Tap = one photo; hold (photo mode, no timer) = burst.
    private func shutterDown() {
        guard pressStart == nil else { return }
        pressStart = Date()
        ShutterFeedback.shared.prepare()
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
        // Photos vibrate and click at the moment they are taken (ShutterFeedback).
        if camera.captureMode == .video || camera.timerSeconds > 0 {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        }
        let willCaptureNow = camera.captureMode == .photo && camera.countdown == 0 && camera.timerSeconds == 0
            && camera.burstShots == 0
        camera.shutter()
        if camera.captureMode == .photo && coach.phase != .off { coach.stop() }
        if willCaptureNow {
            flash = true
            withAnimation(.easeOut(duration: 0.25)) { flash = false }
        }
    }
}

/// Look + adjust drawer that slides up over the controls while the preview stays visible.
struct LookDrawer: View {
    @ObservedObject var camera: CameraModel
    /// Reported back, so the sheet is exactly as tall as what is in it.
    @Binding var height: CGFloat
    @State private var adjust = false
    @State private var suited: [FilmLook] = []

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
                HStack(spacing: 8) {
                    if !suited.isEmpty {
                        Label(L("Suits this"), systemImage: "wand.and.stars")
                            .font(.system(size: 11, weight: .medium)).foregroundStyle(.white.opacity(0.7))
                        LookChips(looks: suited, selected: camera.look.id) { camera.select($0) }
                    }
                }
                .frame(height: 30)
                LookPicker(selectedID: camera.look.id, activePresetID: camera.activePresetID,
                           onSelect: { camera.select($0) }, onSelectPreset: { camera.apply($0) },
                           referenceSource: { camera.latestFrame })
            }
        }
        .padding(.top, 22)
        .padding(.bottom, 10)
        .fixedSize(horizontal: false, vertical: true)
        .background(GeometryReader { g in
            Color.clear
                .onAppear { fit(g.size.height) }
                .onChange(of: g.size.height) { _, h in fit(h) }
        })
        .frame(maxHeight: .infinity, alignment: .top)
        .foregroundStyle(.white)
        .onAppear {
            if let f = camera.latestFrame { SceneLooks.suggest(for: f) { suited = $0 } }
        }
    }

    private func fit(_ h: CGFloat) {
        guard h > 60, abs(h - height) > 0.5 else { return }
        DispatchQueue.main.async { withAnimation(.easeInOut(duration: 0.25)) { height = h } }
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


/// Shown once: the three things that aren't obvious.
struct FirstRunTips: View {
    var done: () -> Void
    private let tips: [(String, String)] = [
        ("hand.draw", "Swipe left or right on the viewfinder to change the look"),
        ("camera.aperture", "Tap the number (24) to switch lens: 13, 24, 35, 50, 77"),
        ("wand.and.stars", "Tap the wand for help with framing"),
        ("ellipsis.circle", "Tap ••• for ratio, borders, date stamp and modes"),
        ("hand.tap", "Tap to focus, hold to lock, drag up or down for brightness"),
    ]

    var body: some View {
        ZStack {
            Color.black.opacity(0.55).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 16) {
                Text(L("Quick tips")).font(.system(size: 20, weight: .semibold))
                ForEach(tips, id: \.1) { t in
                    HStack(alignment: .top, spacing: 14) {
                        Image(systemName: t.0).font(.system(size: 20)).frame(width: 28)
                        Text(L(t.1)).font(.system(size: 15)).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Button(action: done) {
                    Text(L("Got it"))
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(Capsule().fill(Color.white))
                }
                .padding(.top, 6)
            }
            .foregroundStyle(.white)
            .padding(24)
            .background(RoundedRectangle(cornerRadius: 28, style: .continuous).fill(.ultraThinMaterial))
            .environment(\.colorScheme, .dark)
            .padding(.horizontal, 28)
        }
    }
}
