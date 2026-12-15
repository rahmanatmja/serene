import SwiftUI
import Photos
import PhotosUI
import AVKit

struct AssetItem: Identifiable, Hashable {
    let asset: PHAsset
    var id: String { asset.localIdentifier }
}

struct ImportedPhoto: Identifiable {
    let id = UUID()
    let data: Data
    let uti: String
}

enum GalleryFilter: String, CaseIterable, Identifiable {
    case all = "All", favorites = "Favorites", videos = "Videos"
    var id: String { rawValue }
}

final class GalleryModel: ObservableObject {
    @Published private(set) var all: [AssetItem] = []
    @Published var filter: GalleryFilter = .all
    @Published var denied = false
    @Published var loaded = false
    @Published private(set) var favorites: Set<String> = []

    var items: [AssetItem] {
        switch filter {
        case .all: return all
        case .favorites: return all.filter { favorites.contains($0.id) }
        case .videos: return all.filter { $0.asset.mediaType == .video }
        }
    }

    func load() {
        PhotoLibrary.shared.authorize { ok in
            let assets = ok ? PhotoLibrary.shared.albumAssets() : []
            DispatchQueue.main.async {
                self.denied = !ok
                self.all = assets.map(AssetItem.init)
                self.favorites = Set(assets.filter(\.isFavorite).map(\.localIdentifier))
                self.loaded = true
            }
        }
    }

    func isFavorite(_ item: AssetItem) -> Bool { favorites.contains(item.id) }

    func toggleFavorite(_ item: AssetItem) {
        let on = !favorites.contains(item.id)
        if on { favorites.insert(item.id) } else { favorites.remove(item.id) }
        PhotoLibrary.shared.setFavorite(item.asset, on) { ok in
            if !ok {
                DispatchQueue.main.async {
                    if on { self.favorites.remove(item.id) } else { self.favorites.insert(item.id) }
                }
            }
        }
    }
}

