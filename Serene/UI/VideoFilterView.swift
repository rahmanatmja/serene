import SwiftUI
import AVFoundation
import CoreImage
import CoreTransferable
import PhotosUI
import UniformTypeIdentifiers

/// A film from the photo library, copied into the app's temporary folder.
struct MovieFile: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { got in
            let to = fresh(got.file.pathExtension)
            try FileManager.default.copyItem(at: got.file, to: to)
            return MovieFile(url: to)
        }
    }

    /// A place for the copy; copies of earlier edits that were cut short go away.
    static func fresh(_ ext: String) -> URL {
        let tmp = FileManager.default.temporaryDirectory
        for f in (try? FileManager.default.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil)) ?? []
        where f.lastPathComponent.hasPrefix("import-") { try? FileManager.default.removeItem(at: f) }
        return tmp.appendingPathComponent("import-\(UUID().uuidString).\(ext.isEmpty ? "mov" : ext)")
    }

    /// Copies a film of the library, from iCloud if needed.
    static func copy(_ asset: PHAsset, done: @escaping (URL?) -> Void) {
        let all = PHAssetResource.assetResources(for: asset)
        guard let r = all.first(where: { $0.type == .fullSizeVideo }) ?? all.first(where: { $0.type == .video }) else { done(nil); return }
        let to = fresh((r.originalFilename as NSString).pathExtension), o = PHAssetResourceRequestOptions()
        o.isNetworkAccessAllowed = true
        PHAssetResourceManager.default().writeData(for: r, toFile: to, options: o) { e in
            DispatchQueue.main.async { done(e == nil ? to : nil) }
        }
    }
}

struct ImportedVideo: Identifiable {
    let id = UUID()
    let url: URL
    /// Look that is already in the picture, for the name in the gallery.
    var lookID: String?
}

extension PhotosPickerItem {
    var isMovie: Bool {
        supportedContentTypes.contains { $0.conforms(to: .movie) } && !supportedContentTypes.contains { $0.conforms(to: .image) }
    }
}

final class VideoFilterModel: ObservableObject {
    /// What the pictures are drawn with; read from the video threads.
    private final class Box {
        private let lock = NSLock()
        private var value: (look: FilmLook, settings: FilmSettings, plain: Bool)
        init(_ look: FilmLook, _ settings: FilmSettings) { value = (look, settings, false) }
        var now: (look: FilmLook, settings: FilmSettings, plain: Bool) {
            get { lock.lock(); defer { lock.unlock() }; return value }
            set { lock.lock(); value = newValue; lock.unlock() }
        }
    }

    @Published var look = FilmLook.natural { didSet { push() } }
    @Published var settings = FilmLook.natural.defaults { didSet { push() } }
    @Published var activePresetID: String?
    @Published var plain = false { didSet { push() } }
    enum Output: String, CaseIterable, Identifiable {
        case video, live, photo
        var id: String { rawValue }
        var label: String { self == .video ? L("Video") : self == .live ? "Live" : L("Photo") }
    }
    /// What is made of the film.
    @Published var output = Output.video { didSet { if output != oldValue { outputChanged() } } }
    @Published private var pieces: [Output: VideoSpan] = [:]
    /// The still of the Live Photo, in seconds of the film.
    @Published private(set) var still = 0.0
    @Published var volume = 1.0 { didSet { player.currentItem?.audioMix = source.flatMap { VideoLook.mix($0, volume: volume) } } }
    @Published var shape = VideoShape() { didSet { if shape != oldValue && (!cropping || shape.turns != oldValue.turns) { rebuild() } } }
    /// Crop page: the whole picture is shown, with the cut-out drawn over it.
    @Published var cropping = false { didSet { if cropping != oldValue { rebuild() } } }
    @Published var note: String?
    @Published private(set) var natural = CGSize(width: 3, height: 4)
    @Published private(set) var ready = false
    @Published private(set) var playing = false
    @Published private(set) var seconds = 0.0
    @Published private(set) var length = 0.0
    /// 0…1 while saving.
    @Published private(set) var progress: Double?
    @Published var error: String?

    let player = AVPlayer()
    private let url: URL
    private let baseLook: String?
    private(set) var source: VideoLook.Source?
    private let box = Box(FilmLook.natural, FilmLook.natural.defaults)
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let effectSeed = Int.random(in: 0..<1000)
    private var shown: AVMutableVideoComposition?
    private var ticker: Any?
    private var ender: NSObjectProtocol?
    private var redrawing = false, redrawAgain = false
    private var export: AVAssetExportSession?
    private var poll: Timer?
    private var loading = false

