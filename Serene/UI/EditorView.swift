import SwiftUI
import Photos
import CoreImage
import Vision

enum EditSource {
    /// A photo already in the library (re-edit in place).
    case asset(PHAsset)
    /// A photo picked from the iPhone library: edited into a new copy in the Serene album.
    case imported(Data, uti: String)
}

final class EditorModel: ObservableObject {
    @Published var look: FilmLook = FilmLook.natural { didSet { schedule() } }
    @Published var settings = FilmLook.natural.defaults { didSet { schedule() } }
    @Published var preview: UIImage?
    @Published var loading = true
    @Published var saving = false
    @Published var error: String?
    @Published var hasOriginal = false
    @Published var activePresetID: String?
    /// The photo without the look (same framing), for hold-to-compare.
    @Published var before: UIImage?
    // Geometry (Crop tab)
    @Published var aspect: Double? { didSet { schedule() } }
    @Published var quarterTurns = 0 { didSet { schedule() } }
    @Published var straighten: Double = 0 { didSet { schedule() } }
    /// Free crop (see FilmRecipe).
    @Published var cropZoom: Double = 1 { didSet { schedule() } }
    @Published var cropX: Double = 0 { didSet { schedule() } }
    @Published var cropY: Double = 0 { didSet { schedule() } }
    /// The straighten slider is being moved (fine grid).
    @Published var levelling = false
    @Published var detecting = false
    /// Person matte / depth saved with the photo (portrait blur), if any.
    @Published var hasDepth = false
    private var mask: Portrait.Depth?
    @Published var border: String? { didSet { schedule() } }
    @Published var borderInfo = false { didSet { schedule() } }
    @Published var borderCustom = "" { didSet { schedule() } }
    private var captionDate = Date()
    private var photoProperties: [String: Any] = [:]
    private var savedBorderText: String?

    private var input: PHContentEditingInput?
    private var importedData: (Data, String)?
    private var base: CIImage?
    private var proxy: CIImage?
    private var stamp: String?
    private var zoom: Double?
    private var seed: Int?
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let queue = DispatchQueue(label: "serene.editor", qos: .userInitiated)
    private var rendering = false
    private var dirty = false

    func load(_ source: EditSource) {
        switch source {
        case .asset(let asset):
            captionDate = asset.creationDate ?? Date()
            asset.requestContentEditingInput(with: PhotoLibrary.editingOptions()) { input, _ in
                self.queue.async {
                    guard let input, let url = input.fullSizeImageURL,
                      let raw = (RawDecoder.isRaw(url) ? RawDecoder.decode(url: url) : nil) ?? CIImage(contentsOf: url) else {
                        self.fail(); return
                    }
                    let img = raw.oriented(forExifOrientation: input.fullSizeImageOrientation)
                    self.photoProperties = CIImage(contentsOf: url)?.properties ?? raw.properties
                    self.mask = Portrait.mask(fromURL: url, orientation: input.fullSizeImageOrientation)
                    self.finishLoading(img, recipe: PhotoLibrary.recipe(from: input), input: input, imported: nil)
                }
            }
        case .imported(let data, let uti):
            queue.async {
                guard let img = CIImage(data: data, options: [.applyOrientationProperty: true]) else { self.fail(); return }
                self.mask = Portrait.mask(fromData: data)
                self.photoProperties = img.properties
                self.finishLoading(img, recipe: nil, input: nil, imported: (data, uti))
            }
        }
    }

    private func fail() {
        DispatchQueue.main.async { self.error = L("Could not open the photo"); self.loading = false }
    }

