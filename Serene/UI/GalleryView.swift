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

enum GalleryFilter: Hashable {
    case all, favorites, videos
    /// Editable photos: the original is kept, so the look can be changed any time.
    case negatives
    case look(String)
}

final class GalleryModel: NSObject, ObservableObject, PHPhotoLibraryChangeObserver {
    @Published private(set) var all: [AssetItem] = []
    @Published var filter: GalleryFilter = .all
    @Published var denied = false
    @Published var loaded = false
    @Published private(set) var favorites: Set<String> = []

    var items: [AssetItem] { items(for: filter) }

    func items(for f: GalleryFilter) -> [AssetItem] {
        switch f {
        case .all: return all
        case .favorites: return all.filter { favorites.contains($0.id) }
        case .videos: return all.filter { $0.asset.mediaType == .video }
        case .negatives: return all.filter { $0.asset.mediaType == .image && $0.asset.hasAdjustments }
        case .look(let id): return all.filter { looks[$0.id] == id }
        }
    }

    /// Look per photo (from the index; Editable photos fill in from their recipe in the background).
    @Published private(set) var looks: [String: String] = [:]

    /// Looks used in the gallery, most photos first.
    var lookCounts: [(id: String, count: Int)] {
        var c: [String: Int] = [:]
        for item in all { if let l = looks[item.id] { c[l, default: 0] += 1 } }
        return c.map { ($0.key, $0.value) }.sorted { $0.1 > $1.1 }
    }

    private var backfilling = false

    /// Editable photos saved before the index existed: read their recipe once.
    private func backfillLooks() {
        guard !backfilling else { return }
        let missing = all.filter { $0.asset.mediaType == .image && $0.asset.hasAdjustments && looks[$0.id] == nil }
        guard !missing.isEmpty else { return }
        backfilling = true
        var found: [String: String] = [:]
        func next(_ i: Int) {
            guard i < missing.count else {
                // Published once at the end, not per photo: every update redraws the grid.
                DispatchQueue.main.async {
                    self.backfilling = false
                    if !found.isEmpty { self.looks.merge(found) { $1 } }
                }
                return
            }
            PhotoLibrary.shared.loadRecipe(missing[i].asset) { recipe in
                if let r = recipe {
                    LookIndex.shared.set(r.lookID, for: missing[i].id)
                    found[missing[i].id] = r.lookID
                }
                next(i + 1)
            }
        }
        next(0)
    }

    private var lastStamp: [String] = []
    private var observing = false

    deinit { if observing { PHPhotoLibrary.shared().unregisterChangeObserver(self) } }

    /// Photos changed (e.g. deleted in the Photos app) → refresh.
    func photoLibraryDidChange(_ changeInstance: PHChange) {
        DispatchQueue.main.async { self.load() }
    }

    func load() {
        if !observing {
            observing = true
            PHPhotoLibrary.shared().register(self)
        }
        PhotoLibrary.shared.authorize { ok in
            let assets = ok ? PhotoLibrary.shared.albumAssets() : []
            let stamp = assets.map { "\($0.localIdentifier)|\($0.modificationDate?.timeIntervalSince1970 ?? 0)|\($0.isFavorite)" }
            DispatchQueue.main.async {
                self.denied = !ok
                // Photos reports many changes that don't concern this album: leave the grid alone then.
                if self.loaded && stamp == self.lastStamp {
                    if self.looks != LookIndex.shared.all { self.looks = LookIndex.shared.all }
                    return
                }
                self.lastStamp = stamp
                self.all = assets.map(AssetItem.init)
                self.looks = LookIndex.shared.all
                self.backfillLooks()
                self.favorites = Set(assets.filter(\.isFavorite).map(\.localIdentifier))
                self.loaded = true
            }
        }
    }

