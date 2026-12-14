import SwiftUI
import Photos
import CoreImage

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

    private var input: PHContentEditingInput?
    private var importedData: (Data, String)?
    private var base: CIImage?
    private var proxy: CIImage?
    private var stamp: String?
    private var aspect: Double?
    private var zoom: Double?
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let queue = DispatchQueue(label: "serene.editor", qos: .userInitiated)
    private var rendering = false
    private var dirty = false

    func load(_ source: EditSource) {
        switch source {
        case .asset(let asset):
            asset.requestContentEditingInput(with: PhotoLibrary.editingOptions()) { input, _ in
                self.queue.async {
                    guard let input, let url = input.fullSizeImageURL, let raw = CIImage(contentsOf: url) else {
                        self.fail(); return
                    }
                    let img = raw.oriented(forExifOrientation: input.fullSizeImageOrientation)
                    self.finishLoading(img, recipe: PhotoLibrary.recipe(from: input), input: input, imported: nil)
                }
            }
        case .imported(let data, let uti):
            queue.async {
                guard let img = CIImage(data: data, options: [.applyOrientationProperty: true]) else { self.fail(); return }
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
            if let recipe {
                self.look = FilmLook.find(recipe.lookID)
                self.settings = recipe.settings
            } else {
                self.look = FilmLook.natural
                self.settings = FilmLook.natural.defaults
            }
            self.loading = false
            self.schedule()
        }
    }

    var recipe: FilmRecipe { FilmRecipe(lookID: look.id, settings: settings, stamp: stamp, aspect: aspect, zoom: zoom) }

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
        queue.async {
            let out = RecipeRenderer.render(proxy, recipe: recipe, seed: 0)
            let cg = self.context.createCGImage(out, from: out.extent)
            DispatchQueue.main.async {
                if let cg { self.preview = UIImage(cgImage: cg) }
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
        queue.async {
            let out = RecipeRenderer.render(base, recipe: recipe, seed: 0)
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
    @State private var showAdjust = false
    @State private var showOriginal = false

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
                    Image(uiImage: img).resizable().scaledToFit()
                        .opacity(showOriginal ? 0 : 1)
                } else if model.loading {
                    ProgressView()
                }
                if let err = model.error {
                    ToastView(text: err)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())

            if showAdjust {
                AdjustPanel(settings: $model.settings, lookID: model.look.id, onReset: model.reset)
            } else {
                LookPicker(selectedID: model.look.id, activePresetID: model.activePresetID,
                           onSelect: { model.select($0) }, onSelectPreset: { model.apply($0) })
            }

            Picker("", selection: $showAdjust) {
                Text(L("Look")).tag(false)
                Text(L("Adjust")).tag(true)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 60)
            .padding(.vertical, 12)
        }
        .background(Color.black.ignoresSafeArea())
        .foregroundStyle(.white)
        .onAppear { model.load(source) }
    }
}
