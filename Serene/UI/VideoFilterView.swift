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
            // Left over from an import that was cut short.
            let tmp = FileManager.default.temporaryDirectory
            for f in (try? FileManager.default.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil)) ?? []
            where f.lastPathComponent.hasPrefix("import-") { try? FileManager.default.removeItem(at: f) }
            let ext = got.file.pathExtension.isEmpty ? "mov" : got.file.pathExtension
            let to = tmp.appendingPathComponent("import-\(UUID().uuidString).\(ext)")
            try FileManager.default.copyItem(at: got.file, to: to)
            return MovieFile(url: to)
        }
    }
}

struct ImportedVideo: Identifiable {
    let id = UUID()
    let url: URL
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
    @Published private(set) var ready = false
    @Published private(set) var playing = false
    @Published private(set) var seconds = 0.0
    @Published private(set) var length = 0.0
    /// 0…1 while saving.
    @Published private(set) var progress: Double?
    @Published var error: String?

    let player = AVPlayer()
    private let url: URL
    private let asset: AVURLAsset
    private let box = Box(FilmLook.natural, FilmLook.natural.defaults)
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let effectSeed = Int.random(in: 0..<1000)
    private var fps = 30.0
    private var shown: AVMutableVideoComposition?
    private var ticker: Any?
    private var ender: NSObjectProtocol?
    private var redrawing = false, redrawAgain = false
    private var export: AVAssetExportSession?
    private var poll: Timer?
    private var closed = false

    init(url: URL) {
        self.url = url
        asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
    }

    @MainActor
    func load() async {
        guard !ready else { return }
        do {
            guard let track = try await asset.loadTracks(withMediaType: .video).first else { error = L("Could not open the video"); return }
            fps = Double(try await track.load(.nominalFrameRate))
            if fps < 1 { fps = 30 }
            length = try await asset.load(.duration).seconds
            // Smaller while choosing, so it plays smoothly; saving uses every pixel.
            let c = try await composition(longest: 1280, box: box)
            guard !closed else { return }
            shown = c
            let item = AVPlayerItem(asset: asset)
            item.videoComposition = c
            player.replaceCurrentItem(with: item)
            ticker = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) { [weak self] t in
                guard let self, self.playing else { return }
                self.seconds = t.seconds
            }
            ender = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
                guard let self else { return }
                self.player.seek(to: .zero)
                if self.playing { self.player.play() }
            }
            ready = true
            toggle()
        } catch {
            self.error = L("Could not open the video")
        }
    }

    private func composition(longest: CGFloat, box: Box) async throws -> AVMutableVideoComposition {
        let context = context, seed = effectSeed, rate = min(fps, 60)
        let c = try await AVMutableVideoComposition.videoComposition(with: asset, applyingCIFiltersWithHandler: { request in
            autoreleasepool {
                let size = request.renderSize, frame = CGRect(origin: .zero, size: size)
                var img = RecipeRenderer.normalized(request.sourceImage)
                if abs(img.extent.width - size.width) > 0.5 || abs(img.extent.height - size.height) > 0.5 {
                    img = img.clampedToExtent().transformed(by: CGAffineTransform(scaleX: size.width / img.extent.width, y: size.height / img.extent.height))
                }
                img = img.cropped(to: frame)
                let now = box.now
                if !now.plain {
                    let n = max(Int((request.compositionTime.seconds * rate).rounded()), 0)
                    img = FilmPipeline.apply(img, look: now.look, settings: now.settings,
                                             grainSeed: CGFloat(n % 211) * 37, effectSeed: seed)
                }
                request.finish(with: img.cropped(to: frame), context: context)
            }
        })
        let full = c.renderSize, k = min(longest / max(full.width, full.height, 1), 1)
        func even(_ v: CGFloat) -> CGFloat { max((v * k / 2).rounded() * 2, 2) }
        c.renderSize = CGSize(width: even(full.width), height: even(full.height))
        // HDR films are brought to normal range: the looks are made for that.
        c.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        c.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        c.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        if fps > 61 {
            c.sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid
            c.frameDuration = CMTime(value: 1, timescale: 60)
        }
        return c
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
        playing.toggle()
        if playing { player.play() } else { player.pause() }
    }

    func pause() { playing = false; player.pause() }

    func seek(_ t: Double) {
        seconds = t
        player.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: CMTime(value: 1, timescale: 20), toleranceAfter: CMTime(value: 1, timescale: 20))
    }

    func select(_ l: FilmLook) { look = l; settings = l.defaults; activePresetID = nil }
    func apply(_ p: UserPreset) { look = FilmLook.find(p.lookID); settings = p.settings; activePresetID = p.id }
    func reset() { settings = look.defaults }

    @MainActor
    func save(done: @escaping () -> Void) async {
        guard ready, progress == nil else { return }
        error = nil
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard Storage.free > Int64(size) * 2 + 200_000_000 else { error = L("Not enough storage to save this video"); return }
        pause()
        progress = 0
        let fixed = Box(look, settings), lookID = look.id
        guard let c = try? await composition(longest: 3840, box: fixed),
              let e = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHEVCHighestQuality) else {
            progress = nil
            error = L("Could not save the video")
            return
        }
        guard !closed else { return }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("Serene-\(Int(Date().timeIntervalSince1970)).mov")
        try? FileManager.default.removeItem(at: out)
        e.outputURL = out
        e.outputFileType = .mov
        e.videoComposition = c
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

    func cancelSaving() { export?.cancelExport() }

    func close() {
        closed = true
        cancelSaving()
        poll?.invalidate()
        pause()
        if let ticker { player.removeTimeObserver(ticker) }
        ticker = nil
        if let ender { NotificationCenter.default.removeObserver(ender) }
        player.replaceCurrentItem(with: nil)
        try? FileManager.default.removeItem(at: url)
    }
}