    private func finishLoading(_ raw: CIImage, recipe: FilmRecipe?, input: PHContentEditingInput?, imported: (Data, String)?) {
        let img = RecipeRenderer.normalized(raw)
        let scale = min(1, 1600 / max(img.extent.width, img.extent.height))
        let small = RecipeRenderer.normalized(img.transformed(by: CGAffineTransform(scaleX: scale, y: scale)))
        DispatchQueue.main.async {
            self.input = input
            self.importedData = imported
            self.base = img
            self.proxy = small
            self.hasOriginal = recipe != nil || imported != nil
            self.stamp = recipe?.stamp
            self.aspect = recipe?.aspect
            self.zoom = recipe?.zoom
            self.seed = recipe?.seed ?? Int.random(in: 0..<1000)
            self.quarterTurns = recipe?.quarterTurns ?? 0
            self.straighten = recipe?.straighten ?? 0
            self.cropZoom = recipe?.cropZoom ?? 1
            self.cropX = recipe?.cropX ?? 0
            self.cropY = recipe?.cropY ?? 0
            self.border = recipe?.border
            self.savedBorderText = recipe?.borderText
            self.borderInfo = recipe?.borderText != nil
            // Text that isn't "look · date" was typed by hand: keep it editable.
            if let t = recipe?.borderText, !t.contains("  ·  ") { self.borderCustom = t }
            if let recipe {
                self.look = FilmLook.find(recipe.lookID)
                self.settings = recipe.settings
            } else {
                self.look = FilmLook.natural
                self.settings = FilmLook.natural.defaults
            }
            self.hasDepth = self.mask != nil
            self.loading = false
            self.schedule()
        }
    }

    var recipe: FilmRecipe {
        FilmRecipe(lookID: look.id, settings: settings, stamp: stamp, aspect: aspect, zoom: zoom, seed: seed,
                   quarterTurns: quarterTurns == 0 ? nil : quarterTurns,
                   straighten: abs(straighten) < 0.05 ? nil : straighten,
                   cropZoom: cropZoom > 1.001 ? cropZoom : nil,
                   cropX: abs(cropX) > 0.001 ? cropX : nil, cropY: abs(cropY) > 0.001 ? cropY : nil,
                   border: border,
                   borderText: border == FilmBorder.info.rawValue && borderInfo
                       ? InfoCaption.make(look: look.name, properties: photoProperties, date: captionDate)
                       : border != nil && borderInfo
                       ? (borderCustom.trimmingCharacters(in: .whitespaces).isEmpty
                          ? DateStamp.borderCaption(look: look.name, date: captionDate) : borderCustom)
                       : nil)
    }

    /// The photo being edited, small, for "create look from photo".
    var referenceImage: CIImage? { proxy }

    /// Depth is there and the photo isn't turned or framed (then the tap can be mapped back exactly).
    var canRefocus: Bool {
        hasDepth && settings.portraitBlur > 0.01 && border == nil && quarterTurns % 4 == 0 && abs(straighten) < 0.05
            && cropZoom < 1.001 && abs(cropX) < 0.001 && abs(cropY) < 0.001
    }

    /// `p`: 0…1 in the shown picture (which may be a centre crop of the photo).
    func refocus(_ p: CGPoint) {
        guard let e = proxy?.extent, e.width > 0, e.height > 0 else { return }
        var w = e.width, h = e.height
        if let z = zoom, z > 1.001 { w /= CGFloat(z); h /= CGFloat(z) }
        if let a = aspect {
            if w / h > CGFloat(a) { w = h * CGFloat(a) } else { h = w / CGFloat(a) }
        }
        settings.focusX = Double(((e.width - w) / 2 + p.x * w) / e.width)
        settings.focusY = Double(((e.height - h) / 2 + p.y * h) / e.height)
    }

    /// Moves the crop with the finger. `dx`, `dy`: part of the shown picture's width / height.
    func moveCrop(from start: (x: Double, y: Double), dx: Double, dy: Double) {
        guard let proxy else { return }
        var r = recipe
        r.aspect = nil
        var e = RecipeRenderer.geometry(proxy, recipe: r).extent.size
        if let z = zoom, z > 1.001 { e.width /= CGFloat(z); e.height /= CGFloat(z) }
        let s = RecipeRenderer.cropSize(e, aspect: aspect, zoom: cropZoom)
        let roomX = Double(e.width - s.width) / 2, roomY = Double(e.height - s.height) / 2
        cropX = roomX < 1 ? 0 : min(max(start.x - dx * Double(s.width) / roomX, -1), 1)
        cropY = roomY < 1 ? 0 : min(max(start.y - dy * Double(s.height) / roomY, -1), 1)
    }