/// Serene's own gallery: shows the "Serene" album from the photo library.
struct GalleryView: View {
    var onClose: () -> Void
    @StateObject private var model = GalleryModel()
    @State private var viewing: AssetItem?
    @State private var pickerItem: PhotosPickerItem?
    @State private var importing: ImportedPhoto?
    @State private var loadingImport = false

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 2), count: 3)

    var body: some View {
        NavigationStack {
            Group {
                if model.denied {
                    VStack(spacing: 10) {
                        Text(L("Photo access denied")).font(.headline)
                        Text(L("Open Settings > Serene > Photos and choose Full Access."))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } else if model.loaded && model.all.isEmpty {
                    Text(L("No photos yet. Go take one!"))
                        .foregroundStyle(.secondary)
                } else {
                    ScrollViewReader { proxy in
                    ScrollView {
                        LazyVGrid(columns: columns, spacing: 2) {
                            ForEach(model.items) { item in
                                Color.white.opacity(0.06)
                                    .aspectRatio(1, contentMode: .fit)
                                    .overlay { AssetImage(asset: item.asset, size: CGSize(width: 360, height: 360), fill: true) }
                                    .clipped()
                                    .overlay(alignment: .bottomLeading) {
                                        if model.isFavorite(item) {
                                            Image(systemName: "heart.fill")
                                                .font(.system(size: 10))
                                                .foregroundStyle(.white)
                                                .padding(5)
                                                .shadow(radius: 2)
                                        }
                                    }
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
                                    .id(item.id)
                            }
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .defaultScrollAnchor(.bottom)
                    .onChange(of: model.items.count) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
                    .onChange(of: model.filter) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if !model.denied && !model.all.isEmpty {
                    Picker("", selection: $model.filter) {
                        ForEach(GalleryFilter.allCases) { f in Text(L(f.rawValue)).tag(f) }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 50)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
            .overlay { if loadingImport { ProgressView() } }
            .navigationTitle("Serene")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { onClose() } label: { Image(systemName: "camera") }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    PhotosPicker(selection: $pickerItem, matching: .images, photoLibrary: .shared()) {
                        Image(systemName: "plus")
                    }
                    Button {
                        if let url = URL(string: "photos-redirect://") { UIApplication.shared.open(url) }
                    } label: { Image(systemName: "photo.on.rectangle") }
                }
            }
        }
        .onAppear { model.load() }
        .onChange(of: pickerItem) { _, item in
            guard let item else { return }
            loadingImport = true
            let uti = item.supportedContentTypes.first?.identifier ?? "public.jpeg"
            item.loadTransferable(type: Data.self) { result in
                DispatchQueue.main.async {
                    loadingImport = false
                    pickerItem = nil
                    if case .success(let data?) = result {
                        importing = ImportedPhoto(data: data, uti: uti)
                    }
                }
            }
        }
        .fullScreenCover(item: $viewing) { item in
            PhotoViewer(items: model.items, start: item, gallery: model) { model.load() }
        }
        .fullScreenCover(item: $importing) { photo in
            EditorView(source: .imported(photo.data, uti: photo.uti)) { model.load() }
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

/// Full screen swipeable viewer with share / edit / copy-paste recipe / delete.
struct PhotoViewer: View {
    let items: [AssetItem]
    let start: AssetItem
    @ObservedObject var gallery: GalleryModel
    var onChanged: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selection: String = ""
    @State private var editing: AssetItem?
    @State private var shareURL: URL?
    @State private var versions: [String: Int] = [:]
    @State private var currentRecipe: FilmRecipe?
    @State private var busy = false
    @State private var toast: String?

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
                            ZoomableAsset(asset: item.asset, version: versions[item.id] ?? 0)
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
                    if current?.asset.mediaType == .image {
                        Menu {
                            Button {
                                RecipeClipboard.recipe = currentRecipe
                                toast = L("Recipe copied")
                            } label: { Label(L("Copy recipe"), systemImage: "doc.on.doc") }
                            .disabled(currentRecipe == nil)
                            Button(action: pasteRecipe) {
                                Label(L("Paste recipe"), systemImage: "doc.on.clipboard")
                            }
                            .disabled(RecipeClipboard.recipe == nil)
                        } label: {
                            Image(systemName: "ellipsis.circle").font(.system(size: 18))
                                .frame(width: 44, height: 44)
                        }
                    } else {
                        Color.clear.frame(width: 44, height: 44)
                    }
                }
                Spacer()
                HStack {
                    Button(action: share) { Image(systemName: "square.and.arrow.up") }
                    Spacer()
                    if let item = current {
                        Button { gallery.toggleFavorite(item) } label: {
                            Image(systemName: gallery.isFavorite(item) ? "heart.fill" : "heart")
                        }
                        Spacer()
                    }
                    if current?.asset.mediaType == .image {
                        Button { editing = current } label: {
                            Label(L("Edit"), systemImage: "slider.horizontal.3").labelStyle(.titleAndIcon)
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

            if busy { ProgressView().scaleEffect(1.4) }
            if let toast {
                ToastView(text: toast)
                    .onAppear { DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.toast = nil } }
            }
        }
        .onAppear { selection = start.id }
        .onChange(of: selection) { _, _ in loadRecipe() }
        .fullScreenCover(item: $editing) { item in
            EditorView(source: .asset(item.asset)) {
                versions[item.id, default: 0] += 1
                onChanged()
                loadRecipe()
            }
        }
        .sheet(isPresented: Binding(get: { shareURL != nil }, set: { if !$0 { shareURL = nil } })) {
            if let shareURL { ShareSheet(items: [shareURL]) }
        }
    }

    private func loadRecipe() {
        currentRecipe = nil
        guard let item = current, item.asset.mediaType == .image else { return }
        let id = item.id
        PhotoLibrary.shared.loadRecipe(item.asset) { recipe in
            DispatchQueue.main.async { if selection == id { currentRecipe = recipe } }
        }
    }

    private func pasteRecipe() {
        guard let item = current, var recipe = RecipeClipboard.recipe else { return }
        recipe.stamp = nil
        busy = true
        PhotoLibrary.shared.applyRecipe(recipe, to: item.asset) { result in
            DispatchQueue.main.async {
                busy = false
                switch result {
                case .success:
                    versions[item.id, default: 0] += 1
                    toast = L("Recipe applied")
                    onChanged()
                    loadRecipe()
                case .failure(let e):
                    toast = e.localizedDescription
                }
            }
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

/// Photo in the viewer: pinch / double-tap zoom and pan (UIScrollView), hold to see the original.
struct ZoomableAsset: View {
    let asset: PHAsset
    var version: Int = 0
    @State private var image: UIImage?
    @State private var original: UIImage?
    @State private var showOriginal = false

    var body: some View {
        ZStack(alignment: .top) {
            ZoomableImage(image: showOriginal ? (original ?? image) : image) { down in
                showOriginal = down
                if down {
                    UISelectionFeedbackGenerator().selectionChanged()
                    if original == nil { loadOriginal() }
                }
            }
            if image == nil { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            if showOriginal {
                Text(L("Original"))
                    .font(.system(size: 11, weight: .bold))
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Capsule().fill(.black.opacity(0.55)))
                    .padding(.top, 60)
            }
        }
        .onAppear(perform: load)
        .onChange(of: version) { _, _ in original = nil; load() }
    }

    private func request(_ v: PHImageRequestOptionsVersion, _ done: @escaping (UIImage) -> Void) {
        let o = PHImageRequestOptions()
        o.deliveryMode = .opportunistic
        o.isNetworkAccessAllowed = true
        o.version = v
        PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: 3000, height: 3000),
                                              contentMode: .aspectFit, options: o) { img, _ in
            if let img { done(img) }
        }
    }

    private func load() { request(.current) { image = $0 } }
    private func loadOriginal() { request(.original) { original = $0 } }
}

struct ZoomableImage: UIViewRepresentable {
    let image: UIImage?
    var onHold: (Bool) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator(onHold: onHold) }

    final class LayoutScrollView: UIScrollView {
        var onLayout: (() -> Void)?
        override func layoutSubviews() {
            super.layoutSubviews()
            onLayout?()
        }
    }

    func makeUIView(context: Context) -> LayoutScrollView {
        let sv = LayoutScrollView()
        sv.onLayout = { [weak coordinator = context.coordinator] in coordinator?.layoutIfResized() }
        sv.delegate = context.coordinator
        sv.minimumZoomScale = 1
        sv.maximumZoomScale = 6
        sv.showsHorizontalScrollIndicator = false
        sv.showsVerticalScrollIndicator = false
        sv.contentInsetAdjustmentBehavior = .never
        sv.bouncesZoom = true
        sv.backgroundColor = .clear
        let iv = UIImageView()
        iv.contentMode = .scaleAspectFit
        iv.isUserInteractionEnabled = true
        sv.addSubview(iv)
        context.coordinator.imageView = iv
        context.coordinator.scrollView = sv

        let dbl = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.doubleTap(_:)))
        dbl.numberOfTapsRequired = 2
        sv.addGestureRecognizer(dbl)
        let hold = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.hold(_:)))
        hold.minimumPressDuration = 0.3
        sv.addGestureRecognizer(hold)
        return sv
    }

    func updateUIView(_ sv: LayoutScrollView, context: Context) {
        context.coordinator.onHold = onHold
        guard let iv = context.coordinator.imageView else { return }
        if iv.image !== image {
            iv.image = image
            context.coordinator.layout()
        }
    }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        weak var imageView: UIImageView?
        weak var scrollView: UIScrollView?
        var onHold: (Bool) -> Void
        private var lastSize: CGSize = .zero

        init(onHold: @escaping (Bool) -> Void) { self.onHold = onHold }

        func layout() {
            guard let sv = scrollView, let iv = imageView else { return }
            let size = sv.bounds.size
            guard size.width > 0 else {
                DispatchQueue.main.async { self.layout() }
                return
            }
            if sv.zoomScale == 1 || size != lastSize {
                sv.zoomScale = 1
                iv.frame = CGRect(origin: .zero, size: size)
                sv.contentSize = size
                lastSize = size
            }
        }

        func layoutIfResized() {
            guard let sv = scrollView, sv.bounds.size != lastSize else { return }
            layout()
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

        func scrollViewDidZoom(_ sv: UIScrollView) {
            // Keep the photo centred while zooming out.
            guard let iv = imageView else { return }
            let dx = max(0, (sv.bounds.width - sv.contentSize.width) / 2)
            let dy = max(0, (sv.bounds.height - sv.contentSize.height) / 2)
            iv.center = CGPoint(x: sv.contentSize.width / 2 + dx, y: sv.contentSize.height / 2 + dy)
        }

        @objc func doubleTap(_ g: UITapGestureRecognizer) {
            guard let sv = scrollView, let iv = imageView else { return }
            if sv.zoomScale > 1.01 {
                sv.setZoomScale(1, animated: true)
            } else {
                let p = g.location(in: iv)
                let s: CGFloat = 2.5
                let w = sv.bounds.width / s, h = sv.bounds.height / s
                sv.zoom(to: CGRect(x: p.x - w / 2, y: p.y - h / 2, width: w, height: h), animated: true)
            }
        }

        @objc func hold(_ g: UILongPressGestureRecognizer) {
            switch g.state {
            case .began: onHold(true)
            case .ended, .cancelled, .failed: onHold(false)
            default: break
            }
        }
    }
}
