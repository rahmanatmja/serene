import SwiftUI
import Photos
import CoreImage

final class EditorModel: ObservableObject {
    @Published var look: FilmLook = FilmLook.natural { didSet { schedule() } }
    @Published var settings = FilmLook.natural.defaults { didSet { schedule() } }
    @Published var preview: UIImage?
    @Published var loading = true
    @Published var saving = false
    @Published var error: String?
    @Published var hasOriginal = false

    private var input: PHContentEditingInput?
    private var base: CIImage?
    private var proxy: CIImage?
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let queue = DispatchQueue(label: "serene.editor", qos: .userInitiated)
    private var rendering = false
    private var dirty = false

    func load(_ asset: PHAsset) {
        asset.requestContentEditingInput(with: PhotoLibrary.editingOptions()) { input, _ in
            self.queue.async {
                guard let input, let url = input.fullSizeImageURL, var img = CIImage(contentsOf: url) else {
                    DispatchQueue.main.async { self.error = "Gagal membuka foto"; self.loading = false }
                    return
                }
                img = img.oriented(forExifOrientation: input.fullSizeImageOrientation)
                img = img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
                let scale = min(1, 1600 / max(img.extent.width, img.extent.height))
                var small = img.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                small = small.transformed(by: CGAffineTransform(translationX: -small.extent.minX, y: -small.extent.minY))
                let recipe = PhotoLibrary.recipe(from: input)

                DispatchQueue.main.async {
                    self.input = input
                    self.base = img
                    self.proxy = small
                    self.hasOriginal = recipe != nil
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
        }
    }

    func select(_ l: FilmLook) {
        look = l
        settings = l.defaults
    }

    func reset() { settings = look.defaults }

    private func schedule() {
        guard let proxy else { return }
        if rendering { dirty = true; return }
        rendering = true
        let look = self.look, settings = self.settings
        queue.async {
            let out = FilmPipeline.apply(proxy, look: look, settings: settings, grainSeed: 0)
            let cg = self.context.createCGImage(out, from: out.extent)
            DispatchQueue.main.async {
                if let cg { self.preview = UIImage(cgImage: cg) }
                self.rendering = false
                if self.dirty { self.dirty = false; self.schedule() }
            }
        }
    }

    func save(_ asset: PHAsset, done: @escaping () -> Void) {
        guard let input, let base, !saving else { return }
        saving = true
        let recipe = FilmRecipe(lookID: look.id, settings: settings)
        let look = self.look
        queue.async {
            let out = FilmPipeline.apply(base, look: look, settings: recipe.settings, grainSeed: 0)
            let cs = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
            let q = [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.92]
            guard let jpeg = self.context.jpegRepresentation(of: out, colorSpace: cs, options: q) else {
                DispatchQueue.main.async { self.saving = false; self.error = "Gagal memproses foto" }
                return
            }
            PhotoLibrary.shared.applyEdit(to: asset, input: input, rendered: jpeg, recipe: recipe) { result in
                DispatchQueue.main.async {
                    self.saving = false
                    switch result {
                    case .success: done()
                    case .failure(let e): self.error = e.localizedDescription
                    }
                }
            }
        }
    }
}

struct EditorView: View {
    let asset: PHAsset
    var onSaved: () -> Void

    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = EditorModel()
    @State private var showAdjust = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button("Batal") { dismiss() }
                Spacer()
                if !model.hasOriginal && !model.loading {
                    Text("Edit di atas foto bake")
                        .font(.caption2).foregroundStyle(.white.opacity(0.5))
                }
                Spacer()
                Button {
                    model.save(asset) { onSaved(); dismiss() }
                } label: {
                    if model.saving { ProgressView() } else { Text("Simpan").bold() }
                }
                .disabled(model.loading || model.saving)
            }
            .padding(.horizontal, 20)
            .frame(height: 50)

            ZStack {
                if let img = model.preview {
                    Image(uiImage: img).resizable().scaledToFit()
                } else if model.loading {
                    ProgressView()
                }
                if let err = model.error {
                    Text(err).font(.footnote)
                        .padding(10).background(.ultraThinMaterial, in: Capsule())
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if showAdjust {
                AdjustPanel(settings: $model.settings, onReset: model.reset)
            } else {
                LookStrip(selectedID: model.look.id) { model.select($0) }
            }

            Picker("", selection: $showAdjust) {
                Text("Look").tag(false)
                Text("Atur").tag(true)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 60)
            .padding(.vertical, 12)
        }
        .background(Color.black.ignoresSafeArea())
        .foregroundStyle(.white)
        .onAppear { model.load(asset) }
    }
}
