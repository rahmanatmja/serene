import AVFoundation
import CoreMotion
import SwiftUI
import Photos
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
        if let roll = RollStore.shared.active { return FilmLook.find(roll.lookID) }
        return FilmLook.find(UserDefaults.standard.string(forKey: "lookID") ?? FilmLook.defaultLook.id)
    }

    // MARK: Look state
    @Published var look: FilmLook = CameraModel.savedLook() {
        didSet {
            CameraModel.defaults.set(look.id, forKey: "lookID")
            updateRenderState()
        }
    }
    @Published var settings: FilmSettings = CameraModel.remembered(for: CameraModel.savedLook()) {
        didSet {
            updateRenderState()
            if rememberAdjust { CameraModel.remember(settings, for: look.id) }
        }
    }
    /// Keep the Adjust sliders per look between launches.
    @Published var rememberAdjust: Bool = (UserDefaults.standard.object(forKey: "rememberAdjust") as? Bool) ?? true {
        didSet { CameraModel.defaults.set(rememberAdjust, forKey: "rememberAdjust") }
    }

    private static func adjustStore() -> [String: FilmSettings] {
        guard let d = UserDefaults.standard.data(forKey: "adjustByLook"),
              let m = try? JSONDecoder().decode([String: FilmSettings].self, from: d) else { return [:] }
        return m
    }

    static func remembered(for look: FilmLook) -> FilmSettings {
        let on = (UserDefaults.standard.object(forKey: "rememberAdjust") as? Bool) ?? true
        return on ? (adjustStore()[look.id] ?? look.defaults) : look.defaults
    }

    private static func remember(_ s: FilmSettings, for id: String) {
        var m = adjustStore()
        m[id] = s
        if let d = try? JSONEncoder().encode(m) { UserDefaults.standard.set(d, forKey: "adjustByLook") }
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
    @Published private(set) var burstCount = 0
    /// Shots per shutter tap: 0 = single, 3 / 5 / 10 = burst.
    @Published var burstShots: Int = UserDefaults.standard.integer(forKey: "burstShots") {
        didSet { CameraModel.defaults.set(burstShots, forKey: "burstShots") }
    }
    @Published var livePhoto: Bool = UserDefaults.standard.bool(forKey: "livePhoto") {
        didSet {
            CameraModel.defaults.set(livePhoto, forKey: "livePhoto")
            sessionQueue.async { self.configureLive() }
        }
    }
    @Published private(set) var livePhotoSupported = false
    /// Dual: back and front camera together, both live in the viewfinder.
    /// Phones that can't run both at once take the back photo first, then the front one.
    @Published var dualMode = false {
        didSet {
            guard dualMode != oldValue else { return }
            dualBackData = nil
            dualHold = nil
            freezeDual(nil)
            if dualMode {
                if nightMode { nightMode = false }
                if doubleExposure { doubleExposure = false }
            }
            let on = dualMode
            sessionQueue.async {
                self.dualRetried = false
                if on { self.enterDual() } else { self.exitDual() }
            }
        }
    }
    /// Both cameras are running right now.
    @Published private(set) var dualLive = false
    /// Dual: the front camera is the big picture and the back one the small picture.
    @Published private(set) var dualSwapped = false
    /// The big picture in the viewfinder comes from the front camera.
    var mainIsFront: Bool { dualLive ? dualSwapped : position == .front }
    private var dualBackData: Data?
    /// Dual: take the two photos one after the other (two presses) instead of at the same moment.
    @Published var dualStep = UserDefaults.standard.bool(forKey: "dualStep") {
        didSet {
            UserDefaults.standard.set(dualStep, forKey: "dualStep")
            if dualHolding { retakeDual() }
        }
    }
    /// Dual: show both cameras in the viewfinder, or only the big picture.
    @Published var dualShowBoth = (UserDefaults.standard.object(forKey: "dualShowBoth") as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(dualShowBoth, forKey: "dualShowBoth")
            lock.lock(); _dualBoth = dualShowBoth; lock.unlock()
        }
    }
    /// One by one: the first photo is taken and frozen in the viewfinder, the second is next.
    @Published private(set) var dualHolding = false
    private struct DualHold {
        let recipe: FilmRecipe
        let angle: CGFloat
        let swapped: Bool
        var data: Data?
    }
    private var dualHold: DualHold?      // main thread

    private func freezeDual(_ image: CIImage?) {
        lock.lock(); _frozen = image; lock.unlock()
        dualHolding = image != nil
    }

    /// Throws the first photo away and starts again.
    func retakeDual() {
        guard dualHolding else { return }
        dualHold = nil
        freezeDual(nil)
        isCapturing = false
        if !dualLive { finishDual() }
    }
    /// Night mode: several frames merged into one cleaner photo.
    @Published var nightMode = false {
        didSet { if nightMode && dualMode { dualMode = false } }
    }
    @Published private(set) var nightProgress: Int = 0   // frames left while capturing (0 = idle)
    /// Portrait mode: depth / person matte saved with the photo, background blurred.
    @Published var portraitMode: Bool = UserDefaults.standard.bool(forKey: "portraitMode") {
        didSet {
            CameraModel.defaults.set(portraitMode, forKey: "portraitMode")
            sessionQueue.async { self.configureDepth(); self.configurePhotoDimensions() }
        }
    }
    @Published private(set) var depthSupported = false
    /// Front camera: save photos/videos mirrored (as seen in the preview) or as others see you.
    @Published var mirrorFront: Bool = (UserDefaults.standard.object(forKey: "mirrorFront") as? Bool) ?? true {
        didSet {
            CameraModel.defaults.set(mirrorFront, forKey: "mirrorFront")
            sessionQueue.async { self.fixConnections() }
        }
    }
    /// Border for new photos (FilmBorder raw value) and whether to print look · date on it.
    @Published var border: String? = UserDefaults.standard.string(forKey: "border") {
        didSet { CameraModel.defaults.set(border, forKey: "border") }
    }
    /// Your own text on the border (replaces "look · date" when set).
    @Published var borderCustomText: String = UserDefaults.standard.string(forKey: "borderCustomText") ?? "" {
        didSet { CameraModel.defaults.set(borderCustomText, forKey: "borderCustomText") }
    }
    var borderCaption: String {
        if border == FilmBorder.info.rawValue {
            let specs = InfoCaption.specs(focal: Double(24 * zoomDisplay), fNumber: nil,
                                          shutter: liveShutter, iso: Double(liveISO))
            return InfoCaption.make(look: look.name, specs: specs)
        }
        let t = borderCustomText.trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? DateStamp.borderCaption(look: look.name) : t
    }
    @Published var borderInfo: Bool = (UserDefaults.standard.object(forKey: "borderInfo") as? Bool) ?? true {
        didSet { CameraModel.defaults.set(borderInfo, forKey: "borderInfo") }
    }
    // Viewfinder aids
    @Published var showZebra: Bool = UserDefaults.standard.bool(forKey: "showZebra") {
        didSet { CameraModel.defaults.set(showZebra, forKey: "showZebra") }
    }
    @Published var showHistogram: Bool = UserDefaults.standard.bool(forKey: "showHistogram") {
        didSet { CameraModel.defaults.set(showHistogram, forKey: "showHistogram") }
    }
    @Published var peaking: Bool = (UserDefaults.standard.object(forKey: "peaking") as? Bool) ?? true {
        didSet { CameraModel.defaults.set(peaking, forKey: "peaking") }
    }
    @Published var histogram: [Float] = []
    /// Where the photo sits in a viewfinder of `size` (ratio / full-screen shape + Frame-style zoom crop).
    func previewPhotoRect(in size: CGSize) -> CGRect {
        let r = fullLayout ? size.width / max(size.height, 1) : CGFloat(ratio.value)
        var w = size.width, h = size.width / r
        if h > size.height { h = size.height; w = h * r }
        if zoomStyle == .frame { w /= cropFactor; h /= cropFactor }
        return CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h)
    }

    /// Peaking is drawn while focusing by hand.
    var peakingActive: Bool { peaking && manualFocus != nil }
    @Published private(set) var isBursting = false
    /// First frame of a double exposure (shown as a ghost over the viewfinder).
    @Published private(set) var firstExposure: UIImage?
    /// Zoom presets for the lens buttons (.5 / 1 / 2 / 3).
    @Published private(set) var lensPresets: [CGFloat] = [1]
    /// Phone held sideways (photos and videos are saved in landscape).
    @Published private(set) var isLandscape = false

    // Manual controls (nil = auto)
    @Published private(set) var isoRange: ClosedRange<Float> = 32...3200
    @Published private(set) var shutterRange: ClosedRange<Double> = (1.0 / 8000)...(1.0 / 4)
    @Published private(set) var liveISO: Float = 100
    @Published private(set) var liveShutter: Double = 1.0 / 60
    @Published var manualMode = false {
        didSet { if !manualMode { manualISO = nil; manualShutter = nil; manualKelvin = nil; manualFocus = nil } }
    }
    @Published var manualISO: Float? { didSet { applyManualExposure() } }
    @Published var manualShutter: Double? { didSet { applyManualExposure() } }
    @Published var manualKelvin: Float? { didSet { applyManualWhiteBalance() } }
    @Published var manualFocus: Float? { didSet { applyManualFocus() } }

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
    /// Double exposure: the next two shots are blended into one photo.
    @Published var doubleExposure = false {
        didSet {
            if !doubleExposure { clearDoubleExposure() } else if dualMode { dualMode = false }
        }
    }
    /// 48MP photos on the main camera.
    @Published var highRes: Bool = UserDefaults.standard.bool(forKey: "highRes") {
        didSet {
            CameraModel.defaults.set(highRes, forKey: "highRes")
            sessionQueue.async { self.configurePhotoDimensions() }
        }
    }
    /// Cinematic video: 24 fps and a 2.39:1 frame when the phone is held sideways.
    @Published var cinematic: Bool = UserDefaults.standard.bool(forKey: "cinematic") {
        didSet {
            CameraModel.defaults.set(cinematic, forKey: "cinematic")
            reapplyVideoConfig()
        }
    }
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
        position == .front ? Int((23 * zoomDisplay).rounded()) : Int((24 * zoomDisplay).rounded())
    }

    // MARK: Capture
    let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "serene.session")
    private let videoQueue = DispatchQueue(label: "serene.video", qos: .userInteractive)
    private let processQueue = DispatchQueue(label: "serene.process", qos: .userInitiated)
    private let videoOutput = AVCaptureVideoDataOutput()
    /// Second video output, only for recording: strongly stabilised (which delays its frames),
    /// while `videoOutput` keeps the viewfinder immediate.
    private let recordOutput = AVCaptureVideoDataOutput()
    private let photoOutput = AVCapturePhotoOutput()
    // Dual camera — sessionQueue only.
    private var dual: DualCamera?
    private var dualObserver: NSObjectProtocol?
    private var dualRetried = false
    private var dualOn = false
    private let audioOutput = AVCaptureAudioDataOutput()
    private var audioInput: AVCaptureDeviceInput?
    private var device: AVCaptureDevice?
    private var currentInput: AVCaptureDeviceInput?
    private var inFlight: [Int64: PhotoCaptureProcessor] = [:]
    /// Latest single shot: the shutter opens again once it is taken, not once it is saved.
    private var latestShot: Int64 = 0
    private var latestShotTaken = true
    /// Photos the camera still has to hand over; the camera isn't switched or stopped before that.
    private let pendingPhotos = DispatchGroup()

    /// Main thread. Up to 4 photos are processed at once.
    private func reopenShutter() {
        if latestShotTaken && inFlight.count < 4 { isCapturing = false }
    }
    private var configured = false
    private var biasStart: Float = 0
    private var countdownTimer: Timer?
    private var burstTimer: Timer?
    private var burstLimit = 30
    private let metadataOutput = AVCaptureMetadataOutput()
    private let metadataQueue = DispatchQueue(label: "serene.faces")
    private var lastFaceUpdate = Date.distantPast
    /// Tapping to focus pauses face tracking for a few seconds.
    private var userFocusAt = Date.distantPast
    private var observingLibrary = false
    private var firstExposureData: Data?
    private let motion = CMMotionManager()
    /// Rotation for photos/videos from how the phone is held (90 = portrait).
    private(set) var captureAngle: CGFloat = 90
    /// How far the phone is tilted from level, in degrees (for the framing helper).
    private(set) var rollDegrees: Double = 0
    private var recordAngle: CGFloat = 90
    private var recordUnmirror = false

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
    private var rampTarget: CGFloat = 0

    /// How the lens moves to a new zoom.
    private enum ZoomMove {
        case jump      // immediately
        case glide     // tapped a lens: one smooth move
        case follow    // pinching: stays right behind the fingers
    }

    // Recording state — touched only on videoQueue.
    private var wantsRecording = false
    private var recorder: FilmRecorder?
    private var recordFrame = 0
    private var recordStart = CMTime.zero
    private var recordEnd: CMTime?
    private var recordLookID: String?
    /// Sound waits here until the (delayed) stabilised picture catches up.
    private var pendingAudio: [CMSampleBuffer] = []
    private let videoContext = CIContext(options: [.cacheIntermediates: false])
    private var recordTimer: Timer?

    // MARK: Thread-safe hand-off to the preview renderer
    private let lock = NSLock()
    /// Hides the dark moment while the physical lens changes.
    let lens = LensTransition()
    private var _latestFrame: CIImage?
    private var _frameSerial = 0
    private var _recordOutputOn = false
    private var _dualOn = false
    private var _dualFlip = false
    private var _dualBack: CIImage?
    private var _dualFront: CIImage?
    private var _dualBoth = (UserDefaults.standard.object(forKey: "dualShowBoth") as? Bool) ?? true
    private var _frozen: CIImage?
    private var _renderLook: FilmLook = CameraModel.savedLook()
    private var _renderSettings: FilmSettings = CameraModel.savedLook().defaults
    private var _effectSeed = Int.random(in: 0..<1000)

    /// Variant for light leak / film burn / dust: the preview shows the one the next photo gets.
    var effectSeed: Int {
        lock.lock(); defer { lock.unlock() }
        return _effectSeed
    }
    private func newEffectSeed() {
        lock.lock(); _effectSeed = Int.random(in: 0..<1000); lock.unlock()
    }

    var latestFrame: CIImage? {
        lock.lock(); defer { lock.unlock() }
        if let _frozen { return _frozen }
        if _dualOn { return _dualFlip ? _dualFront : _dualBack }
        return _latestFrame
    }
    /// Counts camera frames, so the viewfinder only redraws for a new one.
    var frameSerial: Int {
        lock.lock(); defer { lock.unlock() }
        return _frameSerial
    }
    /// Dual: the small picture shown in the viewfinder. Once the first photo is frozen it is always there.
    var dualInset: CIImage? {
        lock.lock()
        let hidden = _dualOn && !_dualBoth && _frozen == nil
        let single = !_dualOn && _frozen != nil ? _latestFrame : nil
        lock.unlock()
        return hidden ? nil : single ?? dualSmallFrame
    }
    /// Dual: the small picture, shown or not.
    private var dualSmallFrame: CIImage? {
        lock.lock(); defer { lock.unlock() }
        return _dualOn ? (_dualFlip ? _dualBack : _dualFront) : nil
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
        startMotion()
        LocationTagger.shared.start()
        if !observingLibrary {
            observingLibrary = true
            PHPhotoLibrary.shared().register(self)
        }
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
        retakeDual()
        stopBurst()
        LocationTagger.shared.stop()
        if motion.isDeviceMotionActive { motion.stopDeviceMotionUpdates() }
        cancelCountdown()
        sessionQueue.async {
            _ = self.pendingPhotos.wait(timeout: .now() + 3)
            self.videoQueue.sync { self.finishRecording() }
            if self.session.isRunning { self.session.stopRunning() }
            self.dual?.stop()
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
            if self.dualOn {
                if self.dual?.start() != true { self.dualBroke(0) }
            } else if self.configured && !self.session.isRunning {
                self.session.startRunning()
            }
        }
    }

    private func setupOutputs() {
        session.beginConfiguration()
        session.sessionPreset = .photo
        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
        if session.canAddOutput(videoOutput) { session.addOutput(videoOutput) }
        recordOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        recordOutput.alwaysDiscardsLateVideoFrames = true
        recordOutput.setSampleBufferDelegate(self, queue: videoQueue)
        if session.canAddOutput(photoOutput) {
            session.addOutput(photoOutput)
            photoOutput.maxPhotoQualityPrioritization = .quality
        }
        audioOutput.setSampleBufferDelegate(self, queue: videoQueue)
        if session.canAddOutput(metadataOutput) {
            session.addOutput(metadataOutput)
            metadataOutput.setMetadataObjectsDelegate(self, queue: metadataQueue)
            if metadataOutput.availableMetadataObjectTypes.contains(.face) {
                metadataOutput.metadataObjectTypes = [.face]
            }
        }
        session.commitConfiguration()
    }

    /// Finds the optical stops (lenses) and attaches the 1x camera. Runs on sessionQueue.
    private func setupLenses() {
        var newStops: [Stop] = []
        var virtualOneX: CGFloat = 1

        if position == .front {
            if let d = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) {
                // Like the native camera: 1x is a crop of the front sensor; the arrows button widens to the full sensor.
                if d.maxAvailableVideoZoomFactor >= 1.25 {
                    newStops = [Stop(mult: 0.8, device: d, factor: 1), Stop(mult: 1, device: d, factor: 1.25)]
                } else {
                    newStops = [Stop(mult: 1, device: d, factor: 1)]
                }
            }
        } else if nativeLensesOnly && captureMode == .photo {
            // Photos only: in video, separate cameras would mean a cut every time the lens changes.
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
        let list = presets
        DispatchQueue.main.async { self.lensPresets = list }
    }

    /// Swaps the active camera input. Call inside begin/commitConfiguration.
    private func attach(_ newDevice: AVCaptureDevice) {
        if let currentInput, currentInput.device.uniqueID == newDevice.uniqueID { return }
        _ = pendingPhotos.wait(timeout: .now() + 3)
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
        configurePhotoDimensions()
        configureLive()
        configureDepth()
        readManualRanges(newDevice)
        let flash = newDevice.hasFlash
        DispatchQueue.main.async {
            self.flashSupported = flash
            self.aeafLocked = false
            self.exposureBias = 0
        }
    }

    private func fixConnections() {
        let front = position == .front
        // The preview is always a mirror; the saved photo follows the "Mirror front camera" option.
        let pairs: [(AVCaptureConnection?, Bool)] = [
            (videoOutput.connection(with: .video), front),
            (recordOutput.connection(with: .video), front),
            (photoOutput.connection(with: .video), front && mirrorFront),
        ]
        for (connection, mirror) in pairs {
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
        if let c = recordOutput.connection(with: .video), c.isVideoStabilizationSupported, let d = device {
            c.preferredVideoStabilizationMode = stabilization ? Self.bestStabilization(d.activeFormat) : .off
        }
    }

    /// Strongest stabilisation the format offers.
    private static func bestStabilization(_ f: AVCaptureDevice.Format) -> AVCaptureVideoStabilizationMode {
        for m in [AVCaptureVideoStabilizationMode.cinematicExtended, .cinematic, .standard]
        where f.isVideoStabilizationModeSupported(m) { return m }
        return .off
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
            // Video: the lens only changes when you zoom, never by itself in the middle of a shot.
            if macroEnabled && captureMode == .photo {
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
        if dualLive {
            guard !dualHolding else { return }
            let swapped = !dualSwapped
            dualSwapped = swapped
            sessionQueue.async { self.focusDual(onFront: swapped) }
            return
        }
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

    /// Lens button: jump to a preset zoom.
    func setZoom(_ z: CGFloat) {
        sessionQueue.async { self.applyTotalZoom(z, move: .glide) }
    }

    /// Tap on the focal pill: next lens / preset.
    func nextZoomPreset() {
        sessionQueue.async {
            let list = self.presets
            guard !list.isEmpty else { return }
            let next = list.first { $0 > self.totalZoom + 0.05 } ?? list[0]
            self.applyTotalZoom(next, move: .glide)
        }
    }

    /// Pinch: continuous zoom up to the maximum.
    func pinch(scale: CGFloat, began: Bool) {
        sessionQueue.async {
            if began {
                self.pinchStartZoom = self.totalZoom
                // Grabbed in the middle of a glide: carry on from where the lens is.
                if let d = self.device, d.isRampingVideoZoom, d.isVirtualDevice,
                   self.zoomStyle == .full || self.captureMode == .video {
                    self.pinchStartZoom = d.videoZoomFactor / self.oneXFactor
                }
                self.pinching = true
            }
            self.applyTotalZoom(self.pinchStartZoom * scale, move: .follow)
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
    private func applyTotalZoom(_ requested: CGFloat, move: ZoomMove = .jump) {
        guard !stops.isEmpty else { return }
        let minZ = stops.first!.mult
        var z = min(max(requested, minZ), maxTotalZoom)
        let frameStyle = zoomStyle == .frame && captureMode == .photo && !dualOn
        let animate = move == .glide     // the frame itself always follows the fingers directly
        var move = move

        // Which lens: native lenses don't switch while pinching (switching swaps cameras).
        var stop = stops.last(where: { $0.mult <= z + 0.001 }) ?? stops[0]
        if nativeLensesOnly && pinching, let cur = stops.first(where: { $0.device.uniqueID == device?.uniqueID }) {
            stop = cur
            z = max(z, cur.mult)
        }
        if stop.device.uniqueID != device?.uniqueID {
            // Another physical lens: the viewfinder keeps the last picture (zooming) until the new lens is ready.
            var ratio = z / max(totalZoom, 0.01)
            if frameStyle, let old = stops.first(where: { $0.device.uniqueID == device?.uniqueID }) {
                ratio = stop.mult / old.mult
            }
            _ = pendingPhotos.wait(timeout: .now() + 3)
            lens.begin(from: latestFrame, ratio: ratio)
            session.beginConfiguration()
            attach(stop.device)
            session.commitConfiguration()
            lens.switched()
            move = .jump
        }
        guard let device else { return }
        // Frame style: the lens itself only moves when it changes to another one.
        if frameStyle && move == .follow { move = .glide }

        var deviceZoom: CGFloat
        var crop: CGFloat = 1
        if frameStyle {
            deviceZoom = stop.factor
            crop = z / stop.mult
        } else if device.isVirtualDevice {
            deviceZoom = z * oneXFactor
        } else {
            deviceZoom = stop.factor * z / stop.mult
        }
        deviceZoom = min(max(deviceZoom, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
        do {
            try device.lockForConfiguration()
            moveLens(device, to: deviceZoom, move)
            device.unlockForConfiguration()
        } catch {}
        totalZoom = z
        DispatchQueue.main.async {
            self.zoomDisplay = z
            withAnimation(animate ? .easeInOut(duration: 0.3) : nil) { self.cropFactor = crop }
        }
    }

    /// The camera's own zoom ramp: moves a little every frame instead of jumping. Device must be locked.
    private func moveLens(_ d: AVCaptureDevice, to target: CGFloat, _ move: ZoomMove) {
        let octaves = abs(log2(target / max(d.videoZoomFactor, 0.01)))
        if d.isRampingVideoZoom && abs(rampTarget - target) < 0.002 { return }
        rampTarget = target
        guard move != .jump, octaves > 0.004 else { d.videoZoomFactor = target; return }
        let seconds: CGFloat
        switch move {
        case .follow: seconds = 0.09
        default: seconds = captureMode == .video ? 0.5 + 0.25 * octaves : 0.3
        }
        d.ramp(toVideoZoomFactor: target, withRate: Float(max(octaves / seconds, 0.4)))
    }

    // MARK: Dual (both cameras live). sessionQueue.
    private func enterDual() {
        guard configured, !dualOn, captureMode == .photo, DualCamera.isSupported else { return }
        _ = pendingPhotos.wait(timeout: .now() + 3)
        session.stopRunning()
        // Always a fresh one: the normal camera changes the formats in between, and a session with formats
        // that don't allow two cameras refuses to run (this is why Dual only worked the first time).
        let d = DualCamera()
        d.onFrame = { [weak self] isFront, image in
            guard let self else { return }
            self.lock.lock()
            if isFront { self._dualFront = image } else { self._dualBack = image }
            if isFront == self._dualFlip { self._frameSerial &+= 1 }
            self.lock.unlock()
        }
        guard d.configure(), d.start(), d.back != nil else {
            d.stop()
            let why = d.problem
            restoreAfterDual()
            session.startRunning()
            DispatchQueue.main.async { self.toast = LF("Dual live didn't start (%@). Back first, then front.", why) }
            return
        }
        dualObserver = NotificationCenter.default.addObserver(
            forName: .AVCaptureSessionRuntimeError, object: d.session, queue: nil
        ) { [weak self] note in
            let code = (note.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.code ?? 0
            self?.sessionQueue.async { self?.dualBroke(code) }
        }
        let mp = d.megapixels
        if mp < 10 { DispatchQueue.main.async { self.toast = LF("Dual runs, but photos are only %d MP", max(mp, 3)) } }
        dual = d
        dualOn = true
        lock.lock(); _dualOn = true; _dualFlip = false; lock.unlock()
        DispatchQueue.main.async {
            self.position = .back
            self.dualSwapped = false
            self.dualLive = true
            self.lensPresets = [1]
        }
        focusDual(onFront: false)
    }

    /// The two-camera session stopped by itself: try once more, then carry on one after the other.
    private func dualBroke(_ code: Int) {
        guard dualOn else { return }
        let again = !dualRetried
        dualRetried = true
        exitDual()
        DispatchQueue.main.async {
            self.dualHold = nil
            self.freezeDual(nil)
            self.isCapturing = false
            if !again { self.toast = LF("Dual live didn't start (%@). Back first, then front.", "E\(code)") }
        }
        if again { enterDual() }
    }

    /// Focus, exposure and zoom act on the big picture.
    private func focusDual(onFront: Bool) {
        guard dualOn, let d = onFront ? dual?.front : dual?.back else { return }
        lock.lock(); _dualFlip = onFront; lock.unlock()
        device = d
        stops = [Stop(mult: 1, device: d, factor: 1)]
        oneXFactor = 1
        applyTotalZoom(1)
        readManualRanges(d)
        let flash = d.hasFlash
        DispatchQueue.main.async {
            self.flashSupported = flash
            self.aeafLocked = false
            self.exposureBias = 0
        }
    }

    private func exitDual() {
        guard dualOn else { return }
        if let o = dualObserver { NotificationCenter.default.removeObserver(o); dualObserver = nil }
        dual?.stop()
        dual = nil
        dualOn = false
        lock.lock(); _dualOn = false; _dualBack = nil; _dualFront = nil; lock.unlock()
        device = currentInput?.device
        restoreAfterDual()
        setupLenses()
        configurePhotoDimensions()
        if let d = device { readManualRanges(d) }
        session.startRunning()
        let flash = device?.hasFlash ?? false
        DispatchQueue.main.async { self.dualLive = false; self.dualSwapped = false; self.flashSupported = flash }
    }

    /// Dual gave the cameras smaller formats; re-applying the preset brings back full photo resolution.
    private func restoreAfterDual() {
        session.beginConfiguration()
        session.sessionPreset = .high
        session.commitConfiguration()
        applyCaptureMode(.photo)
    }

    private func captureDual(recipe: FilmRecipe) {
        let swapped = dualSwapped, mirror = mirrorFront, held = captureAngle
        let photoAngle = outputAngle(front: swapped)
        let flash = flashMode
        let inRoll = RollStore.shared.active != nil
        let small = dualSmallFrame
        let fail = {
            DispatchQueue.main.async {
                self.dualHold = nil
                self.freezeDual(nil)
                self.isCapturing = false
                self.toast = L("The photo could not be taken")
            }
        }

        // One by one, first press: take the big picture and freeze it.
        if dualStep && dualHold == nil {
            dualHold = DualHold(recipe: recipe, angle: held, swapped: swapped)
            freezeDual(latestFrame)
            sessionQueue.async {
                guard self.dualOn, let dual = self.dual else { fail(); return }
                dual.capture(front: swapped, angle: photoAngle, mirrored: swapped && mirror, flash: flash) { data in
                    guard let data else { fail(); return }
                    DispatchQueue.main.async {
                        guard self.dualHold != nil else { return }     // "take again" was pressed
                        self.dualHold?.data = data
                        self.isCapturing = false
                        self.toast = L("First photo kept. Now the small one.")
                    }
                }
            }
            return
        }
        // Second press: the kept photo + the small picture of this moment.
        let first = dualHold
        var recipe = recipe
        if let first { recipe.aspect = first.recipe.aspect }
        dualHold = nil
        if first != nil { freezeDual(nil) }

        sessionQueue.async {
            guard self.dualOn, let dual = self.dual, var inset = small else { fail(); return }
            // The small picture is the frame that was on screen when the shutter was pressed.
            inset = Self.turned(RecipeRenderer.normalized(inset), heldAt: held)
            if !swapped && !mirror {
                inset = RecipeRenderer.normalized(inset.transformed(by: CGAffineTransform(scaleX: -1, y: 1)))
            }
            guard let cg = self.processingContext.createCGImage(inset, from: inset.extent) else { fail(); return }
            let processor = PhotoCaptureProcessor(
                recipe: recipe, mode: .bake, context: self.processingContext, queue: self.processQueue
            ) { [weak self] result in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.isCapturing = false
                    switch result {
                    case .success(.saved(let thumb)): self.lastThumbnail = thumb
                    case .success(.rolled(let n, let size)): self.rollShot(n, size)
                    case .success: break
                    case .failure(let e): self.toast = e.localizedDescription
                    }
                }
            }
            processor.toRoll = inRoll
            if let first, let data = first.data {
                processor.processDual(main: data, inset: CIImage(cgImage: cg), heldAt: first.angle)
                return
            }
            dual.capture(front: swapped, angle: photoAngle, mirrored: swapped && mirror, flash: flash) { data in
                guard let data else { fail(); return }
                processor.processDual(main: data, inset: CIImage(cgImage: cg), heldAt: held)
            }
        }
    }

    /// Upright version of a portrait camera frame for a phone held sideways.
    static func turned(_ img: CIImage, heldAt angle: CGFloat) -> CIImage {
        switch angle {
        case 0: return RecipeRenderer.normalized(img.oriented(.left))
        case 180: return RecipeRenderer.normalized(img.oriented(.right))
        case 270: return RecipeRenderer.normalized(img.oriented(.down))
        default: return img
        }
    }

    // MARK: Focus / exposure
    /// Tap: focus + expose at a point (continuous), resets lock and bias.
    func focus(at devicePoint: CGPoint) {
        userFocusAt = Date()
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

    /// EV dial (tap the exposure button).
    func setExposureBias(_ value: Float) {
        sessionQueue.async {
            guard let device = self.device, (try? device.lockForConfiguration()) != nil else { return }
            let b = min(max(value, max(device.minExposureTargetBias, -3)), min(device.maxExposureTargetBias, 3))
            device.setExposureTargetBias(b, completionHandler: nil)
            device.unlockForConfiguration()
            DispatchQueue.main.async { self.exposureBias = b }
        }
    }

    func cycleBurst() {
        switch burstShots {
        case 0: burstShots = 3
        case 3: burstShots = 5
        case 5: burstShots = 10
        default: burstShots = 0
        }
        toast = burstShots == 0 ? L("Burst off") : LF("Burst: %d photos", burstShots)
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
        if let roll = RollStore.shared.active, roll.lookID != newLook.id {
            toast = LF("This roll is loaded with %@", FilmLook.find(roll.lookID).name)
            return
        }
        look = newLook
        settings = CameraModel.remembered(for: newLook)
        activePresetID = nil
    }

    /// Swipe on the viewfinder: previous / next look (favourites first, then all).
    func stepLook(_ dir: Int) {
        let favs = PresetStore.shared.favorites
        var list = LookLibrary.shared.all
        if !favs.isEmpty {
            let favList = list.filter { favs.contains($0.id) }
            if favList.count >= 2 { list = favList }
        }
        guard !list.isEmpty else { return }
        let i = list.firstIndex { $0.id == look.id } ?? -dir
        let next = list[((i + dir) % list.count + list.count) % list.count]
        select(next)
        toast = next.name
    }

    func apply(_ preset: UserPreset) {
        if let roll = RollStore.shared.active, roll.lookID != preset.lookID {
            toast = LF("This roll is loaded with %@", FilmLook.find(roll.lookID).name)
            return
        }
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
        switch timerSeconds {
        case 0: timerSeconds = 3
        case 3: timerSeconds = 5
        case 5: timerSeconds = 10
        default: timerSeconds = 0
        }
    }

    // MARK: Photo / Video mode
    func setCaptureMode(_ mode: CaptureMode) {
        guard !isRecording, mode != captureMode else { return }
        if dualMode { dualMode = false }
        captureMode = mode
        cancelCountdown()
        if mode == .video && AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                self.sessionQueue.async { self.switchMode(mode) }
            }
        } else {
            sessionQueue.async { self.switchMode(mode) }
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
        guard configured, !dualOn else { return }
        _ = pendingPhotos.wait(timeout: .now() + 3)
        videoQueue.sync { self.finishRecording() }
        session.beginConfiguration()
        if mode == .video {
            // The format is chosen below; no preset in between.
            if session.canSetSessionPreset(.inputPriority) { session.sessionPreset = .inputPriority }
            if audioInput == nil, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
               let mic = AVCaptureDevice.default(for: .audio),
               let input = try? AVCaptureDeviceInput(device: mic), session.canAddInput(input) {
                session.addInput(input)
                audioInput = input
            }
            if !session.outputs.contains(audioOutput), session.canAddOutput(audioOutput) {
                session.addOutput(audioOutput)
            }
            if !session.outputs.contains(recordOutput), session.canAddOutput(recordOutput) {
                session.addOutput(recordOutput)
            }
        } else {
            if session.outputs.contains(recordOutput) { session.removeOutput(recordOutput) }
            if let a = audioInput { session.removeInput(a); audioInput = nil }
            if session.outputs.contains(audioOutput) { session.removeOutput(audioOutput) }
            if session.canSetSessionPreset(.photo) { session.sessionPreset = .photo }
        }
        session.commitConfiguration()
        if let d = device {
            if mode == .video { applyVideoFormat(d) } else { resetFrameRate(d) }
            applySwitchingBehavior(d)
        }
        let separate = mode == .video && session.outputs.contains(recordOutput)
        lock.lock(); _recordOutputOn = separate; lock.unlock()
        fixConnections()
        configureRAW()
        configurePhotoDimensions()
        configureLive()
        configureDepth()
        applyTotalZoom(totalZoom)
    }

    /// Mode change; also swaps between separate lenses (photo) and the seamless multi-camera (video).
    private func switchMode(_ mode: CaptureMode) {
        guard configured, !dualOn else { return }
        _ = pendingPhotos.wait(timeout: .now() + 3)
        let swap = nativeLensesOnly && currentInput?.device.position == .back
        // One single change of the camera instead of several restarts; the last picture covers it.
        lens.begin(from: latestFrame, ratio: 1)
        session.beginConfiguration()
        if mode == .photo { applyCaptureMode(mode) }
        if swap { setupLenses() } else if mode == .video { applyCaptureMode(mode) }
        session.commitConfiguration()
        if let d = device {
            if mode == .video {
                if let f = videoFormat, d.activeFormat != f { applyVideoFormat(d) }
            } else {
                // The photo format is only known after the change.
                resetFrameRate(d)
                configureRAW()
                configurePhotoDimensions()
                configureLive()
                configureDepth()
            }
        }
        applyTotalZoom(totalZoom)
        lens.switched()
    }

    private var videoFormat: AVCaptureDevice.Format?

    /// Picks a camera format with the wanted resolution and frame rate (1080p/4K, 24/30/60).
    private func applyVideoFormat(_ d: AVCaptureDevice) {
        let fps = Double(cinematic ? 24 : videoFPS)
        let target: (Int32, Int32) = video4K ? (3840, 2160) : (1920, 1080)
        func matches(_ f: AVCaptureDevice.Format, _ size: (Int32, Int32)) -> Bool {
            let dims = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            let sub = CMFormatDescriptionGetMediaSubType(f.formatDescription)
            let ok420 = sub == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || sub == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            return dims.width == size.0 && dims.height == size.1 && ok420 &&
                f.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= fps && fps <= $0.maxFrameRate }
        }
        // Of the formats that fit, take the one with the strongest stabilisation (then the widest view).
        func best(_ size: (Int32, Int32)) -> AVCaptureDevice.Format? {
            d.formats.filter { matches($0, size) }.max {
                (Self.bestStabilization($0).rawValue, $0.videoFieldOfView)
                    < (Self.bestStabilization($1).rawValue, $1.videoFieldOfView)
            }
        }
        var format = best(target)
        if format == nil && video4K { format = best((1920, 1080)) }
        videoFormat = format
        guard (try? d.lockForConfiguration()) != nil else { return }
        if let format {
            d.activeFormat = format
            let t = CMTime(value: 1, timescale: CMTimeScale(fps))
            d.activeVideoMinFrameDuration = t
            d.activeVideoMaxFrameDuration = t
        } else {
            DispatchQueue.main.async { self.toast = LF("%d fps is not available at this resolution", Int(fps)) }
        }
        d.unlockForConfiguration()
    }

    private func resetFrameRate(_ d: AVCaptureDevice) {
        guard (try? d.lockForConfiguration()) != nil else { return }
        d.activeVideoMinFrameDuration = .invalid
        d.activeVideoMaxFrameDuration = .invalid
        d.unlockForConfiguration()
    }

    // MARK: Orientation (from gravity, so it works even with rotation lock on)
    private func startMotion() {
        guard motion.isDeviceMotionAvailable, !motion.isDeviceMotionActive else { return }
        motion.deviceMotionUpdateInterval = 0.2
        motion.startDeviceMotionUpdates(to: .main) { [weak self] data, _ in
            guard let self, let g = data?.gravity else { return }
            var angle = self.captureAngle
            // Pointing (almost) straight down or up there is no horizon.
            let tilt = hypot(g.x, g.y) > 0.5 ? atan2(g.x, -g.y) * 180 / .pi : 0
            self.rollDegrees = tilt - (tilt / 90).rounded() * 90
            if abs(g.x) > 0.7 && abs(g.x) > abs(g.y) {
                angle = g.x < 0 ? 0 : 180           // top of phone pointing left : right
            } else if abs(g.y) > 0.6 {
                angle = g.y < 0 ? 90 : 270           // upright : upside down
            }
            if angle != self.captureAngle {
                self.captureAngle = angle
                self.isLandscape = angle == 0 || angle == 180
            }
        }
    }

    /// Rotation to apply for the current device and orientation.
    private func outputAngle() -> CGFloat { outputAngle(front: position == .front) }

    private func outputAngle(front: Bool) -> CGFloat {
        guard front, isLandscape else { return captureAngle }
        return captureAngle == 0 ? 180 : 0   // the front camera is mirrored
    }

    // MARK: Recording
    func startRecording() {
        guard captureMode == .video, !isRecording, configured else { return }
        isRecording = true
        recordingSeconds = 0
        let unmirror = position == .front && !mirrorFront
        // A mirrored picture turns the same way as the screen; only the un-mirrored one turns the other way.
        let angle = unmirror ? outputAngle() : captureAngle
        let now = captureTime(), lookID = look.id
        recordTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.recordingSeconds += 1
        }
        videoQueue.async {
            self.finishRecording()      // a previous clip still waiting for its last frames
            self.recordStart = now
            self.recordEnd = nil
            self.recordLookID = lookID
            self.recordFrame = 0
            self.recordAngle = angle
            self.recordUnmirror = unmirror
            self.wantsRecording = true
        }
    }

    func stopRecording() {
        guard isRecording else { return }
        isRecording = false
        recordTimer?.invalidate()
        recordTimer = nil
        let now = captureTime()
        videoQueue.async {
            guard self.wantsRecording else { return }
            // Stabilised frames arrive late: keep going until the picture reaches this moment.
            self.recordEnd = now
            let started = self.recordStart
            self.videoQueue.asyncAfter(deadline: .now() + 2.5) {
                if self.wantsRecording && self.recordStart == started { self.finishRecording() }
            }
        }
    }

    private func captureTime() -> CMTime {
        CMClockGetTime(session.synchronizationClock ?? CMClockGetHostTimeClock())
    }

    /// Closes the file and saves it. videoQueue; does nothing when not recording.
    private func finishRecording() {
        guard wantsRecording else { return }
        wantsRecording = false
        pendingAudio.removeAll()
        let lookID = recordLookID
        guard let rec = recorder else { return }
        recorder = nil
        rec.finish { url in
            guard let url else {
                DispatchQueue.main.async { self.toast = L("Recording could not be saved") }
                return
            }
            PhotoLibrary.shared.saveVideo(url, lookID: lookID) { result in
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
                    self.fire()
                }
            }
        } else {
            fire()
        }
    }

    /// One shot, or a burst of `burstShots`.
    private func fire() {
        if burstShots > 0 && !doubleExposure && !dualLive { startBurst(limit: burstShots) } else { capture() }
    }

    func cancelCountdown() {
        countdownTimer?.invalidate()
        countdownTimer = nil
        countdown = 0
    }

    // MARK: Burst (hold the shutter)
    func startBurst(limit: Int = 30) {
        guard captureMode == .photo, !isBursting, !doubleExposure, !dualLive else { return }
        isBursting = true
        burstCount = 0
        burstLimit = limit
        burstTimer = Timer.scheduledTimer(withTimeInterval: 0.18, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.burstCount >= self.burstLimit { self.stopBurst(); return }
            if self.inFlight.count < 4 { self.capture(burst: true) }
        }
    }

    func stopBurst() {
        burstTimer?.invalidate()
        burstTimer = nil
        if isBursting {
            isBursting = false
            if burstCount > 0 { toast = LF("%d photos saved", burstCount) }
        }
    }

    // MARK: Double exposure
    func clearDoubleExposure() {
        firstExposure = nil
        firstExposureData = nil
    }

    // MARK: Manual controls
    private func readManualRanges(_ d: AVCaptureDevice) {
        let f = d.activeFormat
        let iso = Float(f.minISO)...Float(max(f.maxISO, f.minISO + 1))
        let minS = max(CMTimeGetSeconds(f.minExposureDuration), 1.0 / 16000)
        let maxS = min(CMTimeGetSeconds(f.maxExposureDuration), 1.0)
        let sh = minS...max(maxS, minS * 2)
        let liveI = d.iso, liveS = CMTimeGetSeconds(d.exposureDuration)
        DispatchQueue.main.async {
            self.isoRange = iso
            self.shutterRange = sh
            self.liveISO = liveI
            self.liveShutter = liveS.isFinite ? liveS : 1.0 / 60
        }
        applyManualExposure(); applyManualWhiteBalance(); applyManualFocus()
    }

    private func applyManualExposure() {
        let iso = manualISO, shutter = manualShutter
        sessionQueue.async {
            guard let d = self.device, (try? d.lockForConfiguration()) != nil else { return }
            defer { d.unlockForConfiguration() }
            if iso == nil && shutter == nil {
                if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
                return
            }
            guard d.isExposureModeSupported(.custom) else { return }
            let f = d.activeFormat
            let useISO = min(max(iso ?? d.iso, f.minISO), f.maxISO)
            var dur = shutter.map { CMTime(seconds: $0, preferredTimescale: 1_000_000) } ?? d.exposureDuration
            if CMTimeCompare(dur, f.minExposureDuration) < 0 { dur = f.minExposureDuration }
            if CMTimeCompare(dur, f.maxExposureDuration) > 0 { dur = f.maxExposureDuration }
            d.setExposureModeCustom(duration: dur, iso: useISO, completionHandler: nil)
        }
    }

    private func applyManualWhiteBalance() {
        let k = manualKelvin
        sessionQueue.async {
            guard let d = self.device, (try? d.lockForConfiguration()) != nil else { return }
            defer { d.unlockForConfiguration() }
            guard let k else {
                if d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { d.whiteBalanceMode = .continuousAutoWhiteBalance }
                return
            }
            guard d.isLockingWhiteBalanceWithCustomDeviceGainsSupported else { return }
            var gains = d.deviceWhiteBalanceGains(for: AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature: k, tint: 0))
            let maxG = d.maxWhiteBalanceGain
            gains.redGain = min(max(gains.redGain, 1), maxG)
            gains.greenGain = min(max(gains.greenGain, 1), maxG)
            gains.blueGain = min(max(gains.blueGain, 1), maxG)
            d.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
        }
    }

    private func applyManualFocus() {
        let lens = manualFocus
        sessionQueue.async {
            guard let d = self.device, (try? d.lockForConfiguration()) != nil else { return }
            defer { d.unlockForConfiguration() }
            if let lens, d.isLockingFocusWithCustomLensPositionSupported {
                d.setFocusModeLocked(lensPosition: min(max(lens, 0), 1), completionHandler: nil)
            } else if lens == nil, d.isFocusModeSupported(.continuousAutoFocus) {
                d.focusMode = .continuousAutoFocus
            }
        }
    }

    private func configureDepth() {
        let supported = photoOutput.isDepthDataDeliverySupported
        let want = supported && portraitMode && captureMode == .photo
        if photoOutput.isDepthDataDeliveryEnabled != want {
            session.beginConfiguration()
            photoOutput.isDepthDataDeliveryEnabled = want
            session.commitConfiguration()
        }
        let matte = want && photoOutput.isPortraitEffectsMatteDeliverySupported
        if photoOutput.isPortraitEffectsMatteDeliveryEnabled != matte {
            photoOutput.isPortraitEffectsMatteDeliveryEnabled = matte
        }
        DispatchQueue.main.async { self.depthSupported = supported }
    }

    private func configureLive() {
        let supported = photoOutput.isLivePhotoCaptureSupported
        let want = supported && livePhoto && captureMode == .photo
        if photoOutput.isLivePhotoCaptureEnabled != want {
            session.beginConfiguration()
            photoOutput.isLivePhotoCaptureEnabled = want
            session.commitConfiguration()
        }
        DispatchQueue.main.async { self.livePhotoSupported = supported }
    }

    /// 12MP (default) or the largest size the camera offers (48MP on the main lens).
    private func configurePhotoDimensions() {
        guard !dualOn, let d = device else { return }
        let dims = d.activeFormat.supportedMaxPhotoDimensions
        guard !dims.isEmpty else { return }
        let target: CMVideoDimensions
        if highRes && !portraitMode {
            target = dims.max { Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height) }!
        } else {
            target = dims.min { abs(Int($0.width) * Int($0.height) - 12_192_768) < abs(Int($1.width) * Int($1.height) - 12_192_768) }!
        }
        photoOutput.maxPhotoDimensions = target
        // Quick shots after each other: the next photo can be taken while the last one is still processed.
        if photoOutput.isZeroShutterLagSupported {
            photoOutput.isZeroShutterLagEnabled = true
            if photoOutput.isResponsiveCaptureSupported { photoOutput.isResponsiveCaptureEnabled = true }
        }
    }

    // MARK: Dual (back + front)
    private func continueDual(with backData: Data) {
        dualBackData = backData
        toast = dualStep ? L("First photo kept. Now the small one.") : L("Now smile — front camera…")
        flipCamera()
        if dualStep { isCapturing = false; return }      // the second photo is yours to take
        // Queued after the camera switch on the session queue, so it runs as soon as the front camera is live;
        // a short pause lets exposure settle on the face.
        sessionQueue.async {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self, self.dualBackData != nil else { return }
                self.isCapturing = false
                self.capture()
            }
        }
    }

    private func finishDual() {
        dualBackData = nil
        freezeDual(nil)
        if position == .front { flipCamera() }
    }

    // MARK: Film roll
    /// Shot stored in the roll: no thumbnail (you can't see it until it's developed).
    private func rollShot(_ n: Int, _ size: Int) {
        if n >= size {
            toast = L("Roll finished — it's at the lab now")
            stopBurst()
        } else {
            toast = "\(n) / \(size)"
            ShutterFeedback.shared.wind()
        }
    }

    func startRoll(size: Int, delay: TimeInterval) {
        RollStore.shared.start(lookID: look.id, size: size, delay: delay)
        livePhoto = false
        toast = LF("New roll: %d shots of %@", size, look.name)
    }

    // MARK: Night mode
    private var nightCollector: NightFrameCollector?

    private func captureNight(recipe: FilmRecipe, mode: SaveMode, angle: CGFloat) {
        let inRoll = RollStore.shared.active != nil
        let frames = 6
        nightProgress = frames
        toast = L("Hold still…")
        sessionQueue.async {
            if let c = self.photoOutput.connection(with: .video), c.isVideoRotationAngleSupported(angle) {
                c.videoRotationAngle = angle
            }
            let collector = NightFrameCollector(count: frames) { [weak self] datas in
                guard let self else { return }
                DispatchQueue.main.async { self.nightProgress = 0; self.nightCollector = nil }
                guard !datas.isEmpty else {
                    DispatchQueue.main.async { self.isCapturing = false; self.toast = L("Night photo failed") }
                    return
                }
                let processor = PhotoCaptureProcessor(
                    recipe: recipe, mode: mode, context: self.processingContext, queue: self.processQueue
                ) { result in
                    DispatchQueue.main.async {
                        self.isCapturing = false
                        switch result {
                        case .success(.saved(let thumb)): self.lastThumbnail = thumb
                        case .success(.rolled(let n, let size)): self.rollShot(n, size)
                        case .success: break
                        case .failure(let e): self.toast = e.localizedDescription
                        }
                    }
                }
                processor.toRoll = inRoll
                processor.processNight(datas)
            } onFrame: { [weak self] left in
                DispatchQueue.main.async { self?.nightProgress = left }
            }
            DispatchQueue.main.sync { self.nightCollector = collector }
            for _ in 0..<frames {
                let st: AVCapturePhotoSettings = self.photoOutput.availablePhotoCodecTypes.contains(.hevc)
                    ? AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc]) : AVCapturePhotoSettings()
                st.photoQualityPrioritization = .balanced
                st.flashMode = .off
                ShutterFeedback.silenceSystemSound(st, on: self.photoOutput)
                if let d = self.device?.activeFormat.supportedMaxPhotoDimensions.min(by: {
                    Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height) }) {
                    st.maxPhotoDimensions = d
                }
                self.photoOutput.capturePhoto(with: st, delegate: collector)
            }
        }
    }

    // MARK: Capture
    private func capture(burst: Bool = false) {
        guard configured, captureMode == .photo else { return }
        if !burst {
            guard !isCapturing else { return }
            isCapturing = true
        } else {
            burstCount += 1
        }
        let landscape = isLandscape
        let angle = outputAngle()
        var aspect: Double? = fullLayout ? screenAspect : (ratio == .r3x4 ? nil : ratio.value)
        if landscape, let a = aspect { aspect = 1 / a }
        var shotSettings = settings
        if portraitMode && depthSupported && !burst && !dualLive {
            if shotSettings.portraitBlur < 0.01 { shotSettings.portraitBlur = 0.6 }
        } else {
            shotSettings.portraitBlur = 0
        }
        let recipe = FilmRecipe(lookID: look.id, settings: shotSettings,
                                stamp: dateStamp ? DateStamp.text() : nil,
                                aspect: aspect,
                                zoom: cropFactor > 1.01 ? Double(cropFactor) : nil,
                                seed: effectSeed,
                                border: border,
                                borderText: borderInfo && border != nil ? borderCaption : nil)
        newEffectSeed()
        ShutterFeedback.shared.fire(quiet: burst)
        if dualLive {
            captureDual(recipe: recipe)
            return
        }
        let mode = saveMode
        let wantRAW = proRAW && position == .back && !burst && !doubleExposure
        let flash = burst ? AVCaptureDevice.FlashMode.off : flashMode
        let isDouble = doubleExposure && !burst
        let inRoll = RollStore.shared.active != nil
        if nightMode && !burst && !isDouble {
            captureNight(recipe: recipe, mode: mode, angle: angle)
            return
        }
        let first = firstExposureData
        let dualFirst = dualMode && !burst && !isDouble && dualBackData == nil && position == .back
        let dualSecond = dualMode && dualBackData != nil && position == .front
        let dualBack = dualSecond ? dualBackData : nil
        if dualFirst && dualStep { freezeDual(latestFrame) }
        let hold = (isDouble && first == nil) || dualFirst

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
            photoSettings.photoQualityPrioritization = burst ? .speed : .quality
            if burst, let small = self.device?.activeFormat.supportedMaxPhotoDimensions.min(by: {
                Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height)
            }) {
                // Burst favours speed: 12MP.
                photoSettings.maxPhotoDimensions = small
            } else {
                photoSettings.maxPhotoDimensions = self.photoOutput.maxPhotoDimensions
            }
            if self.photoOutput.supportedFlashModes.contains(flash) { photoSettings.flashMode = flash }
            ShutterFeedback.silenceSystemSound(photoSettings, on: self.photoOutput)
            if self.photoOutput.isDepthDataDeliveryEnabled && !burst && photoSettings.rawPhotoPixelFormatType == 0 {
                photoSettings.isDepthDataDeliveryEnabled = true
                photoSettings.embedsDepthDataInPhoto = true
                if self.photoOutput.isPortraitEffectsMatteDeliveryEnabled {
                    photoSettings.isPortraitEffectsMatteDeliveryEnabled = true
                    photoSettings.embedsPortraitEffectsMatteInPhoto = true
                }
            }
            if self.photoOutput.isLivePhotoCaptureEnabled && !burst && !isDouble && !dualFirst && !dualSecond && photoSettings.rawPhotoPixelFormatType == 0 {
                photoSettings.livePhotoMovieFileURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("live-src-\(photoSettings.uniqueID).mov")
            }
            if let c = self.photoOutput.connection(with: .video), c.isVideoRotationAngleSupported(angle) {
                c.videoRotationAngle = angle
            }
            let uid = photoSettings.uniqueID

            let processor = PhotoCaptureProcessor(
                recipe: recipe, mode: mode,
                context: self.processingContext,
                queue: self.processQueue,
                doubleFirst: hold ? nil : (isDouble ? first : nil),
                holdForDouble: hold
            ) { [weak self] result in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.inFlight[uid] = nil
                    if uid == self.latestShot { self.latestShotTaken = true }
                    self.reopenShutter()
                    switch result {
                    case .success(.saved(let thumb)):
                        self.lastThumbnail = thumb
                        if isDouble { self.clearDoubleExposure(); self.doubleExposure = false }
                        if dualSecond { self.finishDual() }
                    case .success(.held(let data, _)) where dualFirst:
                        self.continueDual(with: data)
                    case .success(.held(let data, let ghost)):
                        self.firstExposureData = data
                        self.firstExposure = ghost
                        self.toast = L("First exposure taken — now take the second")
                    case .success(.rolled(let n, let size)):
                        if isDouble { self.clearDoubleExposure(); self.doubleExposure = false }
                        if dualSecond { self.finishDual() }
                        self.rollShot(n, size)
                    case .failure(let error):
                        self.toast = error.localizedDescription
                        if dualSecond || dualFirst { self.finishDual() }
                    }
                }
            }
            processor.dualBack = dualBack
            processor.toRoll = inRoll && !hold
            // Two-step shots (double exposure, Dual, film roll) finish completely before the next one.
            if !burst && !isDouble && !dualFirst && !dualSecond && !inRoll {
                processor.onCaptured = { [weak self] in
                    DispatchQueue.main.async {
                        guard let self else { return }
                        if uid == self.latestShot { self.latestShotTaken = true }
                        self.reopenShutter()
                    }
                }
            }
            let pending = self.pendingPhotos
            pending.enter()
            processor.onDelivered = { pending.leave() }
            DispatchQueue.main.sync {
                self.inFlight[uid] = processor
                if !burst { self.latestShot = uid; self.latestShotTaken = false }
            }
            self.photoOutput.capturePhoto(with: photoSettings, delegate: processor)
        }
    }
}