    func rotate() {
        quarterTurns = (quarterTurns + 1) % 4
        if let a = aspect { aspect = 1 / a }
    }

    func resetGeometry() {
        quarterTurns = 0
        straighten = 0
        cropZoom = 1
        cropX = 0
        cropY = 0
    }

    /// Finds the horizon (like Photos' auto straighten) and levels it.
    func autoStraighten() {
        guard let proxy, !detecting else { return }
        detecting = true
        var r = recipe
        r.straighten = nil
        r.zoom = nil
        r.cropZoom = nil
        r.aspect = nil
        let img = RecipeRenderer.geometry(proxy, recipe: r)
        queue.async {
            let request = VNDetectHorizonRequest()
            try? VNImageRequestHandler(ciImage: img, options: [:]).perform([request])
            let angle = request.results?.first.map { Double($0.angle) * 180 / .pi }
            DispatchQueue.main.async {
                self.detecting = false
                if let angle, abs(angle) > 0.1, abs(angle) <= 15 {
                    self.straighten = (angle * 10).rounded() / 10
                } else {
                    self.error = L("No horizon found")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { self.error = nil }
                }
            }
        }
    }

    func select(_ l: FilmLook) {
        look = l
        settings = l.defaults
        activePresetID = nil
    }

    func apply(_ p: UserPreset) {
        look = FilmLook.find(p.lookID)
        settings = p.settings
        activePresetID = p.id
    }

    func reset() { settings = look.defaults }

    private func schedule() {
        guard let proxy else { return }
        if rendering { dirty = true; return }
        rendering = true
        let recipe = self.recipe
        let mask = self.mask
        queue.async {
            let out = RecipeRenderer.render(proxy, recipe: recipe, seed: 0, mask: mask)
            let cg = self.context.createCGImage(out, from: out.extent)
            let plain = RecipeRenderer.framing(proxy, recipe: recipe)
            let cgBefore = self.context.createCGImage(plain, from: plain.extent)
            DispatchQueue.main.async {
                if let cg { self.preview = UIImage(cgImage: cg) }
                if let cgBefore { self.before = UIImage(cgImage: cgBefore) }
                self.rendering = false
                if self.dirty { self.dirty = false; self.schedule() }
            }
        }
    }

    func save(_ source: EditSource, done: @escaping () -> Void) {
        guard let base, !saving else { return }
        saving = true
        let recipe = self.recipe
        let input = self.input
        let imported = self.importedData
        let mask = self.mask
        queue.async {
            let out = RecipeRenderer.render(base, recipe: recipe, seed: 0, mask: mask)
            let cs = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
            let q = [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.92]
            guard let jpeg = self.context.jpegRepresentation(of: out, colorSpace: cs, options: q) else {
                DispatchQueue.main.async { self.saving = false; self.error = L("Could not process the photo") }
                return
            }
            let finish: (Result<Void, Error>) -> Void = { result in
                DispatchQueue.main.async {
                    self.saving = false
                    switch result {
                    case .success: done()
                    case .failure(let e): self.error = e.localizedDescription
                    }
                }
            }
            switch source {
            case .asset(let asset):
                guard let input else { finish(.failure(LibraryError.failed)); return }
                PhotoLibrary.shared.applyEdit(to: asset, input: input, rendered: jpeg, recipe: recipe, completion: finish)
            case .imported:
                guard let (data, uti) = imported else { finish(.failure(LibraryError.failed)); return }
                PhotoLibrary.shared.saveEditable(original: data, originalUTI: uti, rendered: jpeg,
                                                 recipe: recipe, completion: finish)
            }
        }
    }
}

struct EditorView: View {
    let source: EditSource
    var onSaved: () -> Void

    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = EditorModel()
    @State private var tab: EditorTab = .look
    @State private var showOriginal = false

