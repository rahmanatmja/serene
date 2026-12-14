import AVFoundation
import CoreImage
import UIKit

enum CaptureMode: String { case photo, video }

final class CameraModel: NSObject, ObservableObject {
    private static func savedLook() -> FilmLook {
        FilmLook.find(UserDefaults.standard.string(forKey: "lookID") ?? FilmLook.defaultLook.id)
    }

    // MARK: UI state
    @Published var look: FilmLook = CameraModel.savedLook() {
        didSet {
            UserDefaults.standard.set(look.id, forKey: "lookID")
            updateRenderState()
        }
    }
    @Published var settings: FilmSettings = CameraModel.savedLook().defaults {
        didSet { updateRenderState() }
    }
    @Published private(set) var zoomLabels: [String] = []
    @Published private(set) var zoomIndex: Int = 0
    @Published private(set) var isCapturing = false
    @Published private(set) var lastThumbnail: UIImage?
    @Published private(set) var permission: AVAuthorizationStatus = .notDetermined
    @Published var toast: String?

    @Published private(set) var captureMode: CaptureMode = .photo
    @Published private(set) var isRecording = false
    @Published private(set) var recordingSeconds = 0
    @Published private(set) var proRAWSupported = false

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
    /// When on, each button uses the real lens (.5 ultra wide, 1 wide, 3 telephoto).
    @Published var nativeLensesOnly: Bool = UserDefaults.standard.bool(forKey: "nativeLensesOnly") {
        didSet {
            UserDefaults.standard.set(nativeLensesOnly, forKey: "nativeLensesOnly")
            sessionQueue.async { if self.configured { self.setupLenses() } }
        }
    }
    /// Capture Apple ProRAW (DNG) alongside the processed photo.
    @Published var proRAW: Bool = UserDefaults.standard.bool(forKey: "proRAW") {
        didSet {
            UserDefaults.standard.set(proRAW, forKey: "proRAW")
            sessionQueue.async { self.configureRAW() }
        }
    }