extension CameraModel: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === audioOutput {
            guard wantsRecording else { return }
            let t = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            if t >= recordStart && (recordEnd.map { t < $0 } ?? true) { pendingAudio.append(sampleBuffer) }
            return
        }
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let image = CIImage(cvPixelBuffer: buffer)
        if output === videoOutput, lens.shouldHold(adjusting: device?.isAdjustingExposure ?? false) { return }
        lock.lock()
        let separate = _recordOutputOn
        if output === videoOutput {
            _latestFrame = image
            _frameSerial &+= 1
        }
        lock.unlock()

        guard wantsRecording, separate == (output === recordOutput) else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard time >= recordStart else { return }
        if let end = recordEnd, time >= end { finishRecording(); return }

        // Frames arrive portrait (90°). Rotate to how the phone was held when recording started.
        var frame = RecipeRenderer.normalized(image)
        if recordUnmirror {
            frame = RecipeRenderer.normalized(frame.transformed(by: CGAffineTransform(scaleX: -1, y: 1)))
        }
        let delta = recordAngle - 90
        if abs(delta) > 0.5 {
            let e = frame.extent
            frame = RecipeRenderer.normalized(frame.transformed(by:
                CGAffineTransform(translationX: -e.midX, y: -e.midY)
                    .concatenating(CGAffineTransform(rotationAngle: -delta * .pi / 180))
                    .concatenating(CGAffineTransform(translationX: e.midX, y: e.midY))))
        }
        // Cinematic: 2.39:1 when landscape.
        if cinematic && frame.extent.width > frame.extent.height {
            frame = RecipeRenderer.crop(frame, aspect: 2.39)
        }

        if recorder == nil {
            let w = Int(frame.extent.width) & ~1
            let h = Int(frame.extent.height) & ~1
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
        let filtered = FilmPipeline.apply(frame, look: look, settings: settings,
                                          grainSeed: CGFloat(recordFrame % 211) * 37, effectSeed: effectSeed)
        recorder?.appendVideo(filtered, at: time)
        // Sound up to this picture.
        while let a = pendingAudio.first, CMSampleBufferGetPresentationTimeStamp(a) <= time,
              recorder?.appendAudio(a) == true { pendingAudio.removeFirst() }
    }
}

