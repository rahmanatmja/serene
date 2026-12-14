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
    @Published private(set) var zoomIndex: Int = 0
    @Published private(set) var isCapturing = false
    @Published private(set) var lastThumbnail: UIImage?
    @Published private(set) var permission: AVAuthorizationStatus = .notDetermined
    @Published var toast: String?

    // MARK: Preferences (persisted)
    @Published var saveMode: SaveMode =
        SaveMode(rawValue: UserDefaults.standard.string(forKey: "saveMode") ?? "") ?? .bake {
        didSet { UserDefaults.standard.set(saveMode.rawValue, forKey: "saveMode") }
    }
    /// When off, the camera never jumps to the ultra-wide for close-up (macro) shots.
    @Published var macroEnabled: Bool = (UserDefaults.standard.object(forKey: "macroEnabled") as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(macroEnabled, forKey: "macroEnabled")
            sessionQueue.async { if let d = self.device { self.applySwitchingBehavior(d) } }
        }
    }
    /// When on, each button uses the real lens (.5 ultra wide, 1 wide, 3 telephoto) —
    /// no cropped 2x, and 3x never falls back to a digital crop of the wide in low light.
    @Published var nativeLensesOnly: Bool = UserDefaults.standard.bool(forKey: "nativeLensesOnly") {
        didSet {
            UserDefaults.standard.set(nativeLensesOnly, forKey: "nativeLensesOnly")
            sessionQueue.async { if self.configured { self.setupLenses() } }
        }
    }

    // MARK: Capture
    let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "serene.session")
    private let videoQueue = DispatchQueue(label: "serene.video", qos: .userInteractive)
    private let processQueue = DispatchQueue(label: "serene.process", qos: .userInitiated)
    private let videoOutput = AVCaptureVideoDataOutput()
    private let photoOutput = AVCapturePhotoOutput()
    private var device: AVCaptureDevice?
    private var currentInput: AVCaptureDeviceInput?
    private var inFlight: [Int64: PhotoCaptureProcessor] = [:]
    private var configured = false

    private struct Lens {
        let label: String
        let device: AVCaptureDevice
        let zoom: CGFloat
    }
    private var lenses: [Lens] = []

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
        refreshThumbnail()
    }

    func stop() {
        sessionQueue.async {
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    func refreshThumbnail() {
        PhotoLibrary.shared.latestThumbnail { img in
            DispatchQueue.main.async { self.lastThumbnail = img }
        }
    }

    private func configureAndRun() {
        sessionQueue.async {
            if !self.configured {
                self.setupOutputs()
                self.setupLenses()
            }
            if self.configured && !self.session.isRunning { self.session.startRunning() }
        }
    }

    private func setupOutputs() {
        session.beginConfiguration()
        session.sessionPreset = .photo
        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
        if session.canAddOutput(videoOutput) { session.addOutput(videoOutput) }
        if session.canAddOutput(photoOutput) {
            session.addOutput(photoOutput)
            photoOutput.maxPhotoQualityPrioritization = .quality
        }
        session.commitConfiguration()
    }

    /// Builds the lens buttons and attaches the 1x camera. Runs on sessionQueue.
    private func setupLenses() {
        var newLenses: [Lens] = []
        var oneX = 0

        if nativeLensesOnly {
            let physical: [(AVCaptureDevice.DeviceType, String)] = [
                (.builtInUltraWideCamera, ".5"),
                (.builtInWideAngleCamera, "1"),
                (.builtInTelephotoCamera, "3"),
            ]
            for (type, label) in physical {
                if let d = AVCaptureDevice.default(type, for: .video, position: .back) {
                    newLenses.append(Lens(label: label, device: d, zoom: 1))
                }
            }
            oneX = newLenses.firstIndex { $0.label == "1" } ?? 0
        } else {
            let discovery = AVCaptureDevice.DiscoverySession(
                deviceTypes: [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera],
                mediaType: .video, position: .back)
            if let d = discovery.devices.first {
                let sw = d.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat(truncating: $0) }
                switch d.deviceType {
                case .builtInTripleCamera where sw.count >= 2:
                    let teleX = String(format: "%.0f", sw[1] / sw[0])
                    newLenses = [Lens(label: ".5", device: d, zoom: 1),
                                 Lens(label: "1", device: d, zoom: sw[0]),
                                 Lens(label: "2", device: d, zoom: sw[0] * 2),
                                 Lens(label: teleX, device: d, zoom: sw[1])]
                    oneX = 1
                case .builtInDualWideCamera where sw.count >= 1:
                    newLenses = [Lens(label: ".5", device: d, zoom: 1),
                                 Lens(label: "1", device: d, zoom: sw[0]),
                                 Lens(label: "2", device: d, zoom: sw[0] * 2)]
                    oneX = 1
                case .builtInDualCamera where sw.count >= 1:
                    newLenses = [Lens(label: "1", device: d, zoom: 1),
                                 Lens(label: String(format: "%.0f", sw[0]), device: d, zoom: sw[0])]
                default:
                    newLenses = [Lens(label: "1", device: d, zoom: 1),
                                 Lens(label: "2", device: d, zoom: 2)]
                }
            }
        }

        guard !newLenses.isEmpty else {
            DispatchQueue.main.async { self.toast = "Kamera tidak tersedia" }
            return
        }
        lenses = newLenses
        let start = newLenses[oneX]
        session.beginConfiguration()
        attach(start.device)
        session.commitConfiguration()
        applyZoom(start.zoom)
        configured = currentInput != nil

        let labels = newLenses.map(\.label)
        DispatchQueue.main.async {
            self.zoomLabels = labels
            self.zoomIndex = oneX
        }
    }

    /// Swaps the active camera input. Call inside begin/commitConfiguration.
    private func attach(_ newDevice: AVCaptureDevice) {
        if let currentInput, currentInput.device.uniqueID == newDevice.uniqueID { return }
        if let currentInput { session.removeInput(currentInput) }
        guard let input = try? AVCaptureDeviceInput(device: newDevice), session.canAddInput(input) else {
            if let old = currentInput, session.canAddInput(old) { session.addInput(old) }
            return
        }
        session.addInput(input)
        currentInput = input
        device = newDevice
        for connection in [videoOutput.connection(with: .video), photoOutput.connection(with: .video)] {
            if let c = connection, c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 }
        }
        applySwitchingBehavior(newDevice)
    }

    /// Macro on/off for virtual (multi-lens) cameras.
    private func applySwitchingBehavior(_ d: AVCaptureDevice) {
        guard d.isVirtualDevice, d.primaryConstituentDeviceSwitchingBehavior != .unsupported else { return }
        do {
            try d.lockForConfiguration()
            if macroEnabled {
                d.setPrimaryConstituentDeviceSwitchingBehavior(.auto, restrictedSwitchingBehaviorConditions: [])
            } else {
                // Only change lens when the user changes zoom — never for focus distance (macro) or light.
                d.setPrimaryConstituentDeviceSwitchingBehavior(.restricted, restrictedSwitchingBehaviorConditions: [.videoZoomChanged])
            }
            d.unlockForConfiguration()
        } catch {}
    }

    func selectZoom(_ index: Int) {
        guard index < zoomLabels.count else { return }
        zoomIndex = index
        sessionQueue.async {
            guard index < self.lenses.count else { return }
            let lens = self.lenses[index]
            if lens.device.uniqueID != self.device?.uniqueID {
                self.session.beginConfiguration()
                self.attach(lens.device)
                self.session.commitConfiguration()
            }
            self.applyZoom(lens.zoom)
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

    func toggleSaveMode() {
        saveMode = saveMode == .bake ? .editable : .bake
        toast = saveMode == .bake ? "Bake: filter langsung jadi, asli tidak disimpan"
                                  : "Editable: foto asli disimpan, filter bisa diganti"
    }

    // MARK: Capture
    func capture() {
        guard !isCapturing, configured else { return }
        isCapturing = true
        let recipe = FilmRecipe(lookID: look.id, settings: settings)
        let mode = saveMode

        sessionQueue.async {
            let photoSettings: AVCapturePhotoSettings
            if self.photoOutput.availablePhotoCodecTypes.contains(.hevc) {
                photoSettings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
            } else {
                photoSettings = AVCapturePhotoSettings()
            }
            photoSettings.photoQualityPrioritization = .quality
            let uid = photoSettings.uniqueID

            let processor = PhotoCaptureProcessor(
                recipe: recipe, mode: mode,
                context: self.processingContext,
                queue: self.processQueue
            ) { [weak self] result in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.inFlight[uid] = nil
                    self.isCapturing = false
                    switch result {
                    case .success(let thumb): self.lastThumbnail = thumb
                    case .failure(let error): self.toast = error.localizedDescription
                    }
                }
            }
            DispatchQueue.main.sync { self.inFlight[uid] = processor }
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
