import SwiftUI
import Photos
import AVKit

struct AssetItem: Identifiable, Hashable {
    let asset: PHAsset
    var id: String { asset.localIdentifier }
}

final class GalleryModel: ObservableObject {
    @Published var items: [AssetItem] = []
    @Published var denied = false
    @Published var loaded = false

    func load() {
        PhotoLibrary.shared.authorize { ok in
            let assets = ok ? PhotoLibrary.shared.albumAssets() : []
            DispatchQueue.main.async {
                self.denied = !ok
                self.items = assets.map(AssetItem.init)
                self.loaded = true
            }
        }
    }
}

/// Serene's own gallery: shows the "Serene" album from the photo library.
struct GalleryView: View {
    var onClose: () -> Void
    @StateObject private var model = GalleryModel()
    @State private var viewing: AssetItem?

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 2), count: 3)

    var body: some View {
        NavigationStack {
            Group {
                if model.denied {
                    VStack(spacing: 10) {
                        Text("Akses galeri ditolak").font(.headline)
                        Text("Buka Settings > Serene > Photos, pilih Full Access.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } else if model.loaded && model.items.isEmpty {
                    Text("Belum ada foto. Jepret dulu!")
                        .foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        LazyVGrid(columns: columns, spacing: 2) {
                            ForEach(model.items) { item in
                                Color.white.opacity(0.06)
                                    .aspectRatio(1, contentMode: .fit)
                                    .overlay { AssetImage(asset: item.asset, size: CGSize(width: 360, height: 360), fill: true) }
                                    .clipped()
                                    .overlay(alignment: .bottomTrailing) {
                                        if item.asset.mediaType == .video {
                                            HStack(spacing: 3) {
                                                Image(systemName: "play.fill").font(.system(size: 9))
                                                Text(duration(item.asset.duration)).font(.system(size: 10, weight: .semibold))
                                            }
                                            .foregroundStyle(.white)
                                            .padding(4)
                                            .shadow(radius: 2)
                                        }
                                    }
                                    .contentShape(Rectangle())
                                    .onTapGesture { viewing = item }
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
            .navigationTitle("Serene")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { onClose() } label: { Image(systemName: "camera") }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        if let url = URL(string: "photos-redirect://") { UIApplication.shared.open(url) }
                    } label: { Image(systemName: "photo.on.rectangle") }
                }
            }
        }
        .onAppear { model.load() }
        .fullScreenCover(item: $viewing) { item in
            PhotoViewer(items: model.items, start: item) { model.load() }
        }
    }
}

private func duration(_ t: TimeInterval) -> String {
    let s = Int(t.rounded())
    return String(format: "%d:%02d", s / 60, s % 60)
}

/// Plays a video asset from the library.
struct AssetVideo: View {
    let asset: PHAsset
    @State private var player: AVPlayer?

    var body: some View {
        ZStack {
            if let player {
                VideoPlayer(player: player)
            } else {
                ProgressView()
            }
        }
        .onAppear {
            let o = PHVideoRequestOptions()
            o.isNetworkAccessAllowed = true
            o.version = .current
            PHImageManager.default().requestPlayerItem(forVideo: asset, options: o) { item, _ in
                guard let item else { return }
                DispatchQueue.main.async { player = AVPlayer(playerItem: item) }
            }
        }
        .onDisappear { player?.pause() }
    }
}

/// Loads a PHAsset image into SwiftUI.
struct AssetImage: View {
    let asset: PHAsset
    let size: CGSize
    var fill: Bool = false
    var version: Int = 0
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let image {
                if fill {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    Image(uiImage: image).resizable().scaledToFit()
                }
            }
        }
        .onAppear(perform: load)
        .onChange(of: version) { _, _ in load() }
    }

    private func load() {
        let o = PHImageRequestOptions()
        o.deliveryMode = .opportunistic
        o.isNetworkAccessAllowed = true
        o.version = .current
        PHImageManager.default().requestImage(for: asset, targetSize: size,
                                              contentMode: fill ? .aspectFill : .aspectFit,
                                              options: o) { img, _ in
            if let img { image = img }
        }
    }
}