// MARK: Faces → exposure & focus (like the native camera: a face in a dark/bright scene is exposed properly)
extension CameraModel: AVCaptureMetadataOutputObjectsDelegate {
    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        guard Date().timeIntervalSince(lastFaceUpdate) > 0.5,
              Date().timeIntervalSince(userFocusAt) > 4,
              let face = objects.compactMap({ $0 as? AVMetadataFaceObject })
                .max(by: { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }) else { return }
        lastFaceUpdate = Date()
        let p = CGPoint(x: face.bounds.midX, y: face.bounds.midY)
        sessionQueue.async {
            guard let d = self.device else { return }
            var locked = false, manual = false
            DispatchQueue.main.sync {
                locked = self.aeafLocked
                manual = self.manualISO != nil || self.manualShutter != nil
            }
            guard !locked, !manual, (try? d.lockForConfiguration()) != nil else { return }
            if d.isExposurePointOfInterestSupported, d.isExposureModeSupported(.continuousAutoExposure) {
                d.exposurePointOfInterest = p
                d.exposureMode = .continuousAutoExposure
            }
            if d.isFocusPointOfInterestSupported, d.isFocusModeSupported(.continuousAutoFocus), self.manualFocus == nil {
                d.focusPointOfInterest = p
                d.focusMode = .continuousAutoFocus
            }
            d.unlockForConfiguration()
        }
    }
}