    struct Day: Identifiable {
        let id: Date
        let title: String
        var items: [AssetItem]
    }

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("EEEE d MMMM yyyy")
        return f
    }()

    /// Items grouped by day (oldest day first, like the grid).
    var days: [Day] {
        let cal = Calendar.current
        var out: [Day] = []
        for item in items {
            let d = cal.startOfDay(for: item.asset.creationDate ?? .distantPast)
            if out.last?.id == d {
                out[out.count - 1].items.append(item)
            } else {
                let title: String
                if cal.isDateInToday(d) { title = L("Today") }
                else if cal.isDateInYesterday(d) { title = L("Yesterday") }
                else { title = Self.dayFormatter.string(from: d) }
                out.append(Day(id: d, title: title, items: [item]))
            }
        }
        return out
    }

    func isFavorite(_ item: AssetItem) -> Bool { favorites.contains(item.id) }

    func setFavorite(_ items: [AssetItem], _ on: Bool) {
        for i in items { if on { favorites.insert(i.id) } else { favorites.remove(i.id) } }
        PhotoLibrary.shared.setFavorite(items.map(\.asset), on) { _ in }
    }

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
    @State private var importingVideo: ImportedVideo?
    @State private var loadingImport = false
    @State private var selecting = false
    @State private var showRolls = false
    @State private var showMap = false
    @State private var showImport = false
    @State private var selected: Set<String> = []
    @State private var batchProgress: String?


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
                    GeometryReader { geo in grid(geo.safeAreaInsets) }
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) { floatingTop }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if selecting { selectionBar }
            }
            .overlay(alignment: .bottomLeading) {
                if !selecting {
                    Button { onClose() } label: {
                        Image(systemName: "camera.fill")
                            .font(.system(size: 24))
                            .foregroundStyle(.black)
                            .frame(width: 70, height: 70)
                            .background(Circle().fill(Color.white.opacity(0.9)))
                            .shadow(color: .black.opacity(0.4), radius: 10, y: 4)
                    }
                    .padding(.leading, 26)
                    .padding(.bottom, 14)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
            .overlay { if loadingImport { ProgressView() } }
            .overlay {
                if let batchProgress {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text(batchProgress).font(.footnote)
                    }
                    .padding(20)
                    .background(RoundedRectangle(cornerRadius: 16).fill(.ultraThinMaterial))
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(isPresented: $showRolls) { RollsView() }
            .navigationDestination(isPresented: $showMap) { PhotoMapView(items: model.all) }
        }
        .onAppear { model.load() }
        .onChange(of: model.all.map(\.id)) { _, ids in selected.formIntersection(ids) }
        .onChange(of: pickerItem) { _, item in
            guard let item else { return }
            loadingImport = true
            if item.isMovie {
                let picked = Date()
                item.loadTransferable(type: MovieFile.self) { result in
                    // Not before the photo library has closed completely.
                    DispatchQueue.main.asyncAfter(deadline: .now() + max(1 + picked.timeIntervalSinceNow, 0)) {
                        loadingImport = false
                        pickerItem = nil
                        if case .success(let film?) = result { importingVideo = ImportedVideo(url: film.url) }
                    }
                }
                return
            }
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
        .fullScreenCover(item: $importingVideo) { film in
            VideoFilterView(url: film.url, onSaved: { _ in model.load() }, onClose: { importingVideo = nil })
        }
        .fullScreenCover(item: $importing) { photo in
            EditorView(source: .imported(photo.data, uti: photo.uti)) { model.load() }
        }
    }
}

extension GalleryView {
    /// Floating controls over the grid: menu · filter · select (like Dazz).
    var floatingTop: some View {
        let rollReady = RollStore.shared.rolls.contains { !$0.developed && $0.isReady }
        return HStack {
            Menu {
                Button { showImport = true } label: { Label(L("Import photo or video"), systemImage: "plus") }
                Button { showRolls = true } label: {
                    Label(L("Film rolls"), systemImage: rollReady ? "film.fill" : "film")
                }
                Button { showMap = true } label: { Label(L("Map"), systemImage: "map") }
                Button {
                    if let url = URL(string: "photos-redirect://") { UIApplication.shared.open(url) }
                } label: { Label(L("Open Photos app"), systemImage: "photo.on.rectangle") }
            } label: {
                Image(systemName: rollReady ? "ellipsis.circle.fill" : "ellipsis")
                    .font(.system(size: 18, weight: .semibold))
                    .frame(width: 50, height: 50)
                    .background(Circle().fill(.ultraThinMaterial))
            }
            Spacer()
            Menu {
                filterButton(.all, L("All photos"), "square.grid.2x2")
                filterButton(.favorites, L("Favorites"), "heart")
                filterButton(.videos, L("Videos"), "video")
                filterButton(.negatives, L("Negatives"), "film")
                if !model.lookCounts.isEmpty {
                    Section(L("Looks")) {
                        ForEach(model.lookCounts, id: \.id) { entry in
                            let look = FilmLook.find(entry.id)
                            Button {
                                model.filter = .look(entry.id)
                            } label: {
                                Label("\(look.name)  ·  \(entry.count)", systemImage: LookIcon.symbol(for: look))
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    Text(filterName(model.filter)).font(.system(size: 17, weight: .semibold)).lineLimit(1)
                    Image(systemName: "chevron.down").font(.system(size: 13, weight: .bold))
                }
                .padding(.horizontal, 20)
                .frame(height: 50)
                .background(Capsule().fill(.ultraThinMaterial))
            }
            Spacer()
            Button {
                selecting.toggle()
                selected = []
            } label: {
                Image(systemName: selecting ? "xmark" : "checkmark.square")
                    .font(.system(size: 18, weight: .semibold))
                    .frame(width: 50, height: 50)
                    .background(Circle().fill(.ultraThinMaterial))
            }
            .disabled(model.all.isEmpty)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        // Dark behind the clock, so a day title never shows through it.
        .background(LinearGradient(stops: [.init(color: .black.opacity(0.95), location: 0),
                                           .init(color: .black.opacity(0.85), location: 0.45),
                                           .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom)
            .ignoresSafeArea(edges: .top))
        .photosPicker(isPresented: $showImport, selection: $pickerItem, matching: .any(of: [.images, .videos]), preferredItemEncoding: .current, photoLibrary: .shared())
    }

    func filterName(_ f: GalleryFilter) -> String {
        switch f {
        case .all: return L("All photos")
        case .favorites: return L("Favorites")
        case .videos: return L("Videos")
        case .negatives: return L("Negatives")
        case .look(let id): return FilmLook.find(id).name
        }
    }

    @ViewBuilder
    func filterButton(_ f: GalleryFilter, _ title: String, _ icon: String) -> some View {
        Button { model.filter = f } label: {
            Label("\(title)  ·  \(model.items(for: f).count)", systemImage: model.filter == f ? "checkmark" : icon)
        }
    }

    func grid(_ safe: EdgeInsets) -> some View {
        PhotoGrid(days: model.days, favorites: model.favorites, selecting: selecting, selected: selected,
                  filter: model.filter,
                  // Bottom: room for the floating camera button.
                  insets: UIEdgeInsets(top: safe.top, left: 0, bottom: safe.bottom + (selecting ? 8 : 96), right: 0),
                  onTap: tapped, onHold: held)
            .ignoresSafeArea()
    }

    private func tapped(_ item: AssetItem) {
        if selecting {
            if selected.contains(item.id) { selected.remove(item.id) } else { selected.insert(item.id) }
        } else {
            viewing = item
        }
    }

    private func held(_ item: AssetItem) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        selecting = true
        selected.insert(item.id)
    }

    private var selectedItems: [AssetItem] { model.all.filter { selected.contains($0.id) } }

    private var selectionBar: some View {
        let items = selectedItems
        let allFav = !items.isEmpty && items.allSatisfy { model.isFavorite($0) }
        return HStack {
            Button {
                model.setFavorite(items, !allFav)
            } label: { Image(systemName: allFav ? "heart.slash" : "heart") }
            .disabled(items.isEmpty)
            Spacer().frame(width: 24)
            Button { pasteRecipe(to: items) } label: { Image(systemName: "doc.on.clipboard") }
                .disabled(items.isEmpty || RecipeClipboard.recipe == nil || batchProgress != nil)
            Spacer()
            Text(items.isEmpty ? L("Select photos") : LF("%d selected", items.count))
                .font(.system(size: 14, weight: .semibold))
            Spacer()
            Button(role: .destructive) {
                PhotoLibrary.shared.delete(items.map(\.asset)) { ok in
                    if ok {
                        selected = []
                        selecting = false
                        model.load()
                    }
                }
            } label: { Image(systemName: "trash") }
            .disabled(items.isEmpty)
        }
        .font(.system(size: 20))
        .foregroundStyle(.white)
        .padding(.horizontal, 30)
        .padding(.vertical, 14)
        .background(.ultraThinMaterial)
    }
}

extension GalleryView {
    /// Applies the copied recipe to every selected photo, one at a time.
    func pasteRecipe(to items: [AssetItem]) {
        guard var recipe = RecipeClipboard.recipe else { return }
        recipe.stamp = nil
        let photos = items.filter { $0.asset.mediaType == .image }
        guard !photos.isEmpty else { return }
        var failed = 0
        func next(_ i: Int) {
            guard i < photos.count else {
                batchProgress = nil
                if failed > 0 { print("Serene: \(failed) photos failed") }
                selecting = false
                selected = []
                model.load()
                return
            }
            batchProgress = LF("Applying recipe %d of %d", i + 1, photos.count)
            PhotoLibrary.shared.applyRecipe(recipe, to: photos[i].asset) { result in
                DispatchQueue.main.async {
                    if case .failure = result { failed += 1 }
                    next(i + 1)
                }
            }
        }
        next(0)
    }
}

private func duration(_ t: TimeInterval) -> String {
    let s = Int(t.rounded())
    return String(format: "%d:%02d", s / 60, s % 60)
}

/// Plays a video asset from the library.
/// Video page: shows a still with a big play button first; tap to play / pause.
/// Uses its own controls (no system player chrome), so nothing overlaps Serene's bars.
struct AssetVideo: View {
    let asset: PHAsset
    var active: Bool = true
    @State private var player: AVPlayer?
    @State private var playing = false
    @State private var progress: Double = 0
    @State private var duration: Double = 0
    @State private var timeToken: Any?
    @State private var endToken: NSObjectProtocol?

    var body: some View {
        ZStack {
            AssetImage(asset: asset, size: CGSize(width: 1600, height: 1600))
                .opacity(playing || progress > 0 ? 0 : 1)
            if let player {
                PlayerLayerView(player: player)
                    .opacity(playing || progress > 0 ? 1 : 0)
            }
            Color.clear.contentShape(Rectangle())
                .onTapGesture { toggle() }
            if !playing {
                Image(systemName: "play.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(.white)
                    .frame(width: 84, height: 84)
                    .background(Circle().fill(.ultraThinMaterial))
                    .environment(\.colorScheme, .dark)
                    .allowsHitTesting(false)
            }
            if duration > 0 && (playing || progress > 0) {
                VStack {
                    Spacer()
                    HStack(spacing: 10) {
                        Text(time(progress * duration))
                        Slider(value: Binding(get: { progress }, set: { v in
                            progress = v
                            player?.seek(to: CMTime(seconds: v * duration, preferredTimescale: 600),
                                         toleranceBefore: .zero, toleranceAfter: .zero)
                        }), in: 0...1)
                        .tint(.white)
                        Text(time(duration))
                    }
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 10)
                    .padding(.top, 36)
                    .background(LinearGradient(colors: [.clear, .black.opacity(0.6)], startPoint: .top, endPoint: .bottom))
                }
            }
        }
        .aspectRatio(CGFloat(max(asset.pixelWidth, 1)) / CGFloat(max(asset.pixelHeight, 1)), contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear(perform: prepare)
        .onChange(of: active) { _, on in if !on { pause() } }
        .onDisappear {
            pause()
            if let timeToken { player?.removeTimeObserver(timeToken) }
            if let endToken { NotificationCenter.default.removeObserver(endToken) }
        }
    }

    private func prepare() {
        guard player == nil else { return }
        let o = PHVideoRequestOptions()
        o.isNetworkAccessAllowed = true
        o.version = .current
        PHImageManager.default().requestPlayerItem(forVideo: asset, options: o) { item, _ in
            guard let item else { return }
            DispatchQueue.main.async {
                let p = AVPlayer(playerItem: item)
                player = p
                duration = asset.duration
                timeToken = p.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 20), queue: .main) { t in
                    if duration > 0 { progress = min(max(t.seconds / duration, 0), 1) }
                }
                endToken = NotificationCenter.default.addObserver(
                    forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { _ in
                    playing = false
                    progress = 0
                    p.seek(to: .zero)
                }
            }
        }
    }

    private func toggle() { playing ? pause() : play() }
    private func play() { player?.play(); playing = player != nil }
    private func pause() { player?.pause(); playing = false }

    private func time(_ s: Double) -> String {
        let t = Int(s.rounded())
        return String(format: "%d:%02d", t / 60, t % 60)
    }
}

/// Bare AVPlayerLayer (no controls).
struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer
    final class V: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
    func makeUIView(context: Context) -> V {
        let v = V()
        v.playerLayer.player = player
        v.playerLayer.videoGravity = .resizeAspect
        v.backgroundColor = .clear
        return v
    }
    func updateUIView(_ v: V, context: Context) { v.playerLayer.player = player }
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
    @State private var editingVideo: ImportedVideo?
    @State private var shareURL: URL?
    @State private var versions: [String: Int] = [:]
    @State private var currentRecipe: FilmRecipe?
    @State private var busy = false
    @State private var toast: String?
    @State private var playingLive: String?

    /// Live list from the gallery, so deletions elsewhere show up here too.
    private var liveItems: [AssetItem] { gallery.loaded ? gallery.items : items }
    private var current: AssetItem? { liveItems.first { $0.id == selection } }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            TabView(selection: $selection) {
                ForEach(liveItems) { item in
                    Group {
                        if item.asset.mediaType == .video {
                            AssetVideo(asset: item.asset, active: selection == item.id && editingVideo == nil && !busy)
                        } else {
                            ZoomableAsset(asset: item.asset, version: versions[item.id] ?? 0)
                        }
                    }
                    // Between the two bars, so nothing runs underneath them.
                    .padding(.top, 54).padding(.bottom, 80)
                    .tag(item.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))

            if let id = playingLive, let item = liveItems.first(where: { $0.id == id }) {
                LivePhotoPlayer(asset: item.asset) { playingLive = nil }
                    .ignoresSafeArea()
                    .onTapGesture { playingLive = nil }
            }

            VStack {
                LinearGradient(colors: [.black.opacity(0.8), .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: 130)
                Spacer()
                LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .top, endPoint: .bottom)
                    .frame(height: 150)
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)

            VStack {
                ZStack {
                    viewerTitle
                    HStack {
                        Button { dismiss() } label: {
                            Image(systemName: "chevron.down").font(.system(size: 18, weight: .semibold))
                                .frame(width: 44, height: 44)
                        }
                        if let item = current, item.asset.mediaSubtypes.contains(.photoLive) {
                            Button { playingLive = item.id } label: {
                                Image(systemName: "livephoto.play").font(.system(size: 18))
                                    .frame(width: 44, height: 44)
                            }
                        }
                        Spacer()
                        if current?.asset.mediaType == .image { recipeMenu }
                    }
                }
                .padding(.horizontal, 6)
                Spacer()
                // Bottom bar like Dazz: share · [edit, favourite] · delete
                HStack(spacing: 14) {
                    circleButton("square.and.arrow.up", action: share)
                    Spacer()
                    HStack(spacing: 34) {
                        if current?.asset.mediaType == .image {
                            Button { editing = current } label: { Image(systemName: "slider.horizontal.3") }
                        } else if let item = current {
                            Button { editVideo(item) } label: { Image(systemName: "slider.horizontal.3") }
                                .accessibilityLabel(L("Edit"))
                                .disabled(busy)
                        }
                        if let item = current {
                            Button { gallery.toggleFavorite(item) } label: {
                                Image(systemName: gallery.isFavorite(item) ? "heart.fill" : "heart")
                                    .foregroundStyle(gallery.isFavorite(item) ? Color.pink : .white)
                            }
                        }
                    }
                    .font(.system(size: 22))
                    .padding(.horizontal, 30)
                    .frame(height: 60)
                    .background(Capsule().fill(Color.white.opacity(0.12)))
                    Spacer()
                    circleButton("trash", action: deleteCurrent)
                }
                .padding(.horizontal, 22)
                .padding(.bottom, 8)
            }
            .foregroundStyle(.white)

            if busy { ProgressView().scaleEffect(1.4) }
            if let toast {
                ToastView(text: toast)
                    .onAppear { DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.toast = nil } }
            }
        }
        .onAppear { selection = start.id }
        .onChange(of: selection) { _, _ in loadRecipe(); playingLive = nil; prepareNeighbours() }
        .onChange(of: liveItems.map(\.id)) { _, ids in
            if ids.isEmpty { dismiss() } else if !ids.contains(selection) { selection = ids.last ?? "" }
        }
        .fullScreenCover(item: $editingVideo, onDismiss: onChanged) { film in
            VideoFilterView(url: film.url, lookID: film.lookID, onSaved: { toast = $0 }, onClose: { editingVideo = nil })
        }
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

    /// Look and date, in the middle of the top bar.
    private var viewerTitle: some View {
        VStack(spacing: 1) {
            if let name = currentLookName {
                Text("#\(name)").font(.system(size: 15, weight: .bold)).lineLimit(1).minimumScaleFactor(0.7)
            }
            if let date = current?.asset.creationDate {
                Text(date, format: .dateTime.day().month().hour().minute())
                    .font(.system(size: 12)).foregroundStyle(.white.opacity(0.65))
            }
        }
        .frame(maxWidth: 200, minHeight: 44)
    }

    private var recipeMenu: some View {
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
    }

    /// Works on a copy, so the film in the library is never touched.
    private func editVideo(_ item: AssetItem) {
        busy = true
        let look = gallery.looks[item.id] ?? LookIndex.shared.look(for: item.id)
        MovieFile.copy(item.asset) { url in
            busy = false
            if let url { editingVideo = ImportedVideo(url: url, lookID: look) } else { toast = L("Could not open the video") }
        }
    }

    private func prepareNeighbours() {
        let list = liveItems
        guard let i = list.firstIndex(where: { $0.id == selection }) else { return }
        GalleryImages.prepare(list[max(0, i - 2)...min(list.count - 1, i + 2)].map(\.asset))
    }

    private func circleButton(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 21))
                .frame(width: 60, height: 60)
                .background(Circle().fill(Color.white.opacity(0.12)))
        }
    }

    /// Look used for the current photo: from its recipe, else from the look index.
    private var currentLookName: String? {
        guard let item = current else { return nil }
        if let r = currentRecipe { return FilmLook.find(r.lookID).name }
        if let id = gallery.looks[item.id] ?? LookIndex.shared.look(for: item.id) { return FilmLook.find(id).name }
        return nil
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
                    .padding(.top, 8)
            }
        }
        .onAppear(perform: load)
        .onChange(of: version) { _, _ in original = nil; load() }
    }

    private func request(_ v: PHImageRequestOptionsVersion, _ size: CGSize,
                         _ done: @escaping (UIImage, _ final: Bool) -> Void) {
        GalleryImages.manager.requestImage(for: asset, targetSize: size, contentMode: .aspectFit,
                                           options: GalleryImages.options(v)) { img, info in
            if let img { done(img, (info?[PHImageResultIsDegradedKey] as? Bool) != true) }
        }
    }

    /// Screen size first (usually loaded ahead), then the detail for zooming in.
    private func load() {
        request(.current, GalleryImages.screenSize) { small, final in
            image = small
            guard final else { return }
            request(.current, CGSize(width: 3000, height: 3000)) { big, done in if done { image = big } }
        }
    }
    private func loadOriginal() {
        request(.original, CGSize(width: 3000, height: 3000)) { img, _ in original = img }
    }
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
        sv.clipsToBounds = false     // zoomed in, the photo may use the space behind the bars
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

