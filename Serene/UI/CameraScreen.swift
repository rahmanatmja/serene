import SwiftUI
import AVFoundation

struct CameraScreen: View {
    @StateObject private var camera = CameraModel()
    @State private var showAdjust = false
    @State private var flash = false
    @State private var focusPoint: CGPoint?
    @State private var showSettings = false
    @State private var showGallery = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 0) {
                header
                viewfinder
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.bottom, 6)
                if showAdjust {
                    AdjustPanel(settings: $camera.settings, onReset: camera.resetSettings)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                } else {
                    lookStrip
                        .transition(.opacity)
                }
                controls
            }

            if let toast = camera.toast {
                Text(toast)
                    .font(.footnote.weight(.medium))
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                    .onAppear {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { camera.toast = nil }
                    }
            }
        }
        .onAppear { camera.start() }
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
        HStack(spacing: 12) {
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
                .background(Capsule().fill(Color.red.opacity(0.2)))
                Spacer()
            }
            if camera.captureMode == .photo && camera.proRAWSupported {
                Button {
                    withAnimation(.easeOut(duration: 0.15)) { camera.toggleRAW() }
                } label: {
                    badge("RAW", on: camera.proRAW)
                }
            }
            if camera.captureMode == .photo {
                Button {
                    withAnimation(.easeOut(duration: 0.15)) { camera.toggleSaveMode() }
            } label: {
                    badge(camera.saveMode.badge, on: camera.saveMode == .editable)
                }
            }
            Button { showSettings = true } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 17))
                    .frame(width: 36, height: 36)
            }
            .foregroundStyle(.white.opacity(0.85))
        }
        .padding(.horizontal, 20)
        .frame(height: 44)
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
            ZStack(alignment: .bottom) {
                if camera.permission == .denied || camera.permission == .restricted {
                    VStack(spacing: 12) {
                        Text("Akses kamera ditolak").font(.headline)
                        Text("Buka Settings > Serene, lalu aktifkan Camera.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    FilmPreview(camera: camera)
                        .contentShape(Rectangle())
                        .onTapGesture { location in
                            tapToFocus(location, in: geo.size)
                        }
                }

                if let p = focusPoint {
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(Color.yellow, lineWidth: 1.5)
                        .frame(width: 64, height: 64)
                        .position(p)
                        .allowsHitTesting(false)
                }

                Color.black.opacity(flash ? 0.85 : 0)
                    .allowsHitTesting(false)

                zoomPills.padding(.bottom, 14)
            }
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .aspectRatio(camera.captureMode == .video ? 9.0 / 16.0 : 3.0 / 4.0, contentMode: .fit)
        .padding(.horizontal, 4)
    }

    private var zoomPills: some View {
        HStack(spacing: 6) {
            ForEach(Array(camera.zoomLabels.enumerated()), id: \.offset) { i, label in
                let selected = i == camera.zoomIndex
                Button {
                    camera.selectZoom(i)
                } label: {
                    Text(selected ? "\(label)×" : label)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(selected ? Color.yellow : .white)
                        .frame(width: 36, height: 36)
                        .background(Circle().fill(.black.opacity(0.45)))
                }
            }
        }
        .padding(4)
        .background(Capsule().fill(.black.opacity(0.25)))
    }

    private func tapToFocus(_ location: CGPoint, in size: CGSize) {
        focusPoint = location
        // Portrait UI -> landscape sensor coordinates.
        let devicePoint = CGPoint(x: location.y / size.height, y: 1 - location.x / size.width)
        camera.focus(at: devicePoint)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            if focusPoint == location { withAnimation { focusPoint = nil } }
        }
    }

    // MARK: Looks
    private var lookStrip: some View {
        LookStrip(selectedID: camera.look.id) { camera.select($0) }
    }

    // MARK: Bottom controls
    private var modeSwitch: some View {
        HStack(spacing: 26) {
            ForEach([CaptureMode.photo, .video], id: \.self) { m in
                Button {
                    withAnimation(.easeOut(duration: 0.2)) { camera.setCaptureMode(m) }
                } label: {
                    Text(m == .photo ? "FOTO" : "VIDEO")
                        .font(.system(size: 13, weight: .bold)).tracking(1.5)
                        .foregroundStyle(camera.captureMode == m ? Color.yellow : .white.opacity(0.6))
                }
                .disabled(camera.isRecording)
            }
        }
        .padding(.top, 6)
    }

    private var controls: some View {
        VStack(spacing: 0) {
        modeSwitch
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
        .padding(.top, 8)
        .padding(.bottom, 14)
        }
    }

    private func shoot() {
        let generator = UIImpactFeedbackGenerator(style: .medium)
        generator.impactOccurred()
        if camera.captureMode == .video {
            if camera.isRecording { camera.stopRecording() } else { camera.startRecording() }
            return
        }
        flash = true
        withAnimation(.easeOut(duration: 0.25)) { flash = false }
        camera.capture()
    }

}