    init(url: URL, baseLook: String? = nil) {
        self.url = url
        self.baseLook = baseLook
    }

    @MainActor
    func load() async {
        guard !ready, !loading else { return }
        loading = true
        defer { loading = false }
        do {
            let film = try await VideoLook.open(url)
            source = film
            length = film.seconds
            natural = film.size
            pieces = [.video: VideoSpan(length: length, least: 0.3, most: length),
                      .live: VideoSpan(length: length, least: 0.5, most: 3)]
            still = pieces[.live].map { $0.lo + $0.duration / 2 } ?? 0
            // Smaller while choosing, so it plays smoothly; saving uses every pixel.
            let c = try await VideoLook.composition(film, longest: 1280, context: context, paint: paint(box))
            shown = c
            let item = AVPlayerItem(asset: film.asset)
            item.videoComposition = c
            player.replaceCurrentItem(with: item)
            ticker = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) { [weak self] t in
                guard let self, self.playing else { return }
                // Past the end of the chosen piece: round again.
                if t.seconds > self.span.hi + 0.15 { self.playPiece() } else { self.seconds = t.seconds }
            }
            ender = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
                guard let self else { return }
                if self.playing { self.playPiece() }
            }
            ready = true
            toggle()
        } catch {
            let e = error as NSError
            self.error = L("Could not open the video") + "\n\(e.domain) \(e.code)"
        }
    }

    // MARK: The chosen piece
    var span: VideoSpan {
        get { output == .photo ? VideoSpan(length: length, least: 0, most: length) : pieces[output] ?? VideoSpan(length: length, least: 0, most: length) }
        set {
            pieces[output] = newValue
            if output == .live { still = min(max(still, newValue.lo), max(newValue.hi - 0.05, newValue.lo)) }
        }
    }

    private func outputChanged() {
        pause()
        error = nil
        if output == .live, var p = pieces[.live] {
            // Around the moment on the screen.
            p = VideoSpan(length: length, least: p.least, most: p.most, around: seconds)
            pieces[.live] = p
            still = min(max(seconds, p.lo), max(p.hi - 0.05, p.lo))
        }
        markEnd()
        if output == .photo { stepFrame(0) }
    }

    /// The player stops exactly at the end of the piece (and then starts again).
    private func markEnd() {
        player.currentItem?.forwardPlaybackEndTime = span.hi < length - 0.03 ? CMTime(seconds: span.hi, preferredTimescale: 600) : .invalid
    }

    func moveStart(_ t: Double) { pause(); span.start(t); markEnd(); scrub(span.lo) }
    func moveEnd(_ t: Double) { pause(); span.end(t); markEnd(); scrub(max(span.hi - 0.04, span.lo)) }

    func movePiece(_ t: Double) {
        let into = still - span.lo
        span.move(to: t)
        still = min(span.lo + into, max(span.hi - 0.05, span.lo))
        markEnd()
        scrub(still)
    }

    func pickStill(_ t: Double) {
        pause()
        still = min(max(t, span.lo), max(span.hi - 0.05, span.lo))
        scrub(still)
    }

    func scrub(_ t: Double) { seek(min(max(t, 0), length)) }

    func playPiece() {
        guard ready, progress == nil else { return }
        playing = true
        seconds = span.lo
        player.seek(to: CMTime(seconds: span.lo, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.async { if self?.playing == true { self?.player.play() } }
        }
    }

    // MARK: Single pictures
    private var rate: Double { min(source?.fps ?? 30, 60) }
    var frames: Int { max(Int((length * rate).rounded(.down)), 1) }
    var frame: Int { min(max(Int((seconds * rate + 0.001).rounded(.down)), 0), frames - 1) }
    func stepFrame(_ n: Int) {
        pause()
        // The middle of a picture's time, so rounding never lands on its neighbour.
        scrub((Double(min(max(frame + n, 0), frames - 1)) + 0.5) / rate)
    }

    // MARK: Drawing
    private var build = 0

    /// Another size or direction of the picture needs a new composition.
    private func rebuild() {
        guard let source, ready else { return }
        build += 1
        let mine = build
        var s = shape
        if cropping { s = VideoShape(turns: shape.turns) }
        Task { @MainActor in
            guard let c = try? await VideoLook.composition(source, longest: 1280, shape: s, context: context, paint: paint(box)), mine == build else { return }
            shown = c
            player.currentItem?.videoComposition = c
        }
    }

    private func paint(_ box: Box) -> (CIImage, Int) -> CIImage {
        let seed = effectSeed
        return { img, n in
            let now = box.now
            return now.plain ? img : FilmPipeline.apply(img, look: now.look, settings: now.settings,
                                                        grainSeed: CGFloat(n % 211) * 37, effectSeed: seed)
        }
    }

    private func push() {
        box.now = (look, settings, plain)
        if !playing { redraw() }
    }

    /// A still picture isn't drawn again by itself.
    private func redraw() {
        guard let shown, let item = player.currentItem else { return }
        if redrawing { redrawAgain = true; return }
        redrawing = true
        item.videoComposition = shown.copy() as? AVVideoComposition
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self else { return }
            self.redrawing = false
            if self.redrawAgain { self.redrawAgain = false; self.redraw() }
        }
    }

    func toggle() {
        guard ready, progress == nil else { return }
        error = nil
        if playing { pause(); return }
        if seconds < span.lo - 0.05 || seconds > span.hi - 0.1 { playPiece(); return }
        playing = true
        player.play()
    }

    func pause() { playing = false; player.pause() }

    private var seeking = false, wanted: Double?

    /// Follows the finger: always the newest position, never a queue of old ones.
    func seek(_ t: Double) {
        seconds = t
        wanted = t
        guard !seeking else { return }
        chase()
    }

    private func chase() {
        guard let t = wanted else { return }
        wanted = nil
        seeking = true
        player.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.async {
                self?.seeking = false
                self?.chase()
            }
        }
    }

    func select(_ l: FilmLook) { look = l; settings = l.defaults; activePresetID = nil }
    func apply(_ p: UserPreset) { look = FilmLook.find(p.lookID); settings = p.settings; activePresetID = p.id }
    func reset() { settings = look.defaults }

    /// Name in the gallery: the new look, or the one that was already in the picture.
    private var savedLook: String { look.id == FilmLook.natural.id ? baseLook ?? look.id : look.id }

    /// The picture on the screen as a photo, with every pixel of the film.
    @MainActor
    func savePhoto() async {
        guard ready, progress == nil, let source else { return }
        pause()
        error = nil
        progress = 0
        let lookID = savedLook, t = (Double(frame) + 0.5) / rate
        do {
            let c = try await VideoLook.composition(source, longest: 100_000, shape: shape, context: context, paint: paint(Box(look, settings)))
            let shot = try await VideoLook.picture(source, at: t, composition: c)
            guard let data = LiveMaker.photo(shot) else { throw LiveMaker.Problem.failed }
            PhotoLibrary.shared.saveBaked(data, uti: UTType.heic.identifier, lookID: lookID) { r in
                DispatchQueue.main.async {
                    self.progress = nil
                    switch r {
                    case .success: self.say(L("Photo saved to the Serene album"))
                    case .failure(let e): self.error = e.localizedDescription
                    }
                }
            }
        } catch {
            progress = nil
            self.error = L("Could not save the photo")
        }
    }

    private func say(_ text: String) {
        note = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in if self?.note == text { self?.note = nil } }
    }

    /// The chosen piece as a new video, or as a Live Photo.
    @MainActor
    func save(done: @escaping () -> Void) async {
        let live = output == .live
        guard ready, progress == nil, let source else { return }
        error = nil
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard Storage.free > Int64(size) * 2 + 200_000_000 else { error = L("Not enough storage to save this video"); return }
        pause()
        let piece = span, moment = still
        progress = 0
        let fixed = Box(look, settings), lookID = savedLook
        guard let c = try? await VideoLook.composition(source, longest: 3840, shape: shape, context: context, paint: paint(fixed)),
              let e = AVAssetExportSession(asset: source.asset, presetName: AVAssetExportPresetHEVCHighestQuality) else {
            progress = nil
            error = L("Could not save the video")
            return
        }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("Serene-\(Int(Date().timeIntervalSince1970)).mov")
        try? FileManager.default.removeItem(at: out)
        e.outputURL = out
        e.outputFileType = .mov
        e.videoComposition = c
        e.audioMix = VideoLook.mix(source, volume: volume)
        if piece.duration < length - 0.02 {
            e.timeRange = CMTimeRange(start: CMTime(seconds: piece.lo, preferredTimescale: 600), duration: CMTime(seconds: piece.duration, preferredTimescale: 600))
        }
        export = e
        UIApplication.shared.isIdleTimerDisabled = true
        poll = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            guard let self, let e = self.export else { return }
            self.progress = Double(e.progress)
        }
        e.exportAsynchronously { [weak self] in
            let status = e.status
            DispatchQueue.main.async {
                UIApplication.shared.isIdleTimerDisabled = false
                self?.poll?.invalidate()
                self?.export = nil
                guard status == .completed else {
                    try? FileManager.default.removeItem(at: out)
                    self?.progress = nil
                    if status != .cancelled { self?.error = L("Saving stopped. Keep Serene open until it is done.") }
                    return
                }
                if live {
                    Task { await self?.finishLive(out, piece: piece, still: moment, composition: c, lookID: lookID, done: done) }
                    return
                }
                PhotoLibrary.shared.saveVideo(out, lookID: lookID) { r in
                    DispatchQueue.main.async {
                        self?.progress = nil
                        switch r {
                        case .success: done()
                        case .failure(let e): self?.error = e.localizedDescription
                        }
                    }
                }
            }
        }
    }

    @MainActor
    private func finishLive(_ film: URL, piece: VideoSpan, still: Double,
                            composition: AVVideoComposition, lookID: String, done: @escaping () -> Void) async {
        defer { try? FileManager.default.removeItem(at: film) }
        let id = UUID().uuidString
        let movie = FileManager.default.temporaryDirectory.appendingPathComponent("live-\(id).mov")
        do {
            guard let source else { throw LiveMaker.Problem.failed }
            let shot = try await VideoLook.picture(source, at: still, composition: composition)
            guard let photo = LiveMaker.photo(shot, id: id) else { throw LiveMaker.Problem.failed }
            try await LiveMaker.movie(from: film, to: movie, still: CMTime(seconds: still - piece.lo, preferredTimescale: 600), id: id)
            PhotoLibrary.shared.saveLive(photo: photo, photoUTI: UTType.heic.identifier, movie: movie, lookID: lookID) { r in
                try? FileManager.default.removeItem(at: movie)
                DispatchQueue.main.async {
                    self.progress = nil
                    switch r {
                    case .success: done()
                    case .failure(let e): self.error = e.localizedDescription
                    }
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: movie)
            progress = nil
            self.error = L("Could not make a Live Photo")
        }
    }

    func cancelSaving() { export?.cancelExport() }

    /// Only when the page is really gone: SwiftUI can report a page as gone while it is still opening.
    deinit {
        poll?.invalidate()
        export?.cancelExport()
        player.pause()
        if let ticker { player.removeTimeObserver(ticker) }
        if let ender { NotificationCenter.default.removeObserver(ender) }
        try? FileManager.default.removeItem(at: url)
    }
}

