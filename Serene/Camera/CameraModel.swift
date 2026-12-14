import AVFoundation
import CoreImage
import UIKit

enum CaptureMode: String { case photo, video }

enum ZoomStyle: String, CaseIterable, Identifiable {
    case frame, full
    var id: String { rawValue }
}

enum AspectRatio: String, CaseIterable, Identifiable {
    case r3x4 = "3:4", r2x3 = "2:3", r9x16 = "9:16", r1x1 = "1:1"
    var id: String { rawValue }
    /// width / height in portrait.
    var value: Double {
        switch self {
        case .r3x4: return 3.0 / 4.0
        case .r2x3: return 2.0 / 3.0
        case .r9x16: return 9.0 / 16.0
        case .r1x1: return 1.0
        }
    }
    var next: AspectRatio {
        let all = AspectRatio.allCases
        return all[(all.firstIndex(of: self)! + 1) % all.count]
    }
}

final class CameraModel: NSObject, ObservableObject {
    private static let defaults = UserDefaults.standard

    private static func savedLook() -> FilmLook {
        FilmLook.find(UserDefaults.standard.string(forKey: "lookID") ?? FilmLook.defaultLook.id)
    }

    // MARK: Look state
    @Published var look: FilmLook = CameraModel.savedLook() {
        didSet {
            CameraModel.defaults.set(look.id, forKey: "lookID")
            updateRenderState()
        }
    }
    @Published var settings: FilmSettings = CameraModel.savedLook().defaults {
        didSet { updateRenderState() }
    }
    @Published private(set) var activePresetID: String?

    // MARK: UI state
    /// Total zoom relative to the 1x camera (0.5 … 15).
    @Published private(set) var zoomDisplay: CGFloat = 1
    /// Digital crop shown as a frame in the viewfinder (Frame zoom style, photo mode).
    @Published private(set) var cropFactor: CGFloat = 1
    @Published private(set) var isZooming = false
    @Published private(set) var isCapturing = false
    @Published private(set) var lastThumbnail: UIImage?
    @Published private(set) var permission: AVAuthorizationStatus = .notDetermined
    @Published var toast: String?
    @Published private(set) var captureMode: CaptureMode = .photo
    @Published private(set) var isRecording = false
    @Published private(set) var recordingSeconds = 0
    @Published private(set) var proRAWSupported = false
    @Published private(set) var flashSupported = false
    @Published private(set) var aeafLocked = false
    @Published private(set) var exposureBias: Float = 0
    @Published private(set) var countdown: Int = 0

    // MARK: Preferences (persisted)
    @Published var saveMode: SaveMode = SaveMode(rawValue: UserDefaults.standard.string(forKey: "saveMode") ?? "") ?? .bake {
        didSet { CameraModel.defaults.set(saveMode.rawValue, forKey: "saveMode") }
    }
    @Published var macroEnabled: Bool = (UserDefaults.standard.object(forKey: "macroEnabled") as? Bool) ?? true {
        didSet {
            CameraModel.defaults.set(macroEnabled, forKey: "macroEnabled")
            sessionQueue.async { if let d = self.device { self.applySwitchingBehavior(d) } }
        }
    }
    @Published var nativeLensesOnly: Bool = UserDefaults.standard.bool(forKey: "nativeLensesOnly") {
        didSet {
            CameraModel.defaults.set(nativeLensesOnly, forKey: "nativeLensesOnly")
            sessionQueue.async { if self.configured { self.setupLenses() } }
        }
    }
    @Published var proRAW: Bool = UserDefaults.standard.bool(forKey: "proRAW") {
        didSet {
            CameraModel.defaults.set(proRAW, forKey: "proRAW")
            sessionQueue.async { self.configureRAW() }
        }
    }
    @Published var ratio: AspectRatio = AspectRatio(rawValue: UserDefaults.standard.string(forKey: "ratio") ?? "") ?? .r3x4 {
        didSet { CameraModel.defaults.set(ratio.rawValue, forKey: "ratio") }
    }
    @Published var flashMode: AVCaptureDevice.FlashMode =
        AVCaptureDevice.FlashMode(rawValue: UserDefaults.standard.integer(forKey: "flashMode")) ?? .off {
        didSet { CameraModel.defaults.set(flashMode.rawValue, forKey: "flashMode") }
    }
    @Published var timerSeconds: Int = UserDefaults.standard.integer(forKey: "timerSeconds") {
        didSet { CameraModel.defaults.set(timerSeconds, forKey: "timerSeconds") }
    }
    @Published var dateStamp: Bool = UserDefaults.standard.bool(forKey: "dateStamp") {
        didSet { CameraModel.defaults.set(dateStamp, forKey: "dateStamp") }
    }
    @Published var video4K: Bool = UserDefaults.standard.bool(forKey: "video4K") {
        didSet {
            CameraModel.defaults.set(video4K, forKey: "video4K")
            reapplyVideoConfig()
        }
    }
    @Published var videoFPS: Int = (UserDefaults.standard.object(forKey: "videoFPS") as? Int) ?? 30 {
        didSet {
            CameraModel.defaults.set(videoFPS, forKey: "videoFPS")
            reapplyVideoConfig()
        }
    }
    @Published var stabilization: Bool = (UserDefaults.standard.object(forKey: "stabilization") as? Bool) ?? true {
        didSet {
            CameraModel.defaults.set(stabilization, forKey: "stabilization")
            reapplyVideoConfig()
        }
    }
    @Published private(set) var position: AVCaptureDevice.Position = .back
    /// Digital zoom: Frame (preview stays wide, a frame marks the crop) or Full (preview zooms in).
    @Published var zoomStyle: ZoomStyle = ZoomStyle(rawValue: UserDefaults.standard.string(forKey: "zoomStyle") ?? "") ?? .frame {
        didSet {
            CameraModel.defaults.set(zoomStyle.rawValue, forKey: "zoomStyle")
            sessionQueue.async { self.applyTotalZoom(self.totalZoom) }
        }
    }

