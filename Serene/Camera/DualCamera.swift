import AVFoundation
import CoreImage
import ImageIO

/// Back and front camera running at the same time (Dual mode), so both are visible before the shot.
/// All configuration calls run on the caller's (session) queue.
final class DualCamera: NSObject {
    static var isSupported: Bool { AVCaptureMultiCamSession.isMultiCamSupported }

    let session = AVCaptureMultiCamSession()
    private(set) var back: AVCaptureDevice?
    private(set) var front: AVCaptureDevice?
    /// Called for every frame (upright portrait; the front one mirrored like a mirror).
    var onFrame: ((_ isFront: Bool, _ image: CIImage, _ time: CMTime) -> Void)?
    /// Microphone (video only).
    var onAudio: ((CMSampleBuffer) -> Void)?
    private let audioOutput = AVCaptureAudioDataOutput()
    private var audioInput: AVCaptureDeviceInput?
    var audioSettings: [String: Any]? {
        audioInput == nil ? nil : audioOutput.recommendedAudioSettingsForAssetWriter(writingTo: .mov) as? [String: Any]
    }

    private let backVideo = AVCaptureVideoDataOutput()
    private let frontVideo = AVCaptureVideoDataOutput()
    private let backPhoto = AVCapturePhotoOutput()
    private let frontPhoto = AVCapturePhotoOutput()
    private let queue = DispatchQueue(label: "serene.dual", qos: .userInteractive)
    private var photoDone: ((Data?) -> Void)?
    private var photoData: Data?
    private var ready = false

    /// Where it went wrong, for the message on screen.
    private(set) var problem = ""
    private var hasBackPhoto = false, hasFrontPhoto = false
    private var lastBack: CIImage?, lastFront: CIImage?
    private let frameLock = NSLock()
    private let stillContext = CIContext(options: [.cacheIntermediates: false])

    /// Builds the session once. False when this phone can't run both cameras.
    func configure() -> Bool {
        if ready { return true }
        guard Self.isSupported else { problem = "S1"; return false }
        guard let b = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let f = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front),
              let bi = try? AVCaptureDeviceInput(device: b),
              let fi = try? AVCaptureDeviceInput(device: f) else { problem = "S2"; return false }

        session.beginConfiguration()
        // The formats must allow two cameras before anything is connected.
        guard Self.setFormat(b, maxWidth: 1920), Self.setFormat(f, maxWidth: 1920) else {
            session.commitConfiguration(); problem = "F1"; return false
        }
        guard session.canAddInput(bi) else { session.commitConfiguration(); problem = "I1"; return false }
        session.addInputWithNoConnections(bi)
        guard session.canAddInput(fi) else { session.commitConfiguration(); problem = "I2"; return false }
        session.addInputWithNoConnections(fi)
        // The hardware budget counts a format's top frame rate unless it is capped here.
        for i in [bi, fi] { i.videoMinFrameDurationOverride = CMTime(value: 1, timescale: 30) }

        for v in [backVideo, frontVideo] {
            v.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            v.alwaysDiscardsLateVideoFrames = true
            v.setSampleBufferDelegate(self, queue: queue)
        }
        guard connect(bi, backVideo, mirrored: false) else { session.commitConfiguration(); problem = "V1"; return false }
        guard connect(fi, frontVideo, mirrored: true) else { session.commitConfiguration(); problem = "V2"; return false }
        // Nice to have: without them the photo is taken from the live picture.
        for o in [backPhoto, frontPhoto] { o.maxPhotoQualityPrioritization = .quality }
        hasBackPhoto = connect(bi, backPhoto, mirrored: false)
        hasFrontPhoto = connect(fi, frontPhoto, mirrored: true)
        session.commitConfiguration()