/// Edits a film: length, look, crop and sound. Saved as a new video, Live Photo or photo; the original stays as it is.
struct VideoFilterView: View {
    var onSaved: (String) -> Void
    var onClose: () -> Void
    @State private var gap = EdgeInsets()
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model: VideoFilterModel
    private enum Tab { case time, look, adjust, crop }
    @State private var tab = Tab.time

    init(url: URL, lookID: String? = nil, onSaved: @escaping (String) -> Void, onClose: @escaping () -> Void) {
        self.onSaved = onSaved
        self.onClose = onClose
        _model = StateObject(wrappedValue: VideoFilterModel(url: url, baseLook: lookID))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button(L("Cancel")) { if model.progress != nil { model.cancelSaving() } else { onClose() } }
                    .frame(minWidth: 60, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                Spacer()
                Picker("", selection: $model.output) {
                    ForEach(VideoFilterModel.Output.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 190)
                .disabled(!model.ready || model.progress != nil)
                Spacer()
                Button {
                    Task {
                        switch model.output {
                        case .photo: await model.savePhoto()
                        case .live: await model.save { onSaved(L("Live Photo saved to the Serene album")); onClose() }
                        case .video: await model.save { onSaved(L("Video saved to the Serene album")); onClose() }
                        }
                    }
                } label: { Text(L("Save")).bold().frame(minWidth: 60, minHeight: 44, alignment: .trailing).contentShape(Rectangle()) }
                .disabled(!model.ready || model.progress != nil)
            }
            .padding(.horizontal, 20)
            .frame(height: 50)

            ZStack {
                PlayerLayerView(player: model.player)
                if tab == .crop && model.ready { VideoCropOverlay(model: model) }
                LookNameTag(look: model.look, presetID: model.activePresetID)
                    .padding(.bottom, 150)      // above the play button
                if !model.ready && model.error == nil { ProgressView() }
                if model.ready && !model.playing && model.progress == nil && !model.plain && tab != .crop {
                    Image(systemName: "play.fill").font(.system(size: 26))
                        .frame(width: 64, height: 64)
                        .background(Circle().fill(.black.opacity(0.4)))
                        .allowsHitTesting(false)
                }
                if model.plain {
                    VStack {
                        Text(L("Original"))
                            .font(.system(size: 11, weight: .bold))
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(Capsule().fill(.black.opacity(0.55)))
                            .padding(.top, 10)
                        Spacer()
                    }
                }
                if let p = model.progress {
                    VStack(spacing: 10) {
                        Text("\(Int(p * 100))%").font(.system(size: 26, weight: .semibold).monospacedDigit())
                        ProgressView(value: p).tint(.yellow).frame(width: 170)
                        Text(L("Keep Serene open until it is done.")).font(.caption).foregroundStyle(.white.opacity(0.7))
                    }
                    .padding(22)
                    .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(.black.opacity(0.7)))
                }
                if let e = model.error { ToastView(text: e) } else if let n = model.note { ToastView(text: n) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .contentShape(Rectangle())
            .onTapGesture { model.toggle() }
            .onLongPressGesture(minimumDuration: 60, maximumDistance: 12, pressing: { down in
                if !down { if model.plain { model.plain = false }; held = nil; return }
                // A short tap plays and pauses; holding shows the original.
                let id = UUID()
                held = id
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    if held == id && model.ready && model.progress == nil { model.plain = true }
                }
            }, perform: {})

            if tab == .look || tab == .adjust {
                HStack(spacing: 10) {
                    Text(time(model.seconds)).frame(width: 40, alignment: .leading)
                    Slider(value: Binding(get: { min(max(model.seconds, model.span.lo), model.span.hi) }, set: { model.seek($0) }),
                           in: model.span.lo...max(model.span.hi, model.span.lo + 0.1)) { if $0 { model.pause() } }
                        .tint(.white)
                    Text(time(model.span.hi)).frame(width: 40, alignment: .trailing)
                }
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .padding(.horizontal, 16)
                .disabled(!model.ready || model.progress != nil)
            }

            Group {
                switch tab {
                case .time:
                    if model.ready { VideoTimePanel(model: model) } else { Color.clear.frame(height: 170) }
                case .look:
                    LookPicker(selectedID: model.look.id, activePresetID: model.activePresetID,
                               onSelect: { model.select($0) }, onSelectPreset: { model.apply($0) })
                case .adjust:
                    AdjustPanel(settings: $model.settings, lookID: model.look.id, onReset: model.reset,
                                onCreatedLook: { model.select($0) })
                case .crop:
                    VideoCropPanel(model: model)
                }
            }
            .disabled(model.progress != nil)

            Picker("", selection: $tab) {
                Text(model.output == .video ? L("Trim") : model.output == .live ? L("Segment") : L("Moment")).tag(Tab.time)
                Text(L("Look")).tag(Tab.look)
                Text(L("Adjust")).tag(Tab.adjust)
                Text(L("Crop")).tag(Tab.crop)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .disabled(model.progress != nil)
        }
        .padding(.top, gap.top)
        .padding(.bottom, gap.bottom)
        .background {
            GeometryReader { g in
                Color.black.ignoresSafeArea()
                    .onAppear { measure(g.safeAreaInsets) }
                    .onChange(of: g.safeAreaInsets) { _, i in measure(i) }
            }
        }
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .task { await model.load() }
        .onChange(of: tab) { _, t in model.cropping = t == .crop }
        .onChange(of: model.output) { _, _ in tab = .time }
        .onDisappear { model.pause() }
        .onChange(of: scenePhase) { _, p in if p != .active { model.pause() } }
    }

    @State private var held: UUID?

    /// The status bar covers the buttons when SwiftUI doesn't know about it (seen in LiveContainer): add what is missing.
    private func measure(_ known: EdgeInsets) {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let real = scene?.windows.map(\.safeAreaInsets).max { $0.top < $1.top } ?? .zero
        let bar = scene?.statusBarManager?.statusBarFrame.height ?? 0
        let next = EdgeInsets(top: max(max(real.top, bar) - known.top, 0), leading: 0, bottom: max(real.bottom - known.bottom, 0), trailing: 0)
        if next != gap { gap = next }
    }

    private func time(_ s: Double) -> String {
        let t = Int(s.isFinite ? s : 0)
        return String(format: "%d:%02d", t / 60, t % 60)
    }
}

/// While a film is copied (or fetched from iCloud).
struct VideoLoading: View {
    var body: some View {
        VStack(spacing: 10) {
            ProgressView().tint(.white)
            Text(L("Opening the video…")).font(.footnote)
        }
        .foregroundStyle(.white)
        .padding(22)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(.black.opacity(0.7)))
    }
}