    /// Viewfinder layout: rounded card (default) or edge-to-edge full screen.
    /// In full screen the photo is exactly what fills the screen.
    @Published var fullLayout: Bool = UserDefaults.standard.bool(forKey: "fullLayout") {
        didSet { CameraModel.defaults.set(fullLayout, forKey: "fullLayout") }
    }
    /// Width / height of the screen, set by the view (used for full-screen photos).
    var screenAspect: Double = 9.0 / 19.5

    /// Photo shape (width / height) for the current layout.
    var photoAspect: Double { fullLayout ? screenAspect : ratio.value }

    /// Focal length (35mm equivalent) for the current zoom, e.g. 24, 35, 77.
    var focalLength: Int {
        position == .front ? 23 : Int((24 * zoomDisplay).rounded())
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
    private var biasStart: Float = 0
    private var countdownTimer: Timer?

    /// An optical camera position the zoom can rest on (real lens, no crop).
    private struct Stop {
        let mult: CGFloat            // relative to 1x
        let device: AVCaptureDevice
        let factor: CGFloat          // device videoZoomFactor for this lens
    }
    private var stops: [Stop] = []
    /// Device zoom factor of the 1x lens on a virtual multi-camera (1 otherwise).
    private var oneXFactor: CGFloat = 1
    private var totalZoom: CGFloat = 1
    private var pinchStartZoom: CGFloat = 1
    private var pinching = false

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
        cancelCountdown()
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

    /// Finds the optical stops (lenses) and attaches the 1x camera. Runs on sessionQueue.
    private func setupLenses() {
        var newStops: [Stop] = []
        var virtualOneX: CGFloat = 1

        if position == .front {
            if let d = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) {
                newStops = [Stop(mult: 1, device: d, factor: 1)]
            }
        } else if nativeLensesOnly {
            let physical: [(AVCaptureDevice.DeviceType, CGFloat)] = [
                (.builtInUltraWideCamera, 0.5), (.builtInWideAngleCamera, 1), (.builtInTelephotoCamera, 3),
            ]
            for (type, mult) in physical {
                if let d = AVCaptureDevice.default(type, for: .video, position: .back) {
                    newStops.append(Stop(mult: mult, device: d, factor: 1))
                }
            }
        } else {
            let discovery = AVCaptureDevice.DiscoverySession(
                deviceTypes: [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera],
                mediaType: .video, position: .back)
            if let d = discovery.devices.first {
                let sw = d.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat(truncating: $0) }
                switch d.deviceType {
                case .builtInTripleCamera where sw.count >= 2:
                    newStops = [Stop(mult: 0.5, device: d, factor: 1),
                                Stop(mult: 1, device: d, factor: sw[0]),
                                Stop(mult: (sw[1] / sw[0]).rounded(), device: d, factor: sw[1])]
                    virtualOneX = sw[0]
                case .builtInDualWideCamera where sw.count >= 1:
                    newStops = [Stop(mult: 0.5, device: d, factor: 1), Stop(mult: 1, device: d, factor: sw[0])]
                    virtualOneX = sw[0]
                case .builtInDualCamera where sw.count >= 1:
                    newStops = [Stop(mult: 1, device: d, factor: 1), Stop(mult: sw[0], device: d, factor: sw[0])]
                default:
                    newStops = [Stop(mult: 1, device: d, factor: 1)]
                }
            }
        }

