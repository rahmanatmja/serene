import AVFoundation
import CoreImage

let url = URL(fileURLWithPath: CommandLine.arguments[1]), context = CIContext()
do {
    let film = try await VideoLook.open(url)
    print("tracks", film.asset.tracks.map(\.mediaType.rawValue), "fps", film.fps, "seconds", film.seconds)
    let c = try await VideoLook.composition(film, longest: 480, context: context) { img, _ in
        img.applyingFilter("CIColorInvert")
    }
    print("size", c.renderSize)
    let images = AVAssetImageGenerator(asset: film.asset)
    images.videoComposition = c
    images.requestedTimeToleranceBefore = .zero
    images.requestedTimeToleranceAfter = .zero
    let shot = try await images.image(at: CMTime(value: 1, timescale: 2)).image
    print("picture", shot.width, shot.height)
    var ok = film.asset.tracks.count == 2 && abs(film.seconds - 1.2) < 0.1 && c.renderSize == CGSize(width: 270, height: 480)
        && shot.width == 270 && shot.height == 480
    let out = FileManager.default.temporaryDirectory.appendingPathComponent("check-\(UUID().uuidString).mov")
    if let e = AVAssetExportSession(asset: film.asset, presetName: AVAssetExportPresetHEVCHighestQuality) {
        e.outputURL = out; e.outputFileType = .mov; e.videoComposition = c
        await e.export()
        let again = AVURLAsset(url: out)
        let v = try? await again.loadTracks(withMediaType: .video).first
        let size = try? await v?.load(.naturalSize), sound = (try? await again.loadTracks(withMediaType: .audio).count) ?? 0
        print("saved", e.status == .completed, size as Any, "sound tracks", sound, e.error as Any)
        ok = ok && e.status == .completed && sound == 1
    }
    print(ok ? "video OK" : "video FAILED")
    exit(ok ? 0 : 1)
} catch {
    print("video FAILED", error)
    exit(1)
}