        // Too heavy for the hardware: first a lighter front camera (it is the small picture), then both,
        // and only at the very end without full-size photos.
        let steps: [(Int32, Int32)] = [(1920, 1440), (1920, 1280), (1920, 1024), (1920, 640), (1440, 1024), (1280, 640)]
        for st in steps where session.hardwareCost > 1 { resize(b, f, st.0, st.1) }
        if session.hardwareCost > 1 && hasFrontPhoto {
            drop(frontPhoto); hasFrontPhoto = false
            for st in steps { resize(b, f, st.0, st.1); if session.hardwareCost <= 1 { break } }
        }
        if session.hardwareCost > 1 && hasBackPhoto {
            drop(backPhoto); hasBackPhoto = false
            for st in steps { resize(b, f, st.0, st.1); if session.hardwareCost <= 1 { break } }
        }
        guard session.hardwareCost <= 1 else {
            problem = String(format: "C%.1f", session.hardwareCost)
            return false
        }
        if hasBackPhoto { Self.setPhotoSize(backPhoto, b) }
        if hasFrontPhoto { Self.setPhotoSize(frontPhoto, f) }
        back = b
        front = f
        ready = true
        return true
    }

    /// Microphone on for video, off for photos (no orange dot then).
    func setAudio(_ on: Bool) {
        if !on {
            guard let i = audioInput else { return }
            session.beginConfiguration()
            session.removeOutput(audioOutput)
            session.removeInput(i)
            session.commitConfiguration()
            audioInput = nil
            return
        }
        guard audioInput == nil, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
              MicRoute.apply(to: session, problem: { _ in }),
              let mic = AVCaptureDevice.default(for: .audio), let i = try? AVCaptureDeviceInput(device: mic) else { return }
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        guard session.canAddInput(i) else { return }
        session.addInputWithNoConnections(i)
        audioOutput.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(audioOutput), let port = i.ports.first(where: { $0.mediaType == .audio }) else {
            session.removeInput(i); return
        }
        session.addOutputWithNoConnections(audioOutput)
        let c = AVCaptureConnection(inputPorts: [port], output: audioOutput)
        guard session.canAddConnection(c) else {
            session.removeOutput(audioOutput)
            session.removeInput(i)
            return
        }
        session.addConnection(c)
        audioInput = i
    }

    private func resize(_ b: AVCaptureDevice, _ f: AVCaptureDevice, _ backWidth: Int32, _ frontWidth: Int32) {
        session.beginConfiguration()
        _ = Self.setFormat(b, maxWidth: backWidth)
        _ = Self.setFormat(f, maxWidth: frontWidth)
        session.commitConfiguration()
    }

    private func drop(_ o: AVCaptureOutput) {
        session.beginConfiguration()
        session.removeOutput(o)
        session.commitConfiguration()
    }

    /// Size of the photos of the big picture, in megapixels.
    var megapixels: Int {
        guard hasBackPhoto else { return 0 }
        let d = backPhoto.maxPhotoDimensions
        return Int((Double(d.width) * Double(d.height) / 1_000_000).rounded())
    }

    func start() -> Bool {
        // The normal camera may need a moment to let go.
        for wait in [0, 0.25, 0.5] {
            if session.isRunning { return true }
            if wait > 0 { Thread.sleep(forTimeInterval: wait) }
            session.startRunning()
        }
        if !session.isRunning { problem = "R1" }
        return session.isRunning
    }

    func stop() {
        if session.isRunning { session.stopRunning() }
    }

    /// Full-resolution photo from one of the cameras.
    func capture(front isFront: Bool, angle: CGFloat, mirrored: Bool, flash: AVCaptureDevice.FlashMode,
                 completion: @escaping (Data?) -> Void) {
        guard isFront ? hasFrontPhoto : hasBackPhoto else {
            completion(still(front: isFront, angle: angle, mirrored: mirrored))
            return
        }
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
        s.photoQualityPrioritization = .quality
        if output.supportedFlashModes.contains(flash) { s.flashMode = flash }
        ShutterFeedback.silenceSystemSound(s, on: output)
        photoDone = completion
        photoData = nil
        output.capturePhoto(with: s, delegate: self)
    }

    // MARK: Setup helpers
    /// Photo from the live picture.
    private func still(front isFront: Bool, angle: CGFloat, mirrored: Bool) -> Data? {
        frameLock.lock()
        let frame = isFront ? lastFront : lastBack
        frameLock.unlock()
        guard var img = frame, let space = CGColorSpace(name: CGColorSpace.displayP3) else { return nil }
        // An un-mirrored front photo was asked to turn the other way; the live one turns with the screen.
        let held: CGFloat = isFront && (angle == 0 || angle == 180) ? 180 - angle : angle
        img = CameraModel.turned(RecipeRenderer.normalized(img), heldAt: held)
        if isFront && !mirrored {
            img = RecipeRenderer.normalized(img.transformed(by: CGAffineTransform(scaleX: -1, y: 1)))
        }
        return stillContext.jpegRepresentation(of: img, colorSpace: space, options: [
            CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.95])
    }

    private func connect(_ input: AVCaptureDeviceInput, _ output: AVCaptureOutput, mirrored: Bool) -> Bool {
        let d = input.device
        guard let port = input.ports(for: .video, sourceDeviceType: d.deviceType,
                                     sourceDevicePosition: d.position).first
                ?? input.ports.first(where: { $0.mediaType == .video }),
              session.canAddOutput(output) else { return false }
        session.addOutputWithNoConnections(output)
        let c = AVCaptureConnection(inputPorts: [port], output: output)
        guard session.canAddConnection(c) else { session.removeOutput(output); return false }
        session.addConnection(c)
        if c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 }
        if c.isVideoMirroringSupported {
            c.automaticallyAdjustsVideoMirroring = false
            c.isVideoMirrored = mirrored
        }
        return true
    }

    /// Largest 4:3 format up to `maxWidth` that may run together with another camera; of those the lightest
    /// (no 48MP or high-speed variants, they use up the budget for both cameras).
    private static func setFormat(_ d: AVCaptureDevice, maxWidth: Int32) -> Bool {
        func size(_ f: AVCaptureDevice.Format) -> CMVideoDimensions { CMVideoFormatDescriptionGetDimensions(f.formatDescription) }
        let usable = d.formats.filter { f in
            let s = size(f)
            let sub = CMFormatDescriptionGetMediaSubType(f.formatDescription)
            return f.isMultiCamSupported && s.width <= maxWidth
                && abs(Double(s.width) / Double(max(s.height, 1)) - 4.0 / 3.0) < 0.02
                && (sub == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                    || sub == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
                && f.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= 30 && $0.maxFrameRate >= 30 }
        }
        func pixels(_ f: AVCaptureDevice.Format) -> Int {
            f.supportedMaxPhotoDimensions.map { Int($0.width) * Int($0.height) }.max() ?? 0
        }
        func speed(_ f: AVCaptureDevice.Format) -> Double { f.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0 }
        func rank(_ f: AVCaptureDevice.Format) -> (Int, Int32, Int, Int, Double) {
            let p = pixels(f)
            // Full 12MP photos come first: a light video format alone gives small, soft photos.
            return (p >= 12_000_000 ? 1 : 0, size(f).width, p <= 13_000_000 ? 1 : 0, f.isVideoBinned ? 1 : 0, -speed(f))
        }
        guard let best = usable.max(by: { rank($0) < rank($1) }),
              (try? d.lockForConfiguration()) != nil else { return false }
        d.activeFormat = best
        d.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
        d.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: 30)
        d.unlockForConfiguration()
        return true
    }

    private static func setPhotoSize(_ o: AVCapturePhotoOutput, _ d: AVCaptureDevice) {
        let all = d.activeFormat.supportedMaxPhotoDimensions
        let upTo12 = all.filter { Int($0.width) * Int($0.height) <= 13_000_000 }
        if let best = (upTo12.isEmpty ? all : upTo12).max(by: {
            Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height)
        }) { o.maxPhotoDimensions = best }
    }
}

extension DualCamera: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate, AVCapturePhotoCaptureDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === audioOutput { onAudio?(sampleBuffer); return }
        guard let b = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let image = CIImage(cvPixelBuffer: b), isFront = output === frontVideo
        frameLock.lock()
        if isFront { lastFront = image } else { lastBack = image }
        frameLock.unlock()
        onFrame?(isFront, image, CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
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