    // MARK: Capture
    let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "serene.session")
    private let videoQueue = DispatchQueue(label: "serene.video", qos: .userInteractive)
    private let processQueue = DispatchQueue(label: "serene.process", qos: .userInitiated)
    private let videoOutput = AVCaptureVideoDataOutput()
    private let photoOutput = AVCapturePhotoOutput()
    private let audioOutput = AVCaptureAudioDataOutput()
    private var audioInput: AVCaptureDeviceInput?
    private var device: AVCaptureDevice?
    private var currentInput: AVCaptureDeviceInput?
    private var inFlight: [Int64: PhotoCaptureProcessor] = [:]
    private var configured = false
    private var currentZoom: CGFloat = 1

    private struct Lens {
        let label: String
        let device: AVCaptureDevice
        let zoom: CGFloat
    }
    private var lenses: [Lens] = []

    // Recording state — touched only on videoQueue.
    private var wantsRecording = false
    private var recorder: FilmRecorder?
    private var recordFrame = 0
    private let videoContext = CIContext(options: [.cacheIntermediates: false])
    private var recordTimer: Timer?

    // MARK: Thread-safe hand-off to the preview renderer
    private let lock = NSLock()
    private var _latestFrame: CIImage?
    private var _renderLook: FilmLook = CameraModel.savedLook()
    private var _renderSettings: FilmSettings = CameraModel.savedLook().defaults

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
        if isRecording { stopRecording() }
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
        audioOutput.setSampleBufferDelegate(self, queue: videoQueue)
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
        fixRotation()
        applySwitchingBehavior(newDevice)
        configureRAW()
    }

    private func fixRotation() {
        for connection in [videoOutput.connection(with: .video), photoOutput.connection(with: .video)] {
            if let c = connection, c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 }
        }
    }

    private func configureRAW() {
        let supported = photoOutput.isAppleProRAWSupported
        photoOutput.isAppleProRAWEnabled = supported && proRAW
        DispatchQueue.main.async { self.proRAWSupported = supported }
    }

    /// Macro on/off for virtual (multi-lens) cameras.
    private func applySwitchingBehavior(_ d: AVCaptureDevice) {
        guard d.isVirtualDevice, d.primaryConstituentDeviceSwitchingBehavior != .unsupported else { return }
        do {
            try d.lockForConfiguration()
            if macroEnabled {
                d.setPrimaryConstituentDeviceSwitchingBehavior(.auto, restrictedSwitchingBehaviorConditions: [])
            } else {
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
        currentZoom = factor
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

    func toggleRAW() {
        guard proRAWSupported else { toast = "ProRAW tidak tersedia di lensa ini"; return }
        proRAW.toggle()
        toast = proRAW ? "ProRAW aktif" : "ProRAW mati"
    }

    // MARK: Photo / Video mode
    func setCaptureMode(_ mode: CaptureMode) {
        guard !isRecording, mode != captureMode else { return }
        captureMode = mode
        if mode == .video && AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                self.sessionQueue.async { self.applyCaptureMode(mode) }
            }
        } else {
            sessionQueue.async { self.applyCaptureMode(mode) }
        }
    }

    private func applyCaptureMode(_ mode: CaptureMode) {
        guard configured else { return }
        session.beginConfiguration()
        if mode == .video {
            if session.canSetSessionPreset(.hd1920x1080) { session.sessionPreset = .hd1920x1080 }
            if audioInput == nil, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
               let mic = AVCaptureDevice.default(for: .audio),
               let input = try? AVCaptureDeviceInput(device: mic), session.canAddInput(input) {
                session.addInput(input)
                audioInput = input
            }
            if !session.outputs.contains(audioOutput), session.canAddOutput(audioOutput) {
                session.addOutput(audioOutput)
            }
        } else {
            if let a = audioInput { session.removeInput(a); audioInput = nil }
            if session.outputs.contains(audioOutput) { session.removeOutput(audioOutput) }
            if session.canSetSessionPreset(.photo) { session.sessionPreset = .photo }
        }
        session.commitConfiguration()
        fixRotation()
        configureRAW()
        if let d = device { applySwitchingBehavior(d) }
        applyZoom(currentZoom)
    }

    func startRecording() {
        guard captureMode == .video, !isRecording, configured else { return }
        isRecording = true
        recordingSeconds = 0
        recordTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.recordingSeconds += 1
        }
        videoQueue.async {
            self.recordFrame = 0
            self.wantsRecording = true
        }
    }

    func stopRecording() {
        guard isRecording else { return }
        isRecording = false
        recordTimer?.invalidate()
        recordTimer = nil
        videoQueue.async {
            self.wantsRecording = false
            guard let rec = self.recorder else { return }
            self.recorder = nil
            rec.finish { url in
                guard let url else {
                    DispatchQueue.main.async { self.toast = "Rekaman gagal disimpan" }
                    return
                }
                PhotoLibrary.shared.saveVideo(url) { result in
                    DispatchQueue.main.async {
                        switch result {
                        case .success:
                            self.toast = "Video tersimpan di album Serene"
                            self.refreshThumbnail()
                        case .failure(let e):
                            self.toast = e.localizedDescription
                        }
                    }
                }
            }
        }
    }

    // MARK: Photo capture
    func capture() {
        guard !isCapturing, configured, captureMode == .photo else { return }
        isCapturing = true
        let recipe = FilmRecipe(lookID: look.id, settings: settings)
        let mode = saveMode
        let wantRAW = proRAW

        sessionQueue.async {
            var photoSettings: AVCapturePhotoSettings?
            let processedFormat: [String: Any]? = self.photoOutput.availablePhotoCodecTypes.contains(.hevc)
                ? [AVVideoCodecKey: AVVideoCodecType.hevc] : nil
            if wantRAW, self.photoOutput.isAppleProRAWEnabled,
               let rawType = self.photoOutput.availableRawPhotoPixelFormatTypes.first(where: {
                   AVCapturePhotoOutput.isAppleProRAWPixelFormat($0)
               }) {
                photoSettings = AVCapturePhotoSettings(rawPixelFormatType: rawType, processedFormat: processedFormat)
            }
            if photoSettings == nil {
                photoSettings = processedFormat.map { AVCapturePhotoSettings(format: $0) } ?? AVCapturePhotoSettings()
            }
            guard let photoSettings else { return }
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

extension CameraModel: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === audioOutput {
            recorder?.appendAudio(sampleBuffer)
            return
        }
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let image = CIImage(cvPixelBuffer: buffer)
        lock.lock()
        _latestFrame = image
        lock.unlock()

        guard wantsRecording else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if recorder == nil {
            let w = Int(image.extent.width) & ~1
            let h = Int(image.extent.height) & ~1
            let audio = audioInput != nil
                ? audioOutput.recommendedAudioSettingsForAssetWriter(writingTo: .mov) as? [String: Any]
                : nil
            recorder = FilmRecorder(width: w, height: h, audioSettings: audio, context: videoContext)
            if recorder == nil {
                wantsRecording = false
                DispatchQueue.main.async {
                    self.toast = "Tidak bisa mulai merekam"
                    self.stopRecording()
                }
                return
            }
        }
        recordFrame &+= 1
        let (look, settings) = renderState
        let origin = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
        let filtered = FilmPipeline.apply(origin, look: look, settings: settings,
                                          grainSeed: CGFloat(recordFrame % 211) * 37)
        recorder?.appendVideo(filtered, at: time)
    }
}