/// Puts a look on a film from the photo library; saved as a new video, the original stays as it is.
struct VideoFilterView: View {
    var onSaved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model: VideoFilterModel
    @State private var adjusting = false

    init(url: URL, onSaved: @escaping () -> Void) {
        self.onSaved = onSaved
        _model = StateObject(wrappedValue: VideoFilterModel(url: url))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button(L("Cancel")) { if model.progress != nil { model.cancelSaving() } else { dismiss() } }
                Spacer()
                Button {
                    Task { await model.save { onSaved(); dismiss() } }
                } label: { Text(L("Save")).bold() }
                .disabled(!model.ready || model.progress != nil)
            }
            .padding(.horizontal, 20)
            .frame(height: 50)

            ZStack {
                PlayerLayerView(player: model.player)
                if !model.ready && model.error == nil { ProgressView() }
                if model.ready && !model.playing && model.progress == nil && !model.plain {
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
                if let e = model.error { ToastView(text: e) }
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

            HStack(spacing: 10) {
                Text(time(model.seconds)).frame(width: 40, alignment: .leading)
                Slider(value: Binding(get: { min(model.seconds, model.length) }, set: { model.seek($0) }),
                       in: 0...max(model.length, 0.1)) { if $0 { model.pause() } }
                    .tint(.white)
                Text(time(model.length)).frame(width: 40, alignment: .trailing)
            }
            .font(.system(size: 11, weight: .medium).monospacedDigit())
            .padding(.horizontal, 16)
            .disabled(!model.ready || model.progress != nil)

            Group {
                if adjusting {
                    AdjustPanel(settings: $model.settings, lookID: model.look.id, onReset: model.reset,
                                onCreatedLook: { model.select($0) })
                } else {
                    LookPicker(selectedID: model.look.id, activePresetID: model.activePresetID,
                               onSelect: { model.select($0) }, onSelectPreset: { model.apply($0) })
                }
            }
            .disabled(model.progress != nil)

            Picker("", selection: $adjusting) {
                Text(L("Look")).tag(false)
                Text(L("Adjust")).tag(true)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 40)
            .padding(.vertical, 12)
        }
        .background(Color.black.ignoresSafeArea())
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .task { await model.load() }
        .onDisappear { model.close() }
        .onChange(of: scenePhase) { _, p in if p != .active { model.pause() } }
    }

    @State private var held: UUID?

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
