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
                Spacer(minLength: 8)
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
            Button {
                withAnimation(.easeOut(duration: 0.15)) { camera.toggleSaveMode() }
            } label: {
                Text(camera.saveMode.badge)
                    .font(.caption2.weight(.bold)).tracking(1.5)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(Capsule().fill(camera.saveMode == .editable ? Color.yellow.opacity(0.18) : .clear))
                    .overlay(Capsule().stroke(camera.saveMode == .editable ? Color.yellow : .white.opacity(0.4)))
                    .foregroundStyle(camera.saveMode == .editable ? Color.yellow : .white.opacity(0.8))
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
        .aspectRatio(3.0 / 4.0, contentMode: .fit)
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
                camera.stop()
                showGallery = true
            }

            Spacer()

            Button(action: shoot) {
                ZStack {
                    Circle().stroke(.white, lineWidth: 4).frame(width: 76, height: 76)
                    Circle().fill(camera.isCapturing ? Color.gray : .white).frame(width: 62, height: 62)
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
        .padding(.top, 10)
        .padding(.bottom, 18)
    }

    private func shoot() {
        let generator = UIImpactFeedbackGenerator(style: .medium)
        generator.impactOccurred()
        flash = true
        withAnimation(.easeOut(duration: 0.25)) { flash = false }
        camera.capture()
    }

}
