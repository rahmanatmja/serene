import SwiftUI
import AVFoundation

struct CameraScreen: View {
    @StateObject private var camera = CameraModel()
    @State private var showAdjust = false
    @State private var flash = false
    @State private var focusPoint: CGPoint?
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
            if phase == .active { camera.start() } else if phase == .background { camera.stop() }
        }
    }

    // MARK: Header
    private var header: some View {
        HStack {
            Text("serene")
                .font(.system(size: 20, weight: .semibold, design: .serif))
                .italic()
            Spacer()
            Text("BAKE")
                .font(.caption2.weight(.bold)).tracking(1.5)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .overlay(Capsule().stroke(.white.opacity(0.4)))
                .foregroundStyle(.white.opacity(0.7))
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
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(FilmLook.all) { look in
                        let selected = look.id == camera.look.id
                        Button {
                            withAnimation(.easeOut(duration: 0.15)) { camera.select(look) }
                            withAnimation { proxy.scrollTo(look.id, anchor: .center) }
                        } label: {
                            VStack(spacing: 6) {
                                LookSwatch(look: look)
                                    .frame(width: 54, height: 54)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10)
                                            .stroke(selected ? Color.yellow : .clear, lineWidth: 2)
                                    )
                                Text(look.name)
                                    .font(.system(size: 11, weight: selected ? .bold : .regular))
                                    .foregroundStyle(selected ? Color.yellow : .white.opacity(0.75))
                            }
                        }
                        .id(look.id)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
        .frame(height: 84)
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
            .onTapGesture { openPhotos() }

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

    private func openPhotos() {
        if let url = URL(string: "photos-redirect://") { UIApplication.shared.open(url) }
    }
}

/// Small colour chip that hints at each look without rendering a photo.
struct LookSwatch: View {
    let look: FilmLook

    private var colors: [Color] {
        switch look.id {
        case "classic_chrome": return [Color(red: 0.35, green: 0.38, blue: 0.40), Color(red: 0.78, green: 0.72, blue: 0.62)]
        case "classic_neg":    return [Color(red: 0.18, green: 0.32, blue: 0.32), Color(red: 0.86, green: 0.70, blue: 0.64)]
        case "eterna":         return [Color(red: 0.16, green: 0.24, blue: 0.27), Color(red: 0.62, green: 0.56, blue: 0.48)]
        case "velvia":         return [Color(red: 0.05, green: 0.35, blue: 0.55), Color(red: 0.95, green: 0.35, blue: 0.15)]
        case "portra_400":     return [Color(red: 0.45, green: 0.50, blue: 0.52), Color(red: 0.96, green: 0.80, blue: 0.66)]
        case "gold_200":       return [Color(red: 0.55, green: 0.42, blue: 0.22), Color(red: 1.00, green: 0.82, blue: 0.40)]
        case "cinestill_800t": return [Color(red: 0.08, green: 0.22, blue: 0.35), Color(red: 0.95, green: 0.35, blue: 0.25)]
        case "ccd_2005":       return [Color(red: 0.30, green: 0.45, blue: 0.70), Color(red: 0.92, green: 0.92, blue: 0.98)]
        case "acros":          return [Color(white: 0.1), Color(white: 0.85)]
        default:               return [Color(white: 0.35), Color(white: 0.7)]
        }
    }

    var body: some View {
        RoundedRectangle(cornerRadius: 10)
            .fill(LinearGradient(colors: colors, startPoint: .bottomLeading, endPoint: .topTrailing))
    }
}
