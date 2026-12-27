import AVFoundation
import CoreImage

/// Reads a film from anywhere (iPhone, DJI, GoPro…) and draws every picture of it through a filter.
enum VideoLook {
    enum Problem: Error { case missing, noVideo }

    struct Source {
        let asset: AVMutableComposition
        let fps: Double
        let seconds: Double
    }

    /// Only the film and its sound. Action cameras also store a preview picture, motion data and more as
    /// extra tracks, which would confuse the player.
    static func open(_ url: URL) async throws -> Source {
        guard FileManager.default.fileExists(atPath: url.path) else { throw Problem.missing }
        let file = AVURLAsset(url: url)
        var best: (track: AVAssetTrack, pixels: CGFloat)?
        for t in try await file.loadTracks(withMediaType: .video) {
            let s = try await t.load(.naturalSize)
            if s.width * s.height > (best?.pixels ?? 0) { best = (t, s.width * s.height) }
        }
        let out = AVMutableComposition()
        guard let film = best?.track,
              let v = out.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw Problem.noVideo }
        let range = try await film.load(.timeRange)
        try v.insertTimeRange(range, of: film, at: .zero)
        v.preferredTransform = try await film.load(.preferredTransform)
        for t in (try? await file.loadTracks(withMediaType: .audio)) ?? [] {
            guard let r = try? await t.load(.timeRange) else { continue }
            let part = r.intersection(range)
            guard part.duration > .zero, let a = out.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
            // Sound that can't be read is no reason to refuse the film.
            do { try a.insertTimeRange(part, of: t, at: part.start - range.start) } catch { out.removeTrack(a) }
        }
        var fps = Double(try await film.load(.nominalFrameRate))
        if !(fps >= 1) { fps = 30 }
        return Source(asset: out, fps: fps, seconds: range.duration.seconds)
    }

    /// `longest`: longest side of the result. `paint` gets the upright picture and its number.
    static func composition(_ source: Source, longest: CGFloat, context: CIContext,
                            paint: @escaping (CIImage, Int) -> CIImage) async throws -> AVMutableVideoComposition {
        let rate = min(source.fps, 60)
        let c = try await AVMutableVideoComposition.videoComposition(with: source.asset, applyingCIFiltersWithHandler: { request in
            autoreleasepool {
                let size = request.renderSize, frame = CGRect(origin: .zero, size: size)
                var img = request.sourceImage
                let e = img.extent
                img = img.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
                if abs(e.width - size.width) > 0.5 || abs(e.height - size.height) > 0.5 {
                    img = img.clampedToExtent().transformed(by: CGAffineTransform(scaleX: size.width / e.width, y: size.height / e.height))
                }
                let n = max(Int((request.compositionTime.seconds * rate).rounded()), 0)
                request.finish(with: paint(img.cropped(to: frame), n).cropped(to: frame), context: context)
            }
        })
        let full = c.renderSize, k = min(longest / max(full.width, full.height, 1), 1)
        func even(_ v: CGFloat) -> CGFloat { max((v * k / 2).rounded() * 2, 2) }
        c.renderSize = CGSize(width: even(full.width), height: even(full.height))
        // HDR films are brought to normal range: the looks are made for that.
        c.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        c.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        c.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        if source.fps > 61 {
            c.sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid
            c.frameDuration = CMTime(value: 1, timescale: 60)
        }
        return c
    }
}