/// Plays a Live Photo once, then calls `onEnd`.
struct LivePhotoPlayer: UIViewRepresentable {
    let asset: PHAsset
    var onEnd: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onEnd: onEnd) }

    func makeUIView(context: Context) -> PHLivePhotoView {
        let v = PHLivePhotoView()
        v.contentMode = .scaleAspectFit
        v.backgroundColor = .black
        v.delegate = context.coordinator
        let o = PHLivePhotoRequestOptions()
        o.isNetworkAccessAllowed = true
        o.deliveryMode = .highQualityFormat
        o.version = .current
        PHImageManager.default().requestLivePhoto(for: asset, targetSize: PHImageManagerMaximumSize,
                                                  contentMode: .aspectFit, options: o) { live, info in
            guard let live, (info?[PHImageResultIsDegradedKey] as? Bool) != true else {
                if live == nil { DispatchQueue.main.async { onEnd() } }
                return
            }
            DispatchQueue.main.async {
                v.livePhoto = live
                v.startPlayback(with: .full)
            }
        }
        return v
    }

    func updateUIView(_ v: PHLivePhotoView, context: Context) {}

    final class Coordinator: NSObject, PHLivePhotoViewDelegate {
        let onEnd: () -> Void
        init(onEnd: @escaping () -> Void) { self.onEnd = onEnd }
        func livePhotoView(_ v: PHLivePhotoView, didEndPlaybackWith style: PHLivePhotoViewPlaybackStyle) {
            onEnd()
        }
    }
}
