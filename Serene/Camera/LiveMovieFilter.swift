import AVFoundation
import CoreImage

/// Re-encodes the movie half of a Live Photo with the film look.
/// Audio and the metadata tracks (content identifier, still-image time) are copied as they are,
/// so Photos still pairs the movie with the still.
final class LiveMovieFilter {
    private let source: URL
    private let output: URL
    private let look: FilmLook
    private let settings: FilmSettings
    private let seed: Int
    private let context: CIContext

    private var reader: AVAssetReader?
    private var writer: AVAssetWriter?
    private let queue = DispatchQueue(label: "serene.live", qos: .userInitiated)

    init(source: URL, look: FilmLook, settings: FilmSettings, seed: Int, context: CIContext) {
        self.source = source
        self.look = look
        self.settings = settings
        self.seed = seed
        self.context = context
        output = FileManager.default.temporaryDirectory
            .appendingPathComponent("live-\(UUID().uuidString).mov")
    }

    func run(completion: @escaping (URL?) -> Void) {
        Task {
            let url = await self.process()
            completion(url)
        }
    }

    private func process() async -> URL? {
        let asset = AVURLAsset(url: source)
        guard let tracks = try? await asset.load(.tracks),
              let video = tracks.first(where: { $0.mediaType == .video }),
              let size = try? await video.load(.naturalSize),
              let transform = try? await video.load(.preferredTransform),
              let reader = try? AVAssetReader(asset: asset),
              let writer = try? AVAssetWriter(outputURL: output, fileType: .mov) else { return nil }
        self.reader = reader
        self.writer = writer
        writer.metadata = (try? await asset.load(.metadata)) ?? []

        // Video: decode → film look → encode.
        let vOut = AVAssetReaderTrackOutput(track: video, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        vOut.alwaysCopiesSampleData = false
        guard reader.canAdd(vOut) else { return nil }
        reader.add(vOut)
        let w = Int(size.width) & ~1, h = Int(size.height) & ~1
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: w,
            AVVideoHeightKey: h,
        ])
        vIn.transform = transform
        vIn.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: vIn, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w,
            kCVPixelBufferHeightKey as String: h,
        ])
        guard writer.canAdd(vIn) else { return nil }
        writer.add(vIn)

        // Audio + metadata: copied untouched.
        var passthrough: [(AVAssetReaderTrackOutput, AVAssetWriterInput)] = []
        for t in tracks where t.mediaType == .audio || t.mediaType == .metadata {
            let hint = (try? await t.load(.formatDescriptions))?.first
            let o = AVAssetReaderTrackOutput(track: t, outputSettings: nil)
            let i = AVAssetWriterInput(mediaType: t.mediaType, outputSettings: nil, sourceFormatHint: hint)
            i.expectsMediaDataInRealTime = false
            if reader.canAdd(o) && writer.canAdd(i) {
                reader.add(o)
                writer.add(i)
                passthrough.append((o, i))
            }
        }

        guard reader.startReading(), writer.startWriting() else { return nil }
        writer.startSession(atSourceTime: .zero)

        let group = DispatchGroup()
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        var frame = 0

        group.enter()
        vIn.requestMediaDataWhenReady(on: queue) {
            while vIn.isReadyForMoreMediaData {
                guard let sample = vOut.copyNextSampleBuffer(),
                      let pb = CMSampleBufferGetImageBuffer(sample) else {
                    vIn.markAsFinished(); group.leave(); return
                }
                let t = CMSampleBufferGetPresentationTimeStamp(sample)
                frame += 1
                let img = FilmPipeline.apply(CIImage(cvPixelBuffer: pb), look: self.look, settings: self.settings,
                                             grainSeed: CGFloat(frame % 211) * 37, effectSeed: self.seed)
                guard let pool = adaptor.pixelBufferPool else { continue }
                var outBuf: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, pool, &outBuf)
                guard let outBuf else { continue }
                self.context.render(img, to: outBuf, bounds: CGRect(x: 0, y: 0, width: w, height: h),
                                    colorSpace: colorSpace)
                adaptor.append(outBuf, withPresentationTime: t)
            }
        }
        for (o, i) in passthrough {
            group.enter()
            i.requestMediaDataWhenReady(on: queue) {
                while i.isReadyForMoreMediaData {
                    guard let sample = o.copyNextSampleBuffer() else {
                        i.markAsFinished(); group.leave(); return
                    }
                    i.append(sample)
                }
            }
        }

        return await withCheckedContinuation { cont in
            group.notify(queue: queue) {
                guard reader.status == .completed else {
                    writer.cancelWriting()
                    cont.resume(returning: nil); return
                }
                writer.finishWriting {
                    cont.resume(returning: writer.status == .completed ? self.output : nil)
                }
            }
        }
    }
}
