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

    init?(width: Int, height: Int, audioSettings: [String: Any]?, context: CIContext) {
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

    func appendVideo(_ image: CIImage, at time: CMTime) {
        guard !finished else { return }
        if !started {
            guard writer.startWriting() else { return }
            writer.startSession(atSourceTime: time)
            started = true
        }
        guard videoInput.isReadyForMoreMediaData, let pool = adaptor.pixelBufferPool else { return }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        guard let buffer else { return }
        context.render(image, to: buffer, bounds: CGRect(x: 0, y: 0, width: width, height: height),
                       colorSpace: colorSpace)
        adaptor.append(buffer, withPresentationTime: time)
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
        videoInput.markAsFinished()
        audioInput?.markAsFinished()
        writer.finishWriting {
            done(self.writer.status == .completed ? self.url : nil)
        }
    }
}
