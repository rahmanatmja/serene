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
    let part = (start: 0.0, duration: 1.2, still: 0.7), id = UUID().uuidString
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
    // The chosen piece.
    var w = VideoSpan(length: 10, least: 0.5, most: 3, around: 9.9)
    func near(_ s: VideoSpan, _ a: Double, _ b: Double) -> Bool { abs(s.lo - a) < 0.001 && abs(s.hi - b) < 0.001 }
    var spans = near(w, 7, 10)
    w.move(to: 2); spans = spans && near(w, 2, 5)
    w.start(4.9); spans = spans && near(w, 4.9, 5.4)
    w.end(9); spans = spans && near(w, 6, 9)
    w.start(1); spans = spans && near(w, 1, 4)
    w.end(-5); spans = spans && near(w, 0, 0.5)
    print("spans", spans)
    // Turn once to the right: what was on the left is on top. Then cut 9:16 out of it, at the right end.
    let red = CIImage(color: .red).cropped(to: CGRect(x: 0, y: 0, width: 400, height: 300))
    let both = red.composited(over: CIImage(color: .blue).cropped(to: CGRect(x: 0, y: 0, width: 800, height: 300)))
    var shape = VideoShape(turns: 1)
    func colour(_ i: CIImage, _ x: CGFloat, _ y: CGFloat) -> String {
        var p = [UInt8](repeating: 0, count: 4)
        context.render(i, toBitmap: &p, rowBytes: 4, bounds: CGRect(x: x, y: y, width: 1, height: 1), format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        return p[0] > 200 ? "red" : p[2] > 200 ? "blue" : "\(p)"
    }
    let turned = shape.apply(both, size: CGSize(width: 300, height: 800))
    var cuts = turned.extent == CGRect(x: 0, y: 0, width: 300, height: 800) && colour(turned, 150, 790) == "red" && colour(turned, 150, 10) == "blue"
    shape = VideoShape(aspect: 9.0 / 16, x: 1)
    let cut = shape.apply(both, size: CGSize(width: 90, height: 160))
    cuts = cuts && shape.rect(in: CGSize(width: 800, height: 300)).minX > 600 && colour(cut, 2, 80) == "blue"
    shape.x = 0
    cuts = cuts && colour(shape.apply(both, size: CGSize(width: 90, height: 160)), 88, 80) == "red"
    print("cuts", cuts)
    // A piece of the film, 1:1, without sound; and one picture out of it.
    let square = try await VideoLook.composition(film, longest: 3840, shape: VideoShape(turns: 1, aspect: 1), context: context) { i, _ in i }
    let one = try await VideoLook.picture(film, at: 1.19, composition: square)
    let short = dir.appendingPathComponent("short-\(id).mov")
    var trimmed = 0.0
    if let e = AVAssetExportSession(asset: film.asset, presetName: AVAssetExportPresetHEVCHighestQuality) {
        e.outputURL = short; e.outputFileType = .mov; e.videoComposition = square
        e.audioMix = VideoLook.mix(film, volume: 0)
        e.timeRange = CMTimeRange(start: CMTime(seconds: 0.3, preferredTimescale: 600), duration: CMTime(seconds: 0.5, preferredTimescale: 600))
        await e.export()
        trimmed = (try? await AVURLAsset(url: short).load(.duration).seconds) ?? 0
    }
    print("square", square.renderSize, one.width, one.height, "size", film.size, "trimmed to", trimmed)
    ok = ok && spans && cuts && square.renderSize == CGSize(width: 360, height: 360) && one.width == 360 && abs(trimmed - 0.5) < 0.06
    print(ok ? "video OK" : "video FAILED")
    exit(ok ? 0 : 1)
} catch {
    print("video FAILED", error)
    exit(1)
}