/// Full screen swipeable viewer with share / edit / delete.
struct PhotoViewer: View {
    let items: [AssetItem]
    let start: AssetItem
    var onChanged: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selection: String = ""
    @State private var editing: AssetItem?
    @State private var shareURL: URL?
    @State private var versions: [String: Int] = [:]

    private var current: AssetItem? { items.first { $0.id == selection } }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            TabView(selection: $selection) {
                ForEach(items) { item in
                    Group {
                        if item.asset.mediaType == .video {
                            AssetVideo(asset: item.asset)
                        } else {
                            AssetImage(asset: item.asset, size: CGSize(width: 2400, height: 2400),
                                       version: versions[item.id] ?? 0)
                        }
                    }
                    .tag(item.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))

            VStack {
                HStack {
                    Button { dismiss() } label: {
                        Image(systemName: "chevron.down").font(.system(size: 18, weight: .semibold))
                            .frame(width: 44, height: 44)
                    }
                    Spacer()
                    if let date = current?.asset.creationDate {
                        Text(date, format: .dateTime.day().month().hour().minute())
                            .font(.footnote).foregroundStyle(.white.opacity(0.7))
                    }
                    Spacer()
                    Color.clear.frame(width: 44, height: 44)
                }
                Spacer()
                HStack {
                    Button(action: share) { Image(systemName: "square.and.arrow.up") }
                    Spacer()
                    if current?.asset.mediaType == .image {
                        Button { editing = current } label: {
                            Label("Edit", systemImage: "slider.horizontal.3").labelStyle(.titleAndIcon)
                        }
                    }
                    Spacer()
                    Button(role: .destructive, action: deleteCurrent) { Image(systemName: "trash") }
                }
                .font(.system(size: 20))
                .padding(.horizontal, 32)
                .padding(.vertical, 14)
                .background(.ultraThinMaterial)
            }
            .foregroundStyle(.white)
        }
        .onAppear { selection = start.id }
        .fullScreenCover(item: $editing) { item in
            EditorView(asset: item.asset) {
                versions[item.id, default: 0] += 1
                onChanged()
            }
        }
        .sheet(isPresented: Binding(get: { shareURL != nil }, set: { if !$0 { shareURL = nil } })) {
            if let shareURL { ShareSheet(items: [shareURL]) }
        }
    }

    private func share() {
        guard let asset = current?.asset else { return }
        if asset.mediaType == .video {
            let vo = PHVideoRequestOptions()
            vo.isNetworkAccessAllowed = true
            vo.version = .current
            PHImageManager.default().requestAVAsset(forVideo: asset, options: vo) { av, _, _ in
                guard let urlAsset = av as? AVURLAsset else { return }
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("Serene-\(Int(Date().timeIntervalSince1970)).\(urlAsset.url.pathExtension)")
                try? FileManager.default.removeItem(at: url)
                try? FileManager.default.copyItem(at: urlAsset.url, to: url)
                DispatchQueue.main.async { shareURL = url }
            }
            return
        }
        let o = PHImageRequestOptions()
        o.isNetworkAccessAllowed = true
        o.version = .current
        PHImageManager.default().requestImageDataAndOrientation(for: asset, options: o) { data, uti, _, _ in
            guard let data else { return }
            let ext = (uti ?? "").contains("heic") ? "heic" : "jpg"
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("Serene-\(Int(Date().timeIntervalSince1970)).\(ext)")
            try? data.write(to: url)
            DispatchQueue.main.async { shareURL = url }
        }
    }

    private func deleteCurrent() {
        guard let asset = current?.asset else { return }
        PhotoLibrary.shared.delete(asset) { ok in
            if ok {
                onChanged()
                dismiss()
            }
        }
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