    enum EditorTab: Hashable { case look, adjust, crop }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button(L("Cancel")) { dismiss() }
                Spacer()
                if !model.hasOriginal && !model.loading {
                    Text(L("Editing on top of a baked photo"))
                        .font(.caption2).foregroundStyle(.white.opacity(0.5))
                }
                Spacer()
                Button {
                    model.save(source) { onSaved(); dismiss() }
                } label: {
                    if model.saving { ProgressView() } else { Text(L("Save")).bold() }
                }
                .disabled(model.loading || model.saving)
            }
            .padding(.horizontal, 20)
            .frame(height: 50)

            ZStack {
                if let img = model.preview {
                    Image(uiImage: showOriginal ? (model.before ?? img) : img).resizable().scaledToFit()
                        .overlay {
                            // Portrait photos: tap to choose what is sharp.
                            if tab == .crop {
                                CropOverlay(model: model)
                            } else if model.canRefocus {
                                GeometryReader { g in
                                    Color.clear.contentShape(Rectangle()).onTapGesture { p in
                                        UISelectionFeedbackGenerator().selectionChanged()
                                        model.refocus(CGPoint(x: p.x / g.size.width, y: p.y / g.size.height))
                                    }
                                }
                            }
                        }
                    LookNameTag(look: model.look, presetID: model.activePresetID)
                    if showOriginal {
                        VStack {
                            Text(L("Original"))
                                .font(.system(size: 11, weight: .bold))
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .background(Capsule().fill(.black.opacity(0.55)))
                                .padding(.top, 10)
                            Spacer()
                        }
                    }
                } else if model.loading {
                    ProgressView()
                }
                if let err = model.error {
                    ToastView(text: err)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .contentShape(Rectangle())
            .onLongPressGesture(minimumDuration: 60, maximumDistance: 12, pressing: { down in
                if down { UISelectionFeedbackGenerator().selectionChanged() }
                showOriginal = down
            }, perform: {})

            switch tab {
            case .adjust:
                AdjustPanel(settings: $model.settings, lookID: model.look.id, onReset: model.reset,
                            showPortrait: model.hasDepth,
                            onCreatedLook: { model.select($0) })
            case .crop:
                CropPanel(model: model)
            case .look:
                LookPicker(selectedID: model.look.id, activePresetID: model.activePresetID,
                           onSelect: { model.select($0) }, onSelectPreset: { model.apply($0) },
                           referenceSource: { model.referenceImage })
            }

            Picker("", selection: $tab) {
                Text(L("Look")).tag(EditorTab.look)
                Text(L("Adjust")).tag(EditorTab.adjust)
                Text(L("Crop")).tag(EditorTab.crop)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 40)
            .padding(.vertical, 12)
        }
        .background(Color.black.ignoresSafeArea())
        .foregroundStyle(.white)
        .onAppear { model.load(source) }
    }
}

/// Crop tab, over the picture: grid, drag to move, pinch to zoom.
struct CropOverlay: View {
    @ObservedObject var model: EditorModel
    @State private var start: (x: Double, y: Double)?
    @State private var startZoom: Double?

    var body: some View {
        GeometryReader { g in
            ZStack {
                // While levelling a finer grid, to hold against a horizon or a wall.
                if model.levelling { lines(g.size, 9).stroke(.white.opacity(0.28), lineWidth: 0.5) }
                lines(g.size, 3).stroke(.black.opacity(0.35), lineWidth: 2)
                lines(g.size, 3).stroke(.white.opacity(0.75), lineWidth: 0.8)
                Rectangle().stroke(.white, lineWidth: 1.5)
                Color.clear.contentShape(Rectangle())
            }
            .gesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { v in
                        if start == nil { start = (model.cropX, model.cropY) }
                        guard let start else { return }
                        model.moveCrop(from: start, dx: v.translation.width / max(g.size.width, 1), dy: v.translation.height / max(g.size.height, 1))
                    }
                    .onEnded { _ in start = nil }
                    .simultaneously(with: MagnifyGesture()
                        .onChanged { v in
                            if startZoom == nil { startZoom = model.cropZoom }
                            model.cropZoom = min(max((startZoom ?? 1) * v.magnification, 1), 8)
                        }
                        .onEnded { _ in startZoom = nil; start = nil })
            )
        }
    }

    private func lines(_ s: CGSize, _ n: Int) -> Path {
        Path { p in
            for i in 1..<n {
                let x = s.width * CGFloat(i) / CGFloat(n), y = s.height * CGFloat(i) / CGFloat(n)
                p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: s.height))
                p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: s.width, y: y))
            }
        }
    }
}

