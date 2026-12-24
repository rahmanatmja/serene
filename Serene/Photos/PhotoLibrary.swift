import Photos
import CoreLocation
import CoreImage
import UIKit

enum LibraryError: LocalizedError {
    case notAllowed, failed
    var errorDescription: String? {
        switch self {
        case .notAllowed: return L("Photo access denied. Allow it in Settings > Serene > Photos.")
        case .failed: return L("Could not save the photo")
        }
    }
}

/// Everything that touches the iPhone photo library.
/// Photos are always added to the "Serene" album.
/// Editable photos keep the original + a Serene recipe (PHAdjustmentData),
/// so Photos shows the filtered version but Serene can re-edit or Photos can revert.
final class PhotoLibrary {
    static let shared = PhotoLibrary()
    static let albumTitle = "Serene"
    static let formatID = "com.rahmanatmja.serene.recipe"
    static let formatVersion = "1"

    var isAuthorized: Bool {
        let s = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        return s == .authorized || s == .limited
    }

    func authorize(_ done: @escaping (Bool) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { s in
            done(s == .authorized || s == .limited)
        }
    }

    // MARK: Album
    func album() -> PHAssetCollection? {
        if let id = UserDefaults.standard.string(forKey: "albumID"),
           let c = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject {
            return c
        }
        let opts = PHFetchOptions()
        opts.predicate = NSPredicate(format: "title = %@", Self.albumTitle)
        let found = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: opts).firstObject
        if let found { UserDefaults.standard.set(found.localIdentifier, forKey: "albumID") }
        return found
    }

    /// Must be called off the main thread.
    private func ensureAlbum() -> PHAssetCollection? {
        if let a = album() { return a }
        var id: String?
        try? PHPhotoLibrary.shared().performChangesAndWait {
            id = PHAssetCollectionChangeRequest
                .creationRequestForAssetCollection(withTitle: Self.albumTitle)
                .placeholderForCreatedAssetCollection.localIdentifier
        }
        guard let id,
              let c = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject
        else { return nil }
        UserDefaults.standard.set(id, forKey: "albumID")
        return c
    }

    func albumAssets() -> [PHAsset] {
        guard let album = album() else { return [] }
        let opts = PHFetchOptions()
        // Oldest first, newest at the bottom (like Dazz).
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        let result = PHAsset.fetchAssets(in: album, options: opts)
        var out: [PHAsset] = []
        out.reserveCapacity(result.count)
        result.enumerateObjects { a, _, _ in out.append(a) }
        return out
    }

    func setFavorite(_ asset: PHAsset, _ on: Bool, completion: @escaping (Bool) -> Void) {
        PHPhotoLibrary.shared().performChanges({
            PHAssetChangeRequest(for: asset).isFavorite = on
        }, completionHandler: { ok, _ in completion(ok) })
    }

    // MARK: Saving
    /// Creates one asset in the library + Serene album. Returns its local identifier.
    private func create(_ build: @escaping (PHAssetCreationRequest) -> Void) throws -> String? {
        let album = ensureAlbum()
        var id: String?
        try PHPhotoLibrary.shared().performChangesAndWait {
            let req = PHAssetCreationRequest.forAsset()
            req.location = LocationTagger.shared.forPhoto
            build(req)
            id = req.placeholderForCreatedAsset?.localIdentifier
            if let album, let p = req.placeholderForCreatedAsset {
                PHAssetCollectionChangeRequest(for: album)?.addAssets([p] as NSArray)
            }
        }
        return id
    }

    /// Bake mode: only the filtered photo is stored.
    func saveBaked(_ data: Data, uti: String, lookID: String? = nil, completion: @escaping (Result<Void, Error>) -> Void) {
        authorize { ok in
            guard ok else { completion(.failure(LibraryError.notAllowed)); return }
            do {
                let id = try self.create { req in
                    let o = PHAssetResourceCreationOptions()
                    o.uniformTypeIdentifier = uti
                    req.addResource(with: .photo, data: data, options: o)
                }
                LookIndex.shared.set(lookID, for: id)
                completion(.success(()))
            } catch {
                completion(.failure(error))
            }
        }
    }

    /// Editable mode: original + rendered + recipe in a single asset.
    /// Falls back to "save original, then apply edit" if Photos rejects the one-step form.
    func saveEditable(original: Data, originalUTI: String? = nil, rendered: Data, recipe: FilmRecipe,
                      completion: @escaping (Result<Void, Error>) -> Void) {
        let originalOptions = PHAssetResourceCreationOptions()
        originalOptions.uniformTypeIdentifier = originalUTI
        authorize { ok in
            guard ok else { completion(.failure(LibraryError.notAllowed)); return }
            guard let recipeData = try? JSONEncoder().encode(recipe) else {
                completion(.failure(LibraryError.failed)); return
            }
            do {
                let plist = try self.adjustmentPlist(recipeData)
                let id = try self.create { req in
                    req.addResource(with: .photo, data: original, options: originalOptions)
                    let r = PHAssetResourceCreationOptions()
                    r.uniformTypeIdentifier = "public.jpeg"
                    req.addResource(with: .fullSizePhoto, data: rendered, options: r)
                    req.addResource(with: .adjustmentData, data: plist, options: nil)
                }
                LookIndex.shared.set(recipe.lookID, for: id)
                completion(.success(()))
            } catch {
                // Two-step fallback.
                do {
                    guard let id = try self.create({ req in
                        req.addResource(with: .photo, data: original, options: originalOptions)
                    }), let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else {
                        completion(.failure(LibraryError.failed)); return
                    }
                    self.applyEdit(to: asset, rendered: rendered, recipe: recipe, completion: completion)
                } catch {
                    completion(.failure(error))
                }
            }
        }
    }

    /// Video: always "baked" (the look is rendered into the frames).
    func saveVideo(_ url: URL, lookID: String? = nil, completion: @escaping (Result<Void, Error>) -> Void) {
        authorize { ok in
            guard ok else { completion(.failure(LibraryError.notAllowed)); return }
            do {
                let id = try self.create { req in
                    let o = PHAssetResourceCreationOptions()
                    o.shouldMoveFile = true
                    req.addResource(with: .video, fileURL: url, options: o)
                }
                LookIndex.shared.set(lookID, for: id)
                completion(.success(()))
            } catch {
                completion(.failure(error))
            }
        }
    }

    private func adjustmentPlist(_ recipeData: Data) throws -> Data {
        let dict: [String: Any] = [
            "adjustmentFormatIdentifier": Self.formatID,
            "adjustmentFormatVersion": Self.formatVersion,
            "adjustmentData": recipeData,
            "adjustmentBaseVersion": 0,
            "adjustmentEditorBundleID": Bundle.main.bundleIdentifier ?? "com.rahmanatmja.serene",
            "adjustmentTimestamp": Date(),
        ]
        return try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
    }

    // MARK: Editing
    static func editingOptions() -> PHContentEditingInputRequestOptions {
        let opts = PHContentEditingInputRequestOptions()
        opts.isNetworkAccessAllowed = true
        opts.canHandleAdjustmentData = { $0.formatIdentifier == PhotoLibrary.formatID }
        return opts
    }

    static func recipe(from input: PHContentEditingInput) -> FilmRecipe? {
        guard let adj = input.adjustmentData, adj.formatIdentifier == formatID else { return nil }
        return try? JSONDecoder().decode(FilmRecipe.self, from: adj.data)
    }

    func applyEdit(to asset: PHAsset, rendered: Data, recipe: FilmRecipe,
                   completion: @escaping (Result<Void, Error>) -> Void) {
        asset.requestContentEditingInput(with: Self.editingOptions()) { input, _ in
            guard let input else { completion(.failure(LibraryError.failed)); return }
            self.applyEdit(to: asset, input: input, rendered: rendered, recipe: recipe, completion: completion)
        }
    }

    func applyEdit(to asset: PHAsset, input: PHContentEditingInput, rendered: Data, recipe: FilmRecipe,
                   completion: @escaping (Result<Void, Error>) -> Void) {
        guard let recipeData = try? JSONEncoder().encode(recipe) else {
            completion(.failure(LibraryError.failed)); return
        }
        let output = PHContentEditingOutput(contentEditingInput: input)
        output.adjustmentData = PHAdjustmentData(formatIdentifier: Self.formatID,
                                                 formatVersion: Self.formatVersion,
                                                 data: recipeData)
        do {
            try rendered.write(to: output.renderedContentURL)
        } catch {
            completion(.failure(error)); return
        }
        PHPhotoLibrary.shared().performChanges({
            PHAssetChangeRequest(for: asset).contentEditingOutput = output
        }) { ok, error in
            if ok { LookIndex.shared.set(recipe.lookID, for: asset.localIdentifier) }
            if ok { completion(.success(())) } else { completion(.failure(error ?? LibraryError.failed)) }
        }
    }

    /// Reads the Serene recipe stored with a photo, if any.
    func loadRecipe(_ asset: PHAsset, completion: @escaping (FilmRecipe?) -> Void) {
        asset.requestContentEditingInput(with: Self.editingOptions()) { input, _ in
            completion(input.flatMap { Self.recipe(from: $0) })
        }
    }

    /// Renders a recipe onto a photo (from its original when Serene edited it before) and saves the edit.
    func applyRecipe(_ recipe: FilmRecipe, to asset: PHAsset, completion: @escaping (Result<Void, Error>) -> Void) {
        asset.requestContentEditingInput(with: Self.editingOptions()) { input, _ in
            DispatchQueue.global(qos: .userInitiated).async {
                guard let input, let url = input.fullSizeImageURL,
                      let raw = (RawDecoder.isRaw(url) ? RawDecoder.decode(url: url) : nil) ?? CIImage(contentsOf: url) else {
                    completion(.failure(LibraryError.failed)); return
                }
                // Keep the photo's own crop / stamp if it had a Serene recipe.
                var r = recipe
                if let old = Self.recipe(from: input) {
                    r.aspect = old.aspect; r.stamp = old.stamp; r.zoom = old.zoom
                    r.quarterTurns = old.quarterTurns; r.straighten = old.straighten
                    r.cropZoom = old.cropZoom; r.cropX = old.cropX; r.cropY = old.cropY
                } else {
                    r.aspect = nil; r.zoom = nil; r.quarterTurns = nil; r.straighten = nil
                    r.cropZoom = nil; r.cropX = nil; r.cropY = nil
                }
                // Border caption uses this photo's own look name and date.
                if r.border != nil && recipe.borderText != nil {
                    r.borderText = DateStamp.borderCaption(look: FilmLook.find(r.lookID).name, date: asset.creationDate ?? Date())
                }
                let img = raw.oriented(forExifOrientation: input.fullSizeImageOrientation)
                let mask = Portrait.mask(fromURL: url, orientation: input.fullSizeImageOrientation)
                let out = RecipeRenderer.render(img, recipe: r, seed: 0, mask: mask)
                let cs = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
                let q = [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.92]
                guard let jpeg = self.renderContext.jpegRepresentation(of: out, colorSpace: cs, options: q) else {
                    completion(.failure(LibraryError.failed)); return
                }
                self.applyEdit(to: asset, input: input, rendered: jpeg, recipe: r, completion: completion)
            }
        }
    }

    private let renderContext = CIContext(options: [.cacheIntermediates: false])

    func delete(_ asset: PHAsset, completion: @escaping (Bool) -> Void) {
        delete([asset], completion: completion)
    }

    func delete(_ assets: [PHAsset], completion: @escaping (Bool) -> Void) {
        PHPhotoLibrary.shared().performChanges({
            PHAssetChangeRequest.deleteAssets(assets as NSArray)
        }) { ok, _ in DispatchQueue.main.async { completion(ok) } }
    }

    /// Developed roll: each file becomes a photo in the Serene album, dated when it was shot.
    func saveRoll(_ files: [(URL, Date, CLLocation?)], lookID: String? = nil, completion: @escaping (Bool) -> Void) {
        authorize { ok in
            guard ok else { completion(false); return }
            let album = self.album()
            var ids: [String] = []
            PHPhotoLibrary.shared().performChanges({
                var placeholders: [PHObjectPlaceholder] = []
                for (url, date, loc) in files {
                    let req = PHAssetCreationRequest.forAsset()
                    req.creationDate = date
                    req.location = loc
                    req.addResource(with: .photo, fileURL: url, options: nil)
                    if let p = req.placeholderForCreatedAsset { placeholders.append(p); ids.append(p.localIdentifier) }
                }
                if let album, let change = PHAssetCollectionChangeRequest(for: album) {
                    change.addAssets(placeholders as NSArray)
                }
            }, completionHandler: { ok, _ in
                if ok { for id in ids { LookIndex.shared.set(lookID, for: id) } }
                completion(ok)
            })
        }
    }

    func setFavorite(_ assets: [PHAsset], _ on: Bool, completion: @escaping (Bool) -> Void) {
        PHPhotoLibrary.shared().performChanges({
            for a in assets { PHAssetChangeRequest(for: a).isFavorite = on }
        }, completionHandler: { ok, _ in DispatchQueue.main.async { completion(ok) } })
    }

    /// Live Photo: still + paired movie (both carry the same content identifier).
    func saveLive(photo: Data, photoUTI: String, movie: URL, lookID: String? = nil,
                  completion: @escaping (Result<Void, Error>) -> Void) {
        authorize { ok in
            guard ok else { completion(.failure(LibraryError.notAllowed)); return }
            do {
                let id = try self.create { req in
                    let p = PHAssetResourceCreationOptions()
                    p.uniformTypeIdentifier = photoUTI
                    req.addResource(with: .photo, data: photo, options: p)
                    let m = PHAssetResourceCreationOptions()
                    m.shouldMoveFile = true
                    req.addResource(with: .pairedVideo, fileURL: movie, options: m)
                }
                LookIndex.shared.set(lookID, for: id)
                completion(.success(()))
            } catch {
                completion(.failure(error))
            }
        }
    }

    // MARK: Images
    func thumbnail(for asset: PHAsset, size: CGSize, completion: @escaping (UIImage?) -> Void) {
        let o = PHImageRequestOptions()
        o.deliveryMode = .opportunistic
        o.isNetworkAccessAllowed = true
        o.resizeMode = .fast
        PHImageManager.default().requestImage(for: asset, targetSize: size, contentMode: .aspectFill, options: o) { img, _ in
            completion(img)
        }
    }

    func latestThumbnail(completion: @escaping (UIImage?) -> Void) {
        // albumAssets() is oldest → newest, so the latest is the last one.
        guard isAuthorized, let latest = albumAssets().last else { completion(nil); return }
        thumbnail(for: latest, size: CGSize(width: 200, height: 200), completion: completion)
    }
}