        guard let one = newStops.first(where: { $0.mult == 1 }) ?? newStops.first else {
            DispatchQueue.main.async { self.toast = L("Camera not available") }
            return
        }
        stops = newStops
        oneXFactor = virtualOneX
        session.beginConfiguration()
        attach(one.device)
        session.commitConfiguration()
        configured = currentInput != nil
        if captureMode == .video { applyCaptureMode(.video) }
        applyTotalZoom(1)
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
        fixConnections()
        applySwitchingBehavior(newDevice)
        configureRAW()
        let flash = newDevice.hasFlash
        DispatchQueue.main.async {
            self.flashSupported = flash
            self.aeafLocked = false
            self.exposureBias = 0
        }
    }

    private func fixConnections() {
        let mirror = position == .front
        for connection in [videoOutput.connection(with: .video), photoOutput.connection(with: .video)] {
            guard let c = connection else { continue }
            if c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 }
            if c.isVideoMirroringSupported {
                c.automaticallyAdjustsVideoMirroring = false
                c.isVideoMirrored = mirror
            }
        }
        if let c = videoOutput.connection(with: .video), c.isVideoStabilizationSupported {
            c.preferredVideoStabilizationMode = (captureMode == .video && stabilization) ? .standard : .off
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

    // MARK: Front / back
    func flipCamera() {
        guard !isRecording else { return }
        position = position == .back ? .front : .back
        sessionQueue.async { if self.configured { self.setupLenses() } }
    }

    // MARK: Zoom
    /// Zoom presets for the focal-length pill: the lenses plus a 2x crop.
    private var presets: [CGFloat] {
        var p = stops.map(\.mult)
        if position == .back, p.contains(1), !p.contains(2) { p.append(2) }
        return p.sorted()
    }

    /// Tap on the focal pill: next lens / preset.
    func nextZoomPreset() {
        sessionQueue.async {
            let list = self.presets
            guard !list.isEmpty else { return }
            let next = list.first { $0 > self.totalZoom + 0.05 } ?? list[0]
            self.applyTotalZoom(next)
        }
    }

    /// Pinch: continuous zoom up to the maximum.
    func pinch(scale: CGFloat, began: Bool) {
        sessionQueue.async {
            if began { self.pinchStartZoom = self.totalZoom; self.pinching = true }
            self.applyTotalZoom(self.pinchStartZoom * scale)
            DispatchQueue.main.async { self.isZooming = true }
        }
    }

    func pinchEnded() {
        sessionQueue.async {
            self.pinching = false
            DispatchQueue.main.async {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { self.isZooming = false }
            }
        }
    }

    private var maxTotalZoom: CGFloat {
        guard let device else { return 1 }
        if device.isVirtualDevice { return min(device.maxAvailableVideoZoomFactor / oneXFactor, 15) }
        return 15
    }

    /// Applies a total zoom (relative to 1x). Runs on sessionQueue.
    /// Frame style (photo): the device rests on the nearest lens at or below the zoom,
    /// and the rest becomes a crop shown as a frame. Full style / video: the device zooms.
    private func applyTotalZoom(_ requested: CGFloat) {
        guard !stops.isEmpty else { return }
        let minZ = stops.first!.mult
        var z = min(max(requested, minZ), maxTotalZoom)
        let frameStyle = zoomStyle == .frame && captureMode == .photo

        // Which lens: native lenses don't switch while pinching (switching swaps cameras).
        var stop = stops.last(where: { $0.mult <= z + 0.001 }) ?? stops[0]
        if nativeLensesOnly && pinching, let cur = stops.first(where: { $0.device.uniqueID == device?.uniqueID }) {
            stop = cur
            z = max(z, cur.mult)
        }
        if stop.device.uniqueID != device?.uniqueID {
            session.beginConfiguration()
            attach(stop.device)
            session.commitConfiguration()
        }
        guard let device else { return }

        var deviceZoom: CGFloat
        var crop: CGFloat = 1
        if frameStyle {
            deviceZoom = stop.factor
            crop = z / stop.mult
        } else if device.isVirtualDevice {
            deviceZoom = z * oneXFactor
        } else {
            deviceZoom = z / stop.mult
        }
        deviceZoom = min(max(deviceZoom, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
        do {
            try device.lockForConfiguration()
            device.videoZoomFactor = deviceZoom
            device.unlockForConfiguration()
        } catch {}
        totalZoom = z
        DispatchQueue.main.async {
            self.zoomDisplay = z
            self.cropFactor = crop
        }
    }

    // MARK: Focus / exposure
    /// Tap: focus + expose at a point (continuous), resets lock and bias.
    func focus(at devicePoint: CGPoint) {
        sessionQueue.async {
            guard let device = self.device, (try? device.lockForConfiguration()) != nil else { return }
            if device.isFocusPointOfInterestSupported {
                device.focusPointOfInterest = devicePoint
                if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
            }
            if device.isExposurePointOfInterestSupported {
                device.exposurePointOfInterest = devicePoint
                if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
            }
            device.setExposureTargetBias(0, completionHandler: nil)
            device.unlockForConfiguration()
            DispatchQueue.main.async {
                self.aeafLocked = false
                self.exposureBias = 0
            }
        }
    }

    /// Long press: focus + expose at a point, then lock both.
    func lockFocusExposure(at devicePoint: CGPoint) {
        sessionQueue.async {
            guard let device = self.device, (try? device.lockForConfiguration()) != nil else { return }
            if device.isFocusPointOfInterestSupported {
                device.focusPointOfInterest = devicePoint
                if device.isFocusModeSupported(.autoFocus) { device.focusMode = .autoFocus }
            }
            if device.isExposurePointOfInterestSupported {
                device.exposurePointOfInterest = devicePoint
                if device.isExposureModeSupported(.autoExpose) { device.exposureMode = .autoExpose }
            }
            device.unlockForConfiguration()
        }
        sessionQueue.asyncAfter(deadline: .now() + 0.7) {
            guard let device = self.device, (try? device.lockForConfiguration()) != nil else { return }
            if device.isFocusModeSupported(.locked) { device.focusMode = .locked }
            if device.isExposureModeSupported(.locked) { device.exposureMode = .locked }
            device.unlockForConfiguration()
            DispatchQueue.main.async { self.aeafLocked = true }
        }
    }

    /// Vertical drag: exposure compensation (up = brighter).
    func dragExposure(deltaY: CGFloat, began: Bool) {
        if began { biasStart = exposureBias }
        let target = biasStart - Float(deltaY / 150)
        sessionQueue.async {
            guard let device = self.device, (try? device.lockForConfiguration()) != nil else { return }
            let b = min(max(target, max(device.minExposureTargetBias, -3)), min(device.maxExposureTargetBias, 3))
            device.setExposureTargetBias(b, completionHandler: nil)
            device.unlockForConfiguration()
            DispatchQueue.main.async { self.exposureBias = b }
        }
    }

    func resetExposure() {
        sessionQueue.async {
            guard let device = self.device, (try? device.lockForConfiguration()) != nil else { return }
            device.setExposureTargetBias(0, completionHandler: nil)
            device.unlockForConfiguration()
            DispatchQueue.main.async { self.exposureBias = 0 }
        }
    }

    // MARK: Look selection
    func select(_ newLook: FilmLook) {
        look = newLook
        settings = newLook.defaults
        activePresetID = nil
    }

    func apply(_ preset: UserPreset) {
        look = FilmLook.find(preset.lookID)
        settings = preset.settings
        activePresetID = preset.id
    }

    func resetSettings() {
        settings = look.defaults
    }

    func toggleSaveMode() {
        saveMode = saveMode == .bake ? .editable : .bake
        toast = saveMode == .bake ? L("Bake: look baked in, original not kept")
                                  : L("Editable: original kept, look can be changed later")
    }

    func toggleRAW() {
        guard proRAWSupported else { toast = L("ProRAW is not available on this lens"); return }
        proRAW.toggle()
        toast = proRAW ? L("ProRAW on") : L("ProRAW off")
    }

    func cycleFlash() {
        switch flashMode {
        case .off: flashMode = .auto
        case .auto: flashMode = .on
        default: flashMode = .off
        }
    }

    func cycleTimer() {
        timerSeconds = timerSeconds == 0 ? 3 : (timerSeconds == 3 ? 10 : 0)
    }

    // MARK: Photo / Video mode
    func setCaptureMode(_ mode: CaptureMode) {
        guard !isRecording, mode != captureMode else { return }
        captureMode = mode
        cancelCountdown()
        if mode == .video && AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                self.sessionQueue.async { self.applyCaptureMode(mode) }
            }
        } else {
            sessionQueue.async { self.applyCaptureMode(mode) }
        }
    }

    private func reapplyVideoConfig() {
        sessionQueue.async {
            if self.captureMode == .video && !self.wantsRecordingSnapshot() { self.applyCaptureMode(.video) }
        }
    }

    private func wantsRecordingSnapshot() -> Bool {
        var r = false
        videoQueue.sync { r = self.wantsRecording }
        return r
    }

    private func applyCaptureMode(_ mode: CaptureMode) {
        guard configured else { return }
        session.beginConfiguration()
        if mode == .video {
            if video4K && session.canSetSessionPreset(.hd4K3840x2160) {
                session.sessionPreset = .hd4K3840x2160
            } else if session.canSetSessionPreset(.hd1920x1080) {
                session.sessionPreset = .hd1920x1080
            }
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
        fixConnections()
        configureRAW()
        if let d = device {
            applySwitchingBehavior(d)
            applyFrameRate(d, video: mode == .video)
        }
        applyTotalZoom(totalZoom)
    }

    private func applyFrameRate(_ d: AVCaptureDevice, video: Bool) {
        guard (try? d.lockForConfiguration()) != nil else { return }
        if video {
            let fps = Double(videoFPS)
            let ok = d.activeFormat.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= fps && fps <= $0.maxFrameRate }
            if ok {
                let t = CMTime(value: 1, timescale: CMTimeScale(videoFPS))
                d.activeVideoMinFrameDuration = t
                d.activeVideoMaxFrameDuration = t
            }
        } else {
            d.activeVideoMinFrameDuration = .invalid
            d.activeVideoMaxFrameDuration = .invalid
        }
        d.unlockForConfiguration()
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
                    DispatchQueue.main.async { self.toast = L("Recording could not be saved") }
                    return
                }
                PhotoLibrary.shared.saveVideo(url) { result in
                    DispatchQueue.main.async {
                        switch result {
                        case .success:
                            self.toast = L("Video saved to the Serene album")
                            self.refreshThumbnail()
                        case .failure(let e):
                            self.toast = e.localizedDescription
                        }
                    }
                }
            }
        }
    }

    // MARK: Shutter
    func shutter() {
        if captureMode == .video {
            if isRecording { stopRecording() } else { startRecording() }
            return
        }
        if countdown > 0 { cancelCountdown(); return }
        if timerSeconds > 0 {
            countdown = timerSeconds
            countdownTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] t in
                guard let self else { t.invalidate(); return }
                self.countdown -= 1
                if self.countdown <= 0 {
                    t.invalidate()
                    self.countdownTimer = nil
                    self.capture()
                }
            }
        } else {
            capture()
        }
    }

    func cancelCountdown() {
        countdownTimer?.invalidate()
        countdownTimer = nil
        countdown = 0
    }

    private func capture() {
        guard !isCapturing, configured, captureMode == .photo else { return }
        isCapturing = true
        let recipe = FilmRecipe(lookID: look.id, settings: settings,
                                stamp: dateStamp ? DateStamp.text() : nil,
                                aspect: fullLayout ? screenAspect : (ratio == .r3x4 ? nil : ratio.value),
                                zoom: cropFactor > 1.01 ? Double(cropFactor) : nil)
        let mode = saveMode
        let wantRAW = proRAW && position == .back
        let flash = flashMode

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
            if self.photoOutput.supportedFlashModes.contains(flash) { photoSettings.flashMode = flash }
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
                    self.toast = L("Could not start recording")
                    self.stopRecording()
                }
                return
            }
        }
        recordFrame &+= 1
        let (look, settings) = renderState
        let origin = RecipeRenderer.normalized(image)
        let filtered = FilmPipeline.apply(origin, look: look, settings: settings,
                                          grainSeed: CGFloat(recordFrame % 211) * 37)
        recorder?.appendVideo(filtered, at: time)
    }
}