/// Crop tab: ratio, rotate 90°, straighten (manual or automatic).
struct CropPanel: View {
    @ObservedObject var model: EditorModel
    @State private var editing = false
    @State private var draft = ""

    private let ratios: [(String, Double?)] = [
        ("Original", nil), ("1:1", 1), ("4:5", 4.0 / 5), ("3:4", 3.0 / 4), ("2:3", 2.0 / 3),
        ("9:16", 9.0 / 16), ("4:3", 4.0 / 3), ("3:2", 3.0 / 2), ("16:9", 16.0 / 9)
    ]

    var body: some View {
        VStack(spacing: 14) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(ratios, id: \.0) { r in
                        let on = matches(r.1)
                        Button { model.aspect = r.1 } label: {
                            Text(r.1 == nil ? L("Original") : r.0)
                                .font(.system(size: 13, weight: .semibold))
                                .padding(.horizontal, 12).frame(height: 32)
                                .foregroundStyle(on ? Color.black : .white)
                                .background(Capsule().fill(on ? Color.yellow : Color.white.opacity(0.1)))
                        }
                    }
                }
                .padding(.horizontal, 16)
            }

            HStack(spacing: 12) {
                Text(String(format: "%+.1f°", model.straighten))
                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                    .frame(width: 54)
                Slider(value: $model.straighten, in: -15...15, step: 0.1) { model.levelling = $0 }
                    .tint(.yellow)
            }
            .padding(.horizontal, 20)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    borderChip(L("No border"), model.border == nil) { model.border = nil }
                    ForEach(FilmBorder.allCases) { b in
                        borderChip(b.label, model.border == b.rawValue) { model.border = b.rawValue }
                    }
                    if model.border != nil {
                        borderChip(L("Text"), model.borderInfo) { model.borderInfo.toggle() }
                        borderChip(model.borderCustom.isEmpty ? L("Edit text") : model.borderCustom, false) {
                            draft = model.borderCustom
                            editing = true
                        }
                    }
                }
                .padding(.horizontal, 16)
            }

            HStack(spacing: 10) {
                tool(L("Rotate"), "rotate.left") { model.rotate() }
                tool(L("Auto"), model.detecting ? "hourglass" : "wand.and.stars") { model.autoStraighten() }
                tool(L("Reset"), "arrow.uturn.backward") { model.resetGeometry(); model.aspect = nil }
            }
            .padding(.horizontal, 16)
        }
        .padding(.vertical, 10)
        .frame(height: 215)
        .alert(L("Border text"), isPresented: $editing) {
            TextField(L("Empty = look · date"), text: $draft)
            Button(L("Cancel"), role: .cancel) {}
            Button(L("Save")) { model.borderCustom = draft; model.borderInfo = true }
        }
    }

    private func borderChip(_ title: String, _ on: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .padding(.horizontal, 11).frame(height: 28)
                .foregroundStyle(on ? Color.black : .white)
                .background(Capsule().fill(on ? Color.white : Color.white.opacity(0.08)))
        }
    }

    private func matches(_ a: Double?) -> Bool {
        guard let a, let cur = model.aspect else { return a == nil && model.aspect == nil }
        return abs(a - cur) < 0.005
    }

    private func tool(_ title: String, _ icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.system(size: 13, weight: .semibold))
                .frame(maxWidth: .infinity, minHeight: 36)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.1)))
        }
    }
}
