import Photos

enum SaveError: LocalizedError {
    case notAllowed
    var errorDescription: String? { "Izin galeri ditolak. Aktifkan di Settings > Serene > Photos." }
}

enum PhotoSaver {
    static func save(_ data: Data, uti: String, completion: @escaping (Result<Void, Error>) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                completion(.failure(SaveError.notAllowed)); return
            }
            PHPhotoLibrary.shared().performChanges({
                let options = PHAssetResourceCreationOptions()
                options.uniformTypeIdentifier = uti
                PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: options)
            }) { ok, error in
                if ok { completion(.success(())) }
                else { completion(.failure(error ?? SaveError.notAllowed)) }
            }
        }
    }
}