// MARK: Library changes (deleted in Photos → thumbnail updates)
extension CameraModel: PHPhotoLibraryChangeObserver {
    func photoLibraryDidChange(_ changeInstance: PHChange) {
        DispatchQueue.main.async { self.refreshThumbnail() }
    }
}

/// Collects the frames of a night shot.
final class NightFrameCollector: NSObject, AVCapturePhotoCaptureDelegate {
    private let count: Int
    private var frames: [Int64: Data] = [:]
    private var order: [Int64] = []
    private var finished = 0
    private let done: ([Data]) -> Void
    private let onFrame: (Int) -> Void
    private let lock = NSLock()

    init(count: Int, done: @escaping ([Data]) -> Void, onFrame: @escaping (Int) -> Void) {
        self.count = count
        self.done = done
        self.onFrame = onFrame
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        guard error == nil, let d = photo.fileDataRepresentation() else { return }
        lock.lock(); frames[photo.resolvedSettings.uniqueID] = d; lock.unlock()
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
                     error: Error?) {
        lock.lock()
        order.append(resolvedSettings.uniqueID)
        finished += 1
        let left = count - finished
        let all = finished == count
        let datas = order.compactMap { frames[$0] }
        lock.unlock()
        onFrame(left)
        if all { done(datas) }
    }
}
