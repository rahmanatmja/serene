import AppKit
import AVFoundation
import ImageIO
import CoreImage
import Photos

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
    // Live Photo: let Apple's own reader decide whether the two files belong together.
    let part = LiveMaker.window(length: 1.2, at: 0.7), id = UUID().uuidString
    let dir = FileManager.default.temporaryDirectory
    let still = dir.appendingPathComponent("\(id).heic"), movie = dir.appendingPathComponent("\(id).mov")
    guard let photo = LiveMaker.photo(shot, id: id) else { throw LiveMaker.Problem.failed }
    try photo.write(to: still)
    try await LiveMaker.movie(from: out, to: movie, still: CMTime(seconds: part.still, preferredTimescale: 600), id: id)
    let kinds = try await AVURLAsset(url: movie).load(.tracks).map(\.mediaType.rawValue)
    var paired: Bool?
    PHLivePhoto.request(withResourceFileURLs: [still, movie], placeholderImage: nil, targetSize: .zero, contentMode: .default) { p, info in
        if (info[PHLivePhotoInfoIsDegradedKey] as? Bool) == true { return }
        paired = p != nil
        if p == nil { print("live info", info) }
    }
    for _ in 0..<100 where paired == nil { try await Task.sleep(nanoseconds: 100_000_000) }
    print("live tracks", kinds, "window", part, "paired", paired as Any)
    // Photos may not answer on a build machine, so the parts are also checked one by one: the same name in both, and the mark.
    let half = AVURLAsset(url: movie)
    var inMovie: String?
    for m in try await half.load(.metadata) where m.identifier?.rawValue == "mdta/com.apple.quicktime.content.identifier" { inMovie = try await m.load(.stringValue) }
    let props = CGImageSourceCreateWithURL(still as CFURL, nil).flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [String: Any] }
    let inPhoto = (props?[kCGImagePropertyMakerAppleDictionary as String] as? [String: Any])?["17"] as? String
    var mark: Double?
    if let t = try await half.loadTracks(withMediaType: .metadata).first {
        let r = try AVAssetReader(asset: half), o = AVAssetReaderTrackOutput(track: t, outputSettings: nil), a = AVAssetReaderOutputMetadataAdaptor(assetReaderTrackOutput: o)
        r.add(o)
        r.startReading()
        while let g = a.nextTimedMetadataGroup() {
            if g.items.contains(where: { $0.identifier?.rawValue == "mdta/com.apple.quicktime.still-image-time" }) { mark = g.timeRange.start.seconds }
        }
    }
    print("live names", inMovie == id, inPhoto == id, "mark", mark as Any)
    ok = ok && kinds.contains("meta") && inMovie == id && inPhoto == id && mark.map { abs($0 - part.still) < 0.02 } == true
    let w = LiveMaker.window(length: 10, at: 9.9)
    ok = ok && abs(w.start - 7) < 0.001 && w.duration == 3 && w.still > 2.8
    print(ok ? "video OK" : "video FAILED")
    exit(ok ? 0 : 1)
} catch {
    print("video FAILED", error)
    exit(1)
}
