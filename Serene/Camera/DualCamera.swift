import AVFoundation
import CoreImage

/// Back and front camera running at the same time (Dual mode), so both are visible before the shot.
/// All configuration calls run on the caller's (session) queue.
final class DualCamera: NSObject {
    static var isSupported: Bool { AVCaptureMultiCamSession.isMultiCamSupported }

    let session = AVCaptureMultiCamSession()
    private(set) var back: AVCaptureDevice?
    private(set) var front: AVCaptureDevice?
    /// Called for every frame (upright portrait; the front one mirrored like a mirror).
    var onFrame: ((_ isFront: Bool, _ image: CIImage) -> Void)?

    private let backVideo = AVCaptureVideoDataOutput()
    private let frontVideo = AVCaptureVideoDataOutput()
    private let backPhoto = AVCapturePhotoOutput()
    private let frontPhoto = AVCapturePhotoOutput()
    private let queue = DispatchQueue(label: "serene.dual", qos: .userInteractive)
    private var photoDone: ((Data?) -> Void)?
    private var photoData: Data?
    private var ready = false

    /// Builds the session once. False when this phone can't run both cameras.
    func configure() -> Bool {
        if ready { return true }
        guard Self.isSupported,
              let b = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let f = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front),
              let bi = try? AVCaptureDeviceInput(device: b),
              let fi = try? AVCaptureDeviceInput(device: f) else { return false }
        session.beginConfiguration()
        guard session.canAddInput(bi) else { session.commitConfiguration(); return false }
        session.addInputWithNoConnections(bi)
        guard session.canAddInput(fi) else { session.commitConfiguration(); return false }
        session.addInputWithNoConnections(fi)
        Self.setFormat(b, maxWidth: 1920)
        Self.setFormat(f, maxWidth: 1920)
        let ok = wire(bi, video: backVideo, photo: backPhoto, mirrored: false)
            && wire(fi, video: frontVideo, photo: frontPhoto, mirrored: true)
        session.commitConfiguration()
        guard ok else { return false }
        // Too heavy for the hardware: step both cameras down.
        for width in [Int32(1440), 1280, 1024] where session.hardwareCost > 1 {
            session.beginConfiguration()
            Self.setFormat(b, maxWidth: width)
            Self.setFormat(f, maxWidth: width)
            session.commitConfiguration()
        }
        guard session.hardwareCost <= 1 else { return false }
        Self.setPhotoSize(backPhoto, b)
        Self.setPhotoSize(frontPhoto, f)
        back = b
        front = f
        ready = true
        return true
    }

    func start() -> Bool {
        if !session.isRunning { session.startRunning() }
        return session.isRunning
    }

    func stop() {
        if session.isRunning { session.stopRunning() }
    }

    /// Full-resolution photo from one of the cameras.
    func capture(front isFront: Bool, angle: CGFloat, mirrored: Bool, flash: AVCaptureDevice.FlashMode,
                 completion: @escaping (Data?) -> Void) {
        let output = isFront ? frontPhoto : backPhoto
        guard photoDone == nil, let c = output.connection(with: .video), c.isActive else { completion(nil); return }
        if c.isVideoRotationAngleSupported(angle) { c.videoRotationAngle = angle }
        if c.isVideoMirroringSupported {
            c.automaticallyAdjustsVideoMirroring = false
            c.isVideoMirrored = mirrored
        }
        let s = output.availablePhotoCodecTypes.contains(.hevc)
            ? AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc]) : AVCapturePhotoSettings()
        s.maxPhotoDimensions = output.maxPhotoDimensions
        if output.supportedFlashModes.contains(flash) { s.flashMode = flash }
        ShutterFeedback.silenceSystemSound(s, on: output)
        photoDone = completion
        photoData = nil
        output.capturePhoto(with: s, delegate: self)
    }

    // MARK: Setup helpers
    private func wire(_ input: AVCaptureDeviceInput, video: AVCaptureVideoDataOutput,
                      photo: AVCapturePhotoOutput, mirrored: Bool) -> Bool {
        let d = input.device
        guard let port = input.ports(for: .video, sourceDeviceType: d.deviceType,
                                     sourceDevicePosition: d.position).first else { return false }
        video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        video.alwaysDiscardsLateVideoFrames = true
        video.setSampleBufferDelegate(self, queue: queue)
        for output in [video, photo] as [AVCaptureOutput] {
            guard session.canAddOutput(output) else { return false }
            session.addOutputWithNoConnections(output)
            let c = AVCaptureConnection(inputPorts: [port], output: output)
            guard session.canAddConnection(c) else { return false }
            session.addConnection(c)
            if c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 }
            if c.isVideoMirroringSupported {
                c.automaticallyAdjustsVideoMirroring = false
                c.isVideoMirrored = mirrored
            }
        }
        return true
    }

    /// Largest 4:3 format up to `maxWidth` that may run together with another camera.
    private static func setFormat(_ d: AVCaptureDevice, maxWidth: Int32) {
        func size(_ f: AVCaptureDevice.Format) -> CMVideoDimensions { CMVideoFormatDescriptionGetDimensions(f.formatDescription) }
        let usable = d.formats.filter { f in
            let s = size(f)
            let sub = CMFormatDescriptionGetMediaSubType(f.formatDescription)
            return f.isMultiCamSupported && s.width <= maxWidth
                && abs(Double(s.width) / Double(max(s.height, 1)) - 4.0 / 3.0) < 0.02
                && sub == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                && f.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= 30 && $0.maxFrameRate >= 30 }
        }
        func pixels(_ f: AVCaptureDevice.Format) -> Int {
            f.supportedMaxPhotoDimensions.map { Int($0.width) * Int($0.height) }.max() ?? 0
        }
        guard let best = usable.max(by: { (size($0).width, pixels($0)) < (size($1).width, pixels($1)) }),
              (try? d.lockForConfiguration()) != nil else { return }
        d.activeFormat = best
        d.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
        d.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: 30)
        d.unlockForConfiguration()
    }

    private static func setPhotoSize(_ o: AVCapturePhotoOutput, _ d: AVCaptureDevice) {
        let all = d.activeFormat.supportedMaxPhotoDimensions
        let upTo12 = all.filter { Int($0.width) * Int($0.height) <= 13_000_000 }
        if let best = (upTo12.isEmpty ? all : upTo12).max(by: {
            Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height)
        }) { o.maxPhotoDimensions = best }
    }
}

extension DualCamera: AVCaptureVideoDataOutputSampleBufferDelegate, AVCapturePhotoCaptureDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let b = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        onFrame?(output === frontVideo, CIImage(cvPixelBuffer: b))
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if error == nil { photoData = photo.fileDataRepresentation() }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
                     error: Error?) {
        let done = photoDone, data = photoData
        photoDone = nil
        photoData = nil
        done?(data)
    }
}
