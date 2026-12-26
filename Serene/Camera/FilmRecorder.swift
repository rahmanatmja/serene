import AVFoundation
import CoreImage

/// Writes filtered video frames (+ microphone audio) to a .mov with AVAssetWriter.
/// All calls must come from the same serial queue (the camera's video queue).
final class FilmRecorder {
    let url: URL
    let width: Int
    let height: Int
    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private var audioInput: AVAssetWriterInput?
    private let context: CIContext
    private let colorSpace = CGColorSpace(name: CGColorSpace.itur_709) ?? CGColorSpaceCreateDeviceRGB()
    private(set) var started = false
    private var finished = false

    private var lastTime = CMTime.invalid
    /// Where the picture stopped being complete, close to the end.
    private var gapAt: CMTime?
    private let frame: Double          // seconds per frame

    /// Enough for leaves, water and grain: about 25 Mbit/s for 1080p at 60.
    static func bitRate(width: Int, height: Int, fps: Int, small: Bool) -> Int {
        let pixels = Double(width * height)
        let perPixel = (pixels > 4_000_000 ? 0.12 : 0.2) * (fps <= 30 ? 1.25 : 1)
        return Int(pixels * Double(max(fps, 24)) * perPixel * (small ? 0.48 : 1))
    }

    init?(width: Int, height: Int, fps: Int, small: Bool, audioSettings: [String: Any]?, context: CIContext) {
        frame = 1 / Double(max(fps, 1))
        let name = "Serene-\(Int(Date().timeIntervalSince1970)).mov"
        url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: url)
        guard let w = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return nil }
        writer = w
        self.width = width
        self.height = height
        self.context = context

        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: Self.bitRate(width: width, height: height, fps: fps, small: small),
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoMaxKeyFrameIntervalKey: fps,
            ],
        ])
        video.expectsMediaDataInRealTime = true
        guard writer.canAdd(video) else { return nil }
        writer.add(video)
        videoInput = video
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])

        if let audioSettings {
            let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            audio.expectsMediaDataInRealTime = true
            if writer.canAdd(audio) {
                writer.add(audio)
                audioInput = audio
            }
        }
    }

    /// Everything that takes time happens before the first picture counts: opening the file, building the filters.
    func prepare(with image: CIImage) {
        guard writer.status == .unknown, writer.startWriting(), let pool = adaptor.pixelBufferPool else { return }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        guard let buffer else { return }
        context.render(image, to: buffer, bounds: CGRect(x: 0, y: 0, width: width, height: height), colorSpace: colorSpace)
    }

    func appendVideo(_ image: CIImage, at time: CMTime) {
        guard !finished, writer.status == .unknown ? writer.startWriting() : writer.status == .writing else { return }
        if !started {
            writer.startSession(atSourceTime: time)
            started = true
        }
        // A moment of patience instead of losing the picture; the next ones wait in line.
        var waited = 0
        while !videoInput.isReadyForMoreMediaData && waited < 150 { usleep(2000); waited += 1 }
        if lastTime.isValid, (time - lastTime).seconds > frame * 3.5 { gapAt = lastTime }
        guard videoInput.isReadyForMoreMediaData, let pool = adaptor.pixelBufferPool else { return }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        guard let buffer else { return }
        context.render(image, to: buffer, bounds: CGRect(x: 0, y: 0, width: width, height: height),
                       colorSpace: colorSpace)
        if adaptor.append(buffer, withPresentationTime: time) { lastTime = time }
    }

    /// False when the writer isn't ready yet (try the same sample again later).
    func appendAudio(_ sample: CMSampleBuffer) -> Bool {
        guard let audioInput else { return true }
        guard started, !finished, audioInput.isReadyForMoreMediaData else { return false }
        audioInput.append(sample)
        return true
    }

    func finish(_ done: @escaping (URL?) -> Void) {
        guard started, !finished else { finished = true; done(nil); return }
        finished = true
        // Pictures missing in the last second and a half: end before the hole, not with a jump and a freeze.
        let step = CMTime(seconds: frame, preferredTimescale: 600)
        if lastTime.isValid {
            let end = gapAt.flatMap { (lastTime - $0).seconds < 1.5 ? $0 : nil } ?? lastTime
            writer.endSession(atSourceTime: end + step)
        }
        videoInput.markAsFinished()
        audioInput?.markAsFinished()
        writer.finishWriting {
            done(self.writer.status == .completed ? self.url : nil)
        }
    }
}
