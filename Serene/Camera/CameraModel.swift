import AVFoundation
import CoreImage
import UIKit

final class CameraModel: NSObject, ObservableObject {
    // MARK: UI state
    @Published var look: FilmLook = FilmLook.all[1] {
        didSet { updateRenderState() }
    }
    @Published var settings: FilmSettings = FilmLook.all[1].defaults {
        didSet { updateRenderState() }
    }
    @Published private(set) var zoomLabels: [String] = []
    @Published var zoomIndex: Int = 0
    @Published private(set) var isCapturing = false
    @Published private(set) var lastThumbnail: UIImage?
    @Published private(set) var permission: AVAuthorizationStatus = .notDetermined
    @Published var toast: String?

    // MARK: Capture
    let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "serene.session")
    private let videoQueue = DispatchQueue(label: "serene.video", qos: .userInteractive)
    private let processQueue = DispatchQueue(label: "serene.process", qos: .userInitiated)
    private let videoOutput = AVCaptureVideoDataOutput()
    private let photoOutput = AVCapturePhotoOutput()
    private var device: AVCaptureDevice?
    private var zoomFactors: [CGFloat] = []
    private var inFlight: [Int64: PhotoCaptureProcessor] = [:]
    private var configured = false

    // MARK: Thread-safe hand-off to the preview renderer
    private let lock = NSLock()
    private var _latestFrame: CIImage?
    private var _renderLook: FilmLook = FilmLook.all[1]
    private var _renderSettings: FilmSettings = FilmLook.all[1].defaults

    var latestFrame: CIImage? {
        lock.lock(); defer { lock.unlock() }
        return _latestFrame
    }
    var renderState: (FilmLook, FilmSettings) {
        lock.lock(); defer { lock.unlock() }
        return (_renderLook, _renderSettings)
    }
    private func updateRenderState() {
        lock.lock()
        _renderLook = look
        _renderSettings = settings
        lock.unlock()
    }

    let processingContext = CIContext(options: [.cacheIntermediates: false])

    // MARK: Lifecycle
    func start() {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        permission = status
        switch status {
        case .authorized:
            configureAndRun()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async {
                    self.permission = granted ? .authorized : .denied
                    if granted { self.configureAndRun() }
                }
            }
        default:
            break
        }
    }

    func stop() {
        sessionQueue.async {
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    private func configureAndRun() {
        sessionQueue.async {
            if !self.configured { self.configure() }
            if self.configured && !self.session.isRunning { self.session.startRunning() }
        }
    }

    private func configure() {
        session.beginConfiguration()
        session.sessionPreset = .photo

        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera],
            mediaType: .video, position: .back)
        guard let device = discovery.devices.first,
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            session.commitConfiguration()
            DispatchQueue.main.async { self.toast = "Kamera tidak tersedia" }
            return
        }
        session.addInput(input)
        self.device = device

        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
        if session.canAddOutput(videoOutput) { session.addOutput(videoOutput) }

        if session.canAddOutput(photoOutput) {
            session.addOutput(photoOutput)
            photoOutput.maxPhotoQualityPrioritization = .quality
        }

        for connection in [videoOutput.connection(with: .video), photoOutput.connection(with: .video)] {
            if let c = connection, c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 }
        }
        session.commitConfiguration()
        configured = true

        // Lens buttons. Virtual multi-camera devices start at the ultra wide (0.5x),
        // and switch to the next lens at each switch-over zoom factor.
        let switches = device.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat(truncating: $0) }
        var factors: [CGFloat] = []
        var labels: [String] = []
        var oneX = 0
        switch device.deviceType {
        case .builtInTripleCamera where switches.count >= 2:
            factors = [1, switches[0], switches[0] * 2, switches[1]]
            labels = [".5", "1", "2", String(format: "%.0f", switches[1] / switches[0])]
            oneX = 1
        case .builtInDualWideCamera where switches.count >= 1:
            factors = [1, switches[0], switches[0] * 2]
            labels = [".5", "1", "2"]
            oneX = 1
        case .builtInDualCamera where switches.count >= 1:
            factors = [1, switches[0]]
            labels = ["1", String(format: "%.0f", switches[0])]
        default:
            factors = [1, 2]
            labels = ["1", "2"]
        }
        zoomFactors = factors
        applyZoom(factors[oneX])
        DispatchQueue.main.async {
            self.zoomLabels = labels
            self.zoomIndex = oneX
        }
    }

    func selectZoom(_ index: Int) {
        zoomIndex = index
        sessionQueue.async {
            guard index < self.zoomFactors.count else { return }
            self.applyZoom(self.zoomFactors[index])
        }
    }

    private func applyZoom(_ factor: CGFloat) {
        guard let device else { return }
        do {
            try device.lockForConfiguration()
            device.videoZoomFactor = min(max(factor, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
            device.unlockForConfiguration()
        } catch {}
    }

    func focus(at devicePoint: CGPoint) {
        sessionQueue.async {
            guard let device = self.device, (try? device.lockForConfiguration()) != nil else { return }
            if device.isFocusPointOfInterestSupported {
                device.focusPointOfInterest = devicePoint
                device.focusMode = .autoFocus
            }
            if device.isExposurePointOfInterestSupported {
                device.exposurePointOfInterest = devicePoint
                device.exposureMode = .autoExpose
            }
            device.unlockForConfiguration()
        }
    }

    // MARK: Look selection
    func select(_ newLook: FilmLook) {
        look = newLook
        settings = newLook.defaults
    }

    func resetSettings() {
        settings = look.defaults
    }

    // MARK: Capture
    func capture() {
        guard !isCapturing, configured else { return }
        isCapturing = true
        let recipe = FilmRecipe(lookID: look.id, settings: settings)

        sessionQueue.async {
            let photoSettings: AVCapturePhotoSettings
            if self.photoOutput.availablePhotoCodecTypes.contains(.hevc) {
                photoSettings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
            } else {
                photoSettings = AVCapturePhotoSettings()
            }
            photoSettings.photoQualityPrioritization = .quality

            let processor = PhotoCaptureProcessor(
                recipe: recipe,
                context: self.processingContext,
                queue: self.processQueue
            ) { [weak self] result in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.inFlight[photoSettings.uniqueID] = nil
                    self.isCapturing = false
                    switch result {
                    case .success(let thumb):
                        self.lastThumbnail = thumb
                    case .failure(let error):
                        self.toast = error.localizedDescription
                    }
                }
            }
            DispatchQueue.main.sync { self.inFlight[photoSettings.uniqueID] = processor }
            self.photoOutput.capturePhoto(with: photoSettings, delegate: processor)
        }
    }
}

extension CameraModel: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let image = CIImage(cvPixelBuffer: buffer)
        lock.lock()
        _latestFrame = image
        lock.unlock()
    }
}
