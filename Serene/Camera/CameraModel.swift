import AVFoundation
import CoreMotion
import SwiftUI
import Photos
import CoreImage
import UIKit

enum CaptureMode: String { case photo, video }

/// What the strip under the shutter offers.
enum ShootMode: String, CaseIterable, Identifiable {
    case dualVideo, cinematic, video, photo, portrait, night, panning, moon, dual
    var id: String { rawValue }
    var isVideo: Bool { self == .dualVideo || self == .cinematic || self == .video }
    var title: String {
        switch self {
        case .dualVideo: return L("DUAL VIDEO")
        case .cinematic: return L("CINEMATIC")
        case .video: return L("VIDEO")
        case .photo: return L("PHOTO")
        case .portrait: return L("PORTRAIT")
        case .night: return L("NIGHT")
        case .panning: return L("PANNING")
        case .moon: return L("MOON")
        case .dual: return L("DUAL")
        }
    }
    static let available: [ShootMode] = allCases.filter {
        switch $0 {
        case .cinematic: return CameraModel.bokehVideoAvailable
        case .dualVideo: return DualCamera.isSupported
        default: return true
        }
    }
}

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
    @Published private(set) var isRecording = false { didSet { UIApplication.shared.isIdleTimerDisabled = isRecording } }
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
                if portraitMode { portraitMode = false }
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
    /// Dual: where the small picture was dragged to.
    @Published var dualPlace = DualComposer.place { didSet { DualComposer.place = dualPlace } }
    func keepDualPlace() { CameraModel.defaults.set([Double(dualPlace.x), Double(dualPlace.y)], forKey: "dualPlace") }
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
        didSet {
            guard nightMode != oldValue else { return }
            if nightMode && dualMode { dualMode = false }
            rebuildRig()        // own lenses: only those can be told to use a shorter shutter
        }
    }
    @Published private(set) var nightProgress: Int = 0   // frames left while capturing (0 = idle)
    /// Portrait mode: depth / person matte saved with the photo, background blurred.
    @Published var portraitMode: Bool = UserDefaults.standard.bool(forKey: "portraitMode") {
        didSet {
            CameraModel.defaults.set(portraitMode, forKey: "portraitMode")
            if portraitMode {
                if manualMode { manualMode = false }
                if dualMode { dualMode = false }
            }
            portraitFocus = nil
            lock.lock(); _focusAt = nil; _target = nil; _focusToken += 1; lock.unlock()
            rebuildRig()
        }
    }
    @Published private(set) var depthSupported = false

    // MARK: Moon
    /// Moon mode: exposure follows the moon, many short photos become one clean picture.
    @Published var moonMode = false {
        didSet {
            guard moonMode != oldValue else { return }
            if moonMode {
                if manualMode { manualMode = false }
                if colorLock { colorLock = false }
                if doubleExposure { doubleExposure = false }
            }
            moonFound = false
            rebuildRig()
        }
    }
    /// Also take one longer photo, so the clouds around the moon show.
    @Published var moonClouds = (UserDefaults.standard.object(forKey: "moonClouds2") as? Bool) ?? false {
        didSet { CameraModel.defaults.set(moonClouds, forKey: "moonClouds2") }
    }
    /// The moon is in the picture and well exposed.
    @Published private(set) var moonFound = false

    // MARK: Panning
    /// A slow shutter on purpose: follow something that moves, and everything around it becomes streaks.
    @Published var panMode = false {
        didSet {
            guard panMode != oldValue else { return }
            if panMode {
                if manualMode { manualMode = false }
                if colorLock { colorLock = false }
                if doubleExposure { doubleExposure = false }
                if silhouette { silhouette = false }
            }
            panTooBright = false
            rebuildRig()
        }
    }
    static let panShutters: [Double] = [1.0 / 30, 1.0 / 15, 1.0 / 8]
    @Published var panLevel = (UserDefaults.standard.object(forKey: "panLevel") as? Int) ?? 1 {
        didSet { CameraModel.defaults.set(panLevel, forKey: "panLevel") }
    }
    /// Too much light for the slow shutter that was asked for.
    @Published private(set) var panTooBright = false

    // MARK: Silhouette
    /// Exposes for the sky; whatever stands in front of it turns dark.
    @Published var silhouette = false {
        didSet {
            guard silhouette != oldValue else { return }
            if silhouette { exposeForSky() } else { resetExposure(centre: true) }
        }
    }

    // MARK: Mode strip
    var shootMode: ShootMode {
        if captureMode == .video { return dualMode ? .dualVideo : bokehVideo ? .cinematic : .video }
        return moonMode ? .moon : panMode ? .panning : dualMode ? .dual : portraitMode ? .portrait : nightMode ? .night : .photo
    }
    private var batching = false, rigChanged = false

    /// One step from any mode to any other.
    func setMode(_ m: ShootMode) {
        guard m != shootMode, !isRecording, !isCapturing, countdown == 0 else { return }
        stopBurst()
        let dual = m == .dual || m == .dualVideo, wasMoon = moonMode
        if dualMode && !dual { dualMode = false }
        batching = true
        rigChanged = false
        if portraitMode != (m == .portrait) { portraitMode = m == .portrait }
        if nightMode != (m == .night) { nightMode = m == .night }
        if m.isVideo && bokehVideo != (m == .cinematic) { bokehVideo = m == .cinematic }
        if moonMode != (m == .moon) { moonMode = m == .moon }
        if panMode != (m == .panning) { panMode = m == .panning }
        if silhouette { silhouette = false }
        if m == .moon && position == .front { position = .back; rigChanged = true }
        batching = false
        let kind: CaptureMode = m.isVideo ? .video : .photo
        if kind != captureMode { setCaptureMode(kind) } else if rigChanged { rebuildRig() }
        if m == .moon { sessionQueue.async { self.applyTotalZoom(15) } }
        else if wasMoon { sessionQueue.async { self.applyTotalZoom(1) } }
        if dual && !dualMode { dualMode = true }
    }

    // MARK: Aperture (Portrait photos and Cinematic video)
    /// f-number of the simulated lens; smaller = more blur.
    @Published var aperture: Double = (UserDefaults.standard.object(forKey: "aperture") as? Double) ?? 2.8 {
        didSet {
            CameraModel.defaults.set(aperture, forKey: "aperture")
            lock.lock(); _fNumber = aperture; lock.unlock()
            sessionQueue.async { self.applyAperture() }
        }
    }
    /// The aperture control makes sense right now.
    var apertureActive: Bool {
        !dualMode && (captureMode == .photo ? portraitMode : bokehVideo)
    }
    /// Portrait: focus point in the upright portrait frame (0…1 from the top-left); nil = nearest subject.
    @Published private(set) var portraitFocus: CGPoint?

    /// Cinematic video like the iPhone's own (iOS 26): live background blur, tap to pull focus.
    @Published var bokehVideo = UserDefaults.standard.bool(forKey: "bokehVideo") {
        didSet {
            guard bokehVideo != oldValue else { return }
            CameraModel.defaults.set(bokehVideo, forKey: "bokehVideo")
            if bokehVideo { if manualMode { manualMode = false }; if antiFlicker { antiFlicker = false } }
            rebuildRig()
        }
    }
    static let bokehVideoAvailable: Bool = {
        if #available(iOS 26.0, *) { return cinematicDevice(.back, .builtInDualWideCamera) != nil }
        return false
    }()

    // MARK: Video helpers
    /// Shutter locked to the 50 Hz mains (1/50 or 1/100), so LED lamps don't band or flicker.
    @Published var antiFlicker = UserDefaults.standard.bool(forKey: "antiFlicker") {
        didSet {
            guard antiFlicker != oldValue else { return }
            CameraModel.defaults.set(antiFlicker, forKey: "antiFlicker")
            if antiFlicker && bokehVideo { bokehVideo = false }
            rebuildRig()
        }
    }
    /// Exposure and white balance stay exactly as they are now, also for the next clips.
    @Published var colorLock = false {
        didSet {
            guard colorLock != oldValue else { return }
            let on = colorLock
            sessionQueue.async { self.setColorLock(on) }
        }
    }
    /// Recording stops by itself after this many seconds (0 = off).
    @Published var clipSeconds = UserDefaults.standard.integer(forKey: "clipSeconds") {
        didSet { CameraModel.defaults.set(clipSeconds, forKey: "clipSeconds") }
    }
    /// Smooth zoom from A to B while recording.
    @Published var autoZoom = UserDefaults.standard.bool(forKey: "autoZoom") {
        didSet { CameraModel.defaults.set(autoZoom, forKey: "autoZoom") }
    }
    @Published var autoZoomFrom: Double = (UserDefaults.standard.object(forKey: "autoZoomFrom") as? Double) ?? 1 {
        didSet { CameraModel.defaults.set(autoZoomFrom, forKey: "autoZoomFrom") }
    }
    @Published var autoZoomTo: Double = (UserDefaults.standard.object(forKey: "autoZoomTo") as? Double) ?? 1.5 {
        didSet { CameraModel.defaults.set(autoZoomTo, forKey: "autoZoomTo") }
    }
    @Published var autoZoomSeconds: Double = (UserDefaults.standard.object(forKey: "autoZoomSeconds") as? Double) ?? 4 {
        didSet { CameraModel.defaults.set(autoZoomSeconds, forKey: "autoZoomSeconds") }
    }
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
        if zoomStyle == .frame && !moonMode { w /= cropFactor; h /= cropFactor }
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
        didSet {
            guard manualMode != oldValue else { return }
            if manualMode {
                if bokehVideo { bokehVideo = false }
                if portraitMode { portraitMode = false }
                if moonMode { moonMode = false }
                if panMode { panMode = false }
            } else {
                manualISO = nil; manualShutter = nil; manualKelvin = nil; manualFocus = nil
            }
            // iOS allows ISO, shutter, white balance and focus by hand only on a single lens.
            rebuildRig()
        }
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
            rebuildRig()
        }
    }
    /// Video: 13, 24 and 77 always use their own lens. Off = one seamless zoom, and iOS picks the lens.
    @Published var nativeVideo: Bool = (UserDefaults.standard.object(forKey: "nativeVideo") as? Bool) ?? true {
        didSet {
            CameraModel.defaults.set(nativeVideo, forKey: "nativeVideo")
            rebuildRig()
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
    /// Natural keeps the rhythm of walking and only takes out the small shakes; strong holds the picture still.
    enum Steady: String, CaseIterable, Identifiable {
        case natural, strong, off
        var id: String { rawValue }
        var label: String { self == .natural ? L("Natural") : self == .strong ? L("Strong") : L("Off") }
    }
    @Published var steady: Steady = CameraModel.savedSteady() {
        didSet {
            guard steady != oldValue else { return }
            CameraModel.defaults.set(steady.rawValue, forKey: "steady")
            reapplyVideoConfig()
        }
    }
    private static func savedSteady() -> Steady {
        if let v = UserDefaults.standard.string(forKey: "steady").flatMap(Steady.init) { return v }
        // Switched off in an earlier version.
        return UserDefaults.standard.object(forKey: "stabilization") as? Bool == false ? .off : .natural
    }
    /// About half the size: fine for every day, less to work with in an edit.
    @Published var smallVideo = UserDefaults.standard.bool(forKey: "smallVideo") {
        didSet { CameraModel.defaults.set(smallVideo, forKey: "smallVideo"); updateMinutesLeft() }
    }
    @Published private(set) var position: AVCaptureDevice.Position = .back
    /// Double exposure: the next two shots are blended into one photo.
    @Published var doubleExposure = false {
        didSet {
            if !doubleExposure { clearDoubleExposure() } else {
                if dualMode { dualMode = false }
                if moonMode { moonMode = false }
                if panMode { panMode = false }
            }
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
    /// Which camera hardware is in use (sessionQueue).
    private enum Rig { case virtual, physical, portrait, cinematic }
    private var rig = Rig.virtual
    private let depthOutput = AVCaptureDepthDataOutput()
    private let depthQueue = DispatchQueue(label: "serene.depth", qos: .userInitiated)
    private var colorLockOn = false
    private var flickerTimer: DispatchSourceTimer?
    private var flickerBright = false
    private var autoZoomToken = 0
    private var clipWork: DispatchWorkItem?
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
    private var recordFPS = 30
    private var recordSmall = false
    private var recordStart = CMTime.zero
    private var recordEnd: CMTime?
    private var recordLookID: String?
    /// Sound waits here until the (delayed) stabilised picture catches up.
    private var pendingAudio: [CMSampleBuffer] = []
    private var dropped = 0
    private var dropReason = ""
    private let meter = AudioMeter.shared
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
    private var _recording = false
    private var _dualQueued = 0
    private var _filming = false        // until the last delayed picture is in the file
    private var _hot = false

    /// The viewfinder draws every n-th picture: the film comes first, and a hot phone needs a rest.
    var previewStep: Int {
        lock.lock(); defer { lock.unlock() }
        let busy = _filming && (video4K || (videoFPS > 30 && !cinematic))
        return (busy ? 2 : 1) * (_hot ? 2 : 1)
    }
    private var _fNumber = (UserDefaults.standard.object(forKey: "aperture") as? Double) ?? 2.8
    private var _depth: CIImage?
    private var _depthFocus: Float = 0
    private var _focusAt: CGPoint?
    /// The point the focus follows (back camera), and a count of new choices.
    private var _target: CGPoint?
    private var _focusToken = 0
    private var _outline: (image: CIImage, time: Date)?
    private var _following = false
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
    /// Live depth for the Portrait viewfinder: disparity (upright, same view as the frame), focus distance, blur 0…1.
    var portraitPreview: LiveDepth? {
        lock.lock(); defer { lock.unlock() }
        guard let _depth else { return nil }
        return LiveDepth(image: _depth, cells: _depthCells, focus: _depthFocus, scale: _depthScale, amount: Portrait.amount(fNumber: _fNumber),
                         outline: _outline.flatMap { Date().timeIntervalSince($0.time) < 0.4 ? $0.image : nil })
    }
    struct LiveDepth { let image: CIImage, cells: Int, focus: Float, scale: Float, amount: Double, outline: CIImage? }
    private var _depthCells = 1
    private var _depthScale: Float = 1
    private var lastMap: Portrait.Map?       // depthQueue
    /// Where the biggest face is (upright portrait frame), and when it was seen.
    private var _face: (at: CGPoint, time: Date)?
    private var _person: (at: CGPoint, time: Date)?
    private let finder = Portrait.SubjectFinder()       // meterQueue
    private var finding = false                         // depthQueue
    private var lastFind = Date.distantPast

    /// Looks for people a few times a second while the live blur runs.
    private func findSubject() {
        guard !finding, Date().timeIntervalSince(lastFind) > 0.3, let frame = latestFrame else { return }
        finding = true
        lastFind = Date()
        meterQueue.async { [weak self] in
            guard let self else { return }
            let p = self.finder.find(in: frame)
            self.lock.lock()
            self._person = p.map { ($0, Date()) }
            self.lock.unlock()
            self.finding = false
        }
    }

    private let follower = Portrait.Follower()          // followQueue
    private let peopleOutline = Portrait.PeopleOutline()
    private let followQueue = DispatchQueue(label: "serene.follow", qos: .userInitiated)
    private var keeper = Portrait.FocusKeeper()         // depthQueue
    private var lastFollow = Date.distantPast           // depthQueue

    /// Where a portrait taken now is in focus, the same as in the viewfinder.
    private var portraitSpot: CGPoint? {
        guard position == .back else { return portraitFocus ?? recentFace }
        lock.lock(); defer { lock.unlock() }
        return _target
    }

    /// Back camera: keeps the focus on the same thing while the phone moves. depthQueue.
    private func followSubject() {
        lock.lock()
        let busy = _following, hot = _hot, tap = _focusAt, token = _focusToken
        let face = _face.flatMap { Date().timeIntervalSince($0.time) < 0.5 ? $0.at : nil }
        lock.unlock()
        guard !busy, Date().timeIntervalSince(lastFollow) > (hot ? 0.15 : 0.03), let frame = latestFrame else { return }
        lastFollow = Date()
        lock.lock(); _following = true; lock.unlock()
        let outlines = portraitMode && !hot
        followQueue.async { [weak self] in
            guard let self else { return }
            autoreleasepool {
                let p = self.follower.update(frame, tap: tap, token: token, face: face)
                let someone = outlines && (self.follower.kind == .person || face != nil)
                let shape = someone ? self.peopleOutline.find(in: frame) : nil
                let lost = self.follower.tapLost && tap != nil
                self.lock.lock()
                if token == self._focusToken {
                    self._target = p
                    if let shape { self._outline = (shape, Date()) }
                    // What was tapped is gone: automatic again.
                    if lost { self._focusAt = nil }
                }
                self._following = false
                self.lock.unlock()
                if lost { DispatchQueue.main.async { if self.portraitFocus == tap { self.portraitFocus = nil } } }
            }
        }
    }

    private var recentFace: CGPoint? {
        lock.lock(); defer { lock.unlock() }
        // A person (also from behind) before a face somewhere in the background.
        if let p = _person, Date().timeIntervalSince(p.time) < 1.5 { return p.at }
        return _face.flatMap { Date().timeIntervalSince($0.time) < 1.5 ? $0.at : nil }
    }
    private var recordingNow: Bool {
        lock.lock(); defer { lock.unlock() }
        return _recording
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
        wantsCamera = true
        lastPicture = Date()
        startMotion()
        watchSystem()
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
        wantsCamera = false
        // Time to finish a clip while the app goes to the background.
        let task = UIApplication.shared.beginBackgroundTask()
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { UIApplication.shared.endBackgroundTask(task) }
        if isRecording { stopRecording() }
        retakeDual()
        stopBurst()
        LocationTagger.shared.stop()
        if motion.isDeviceMotionActive { motion.stopDeviceMotionUpdates() }
        cancelCountdown()
        sessionQueue.async {
            _ = self.pendingPhotos.wait(timeout: .now() + 3)
            self.drainRecording()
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
        recordOutput.alwaysDiscardsLateVideoFrames = false      // recording: rather a little later than not at all
        recordOutput.setSampleBufferDelegate(self, queue: videoQueue)
        depthOutput.isFilteringEnabled = true
        depthOutput.alwaysDiscardsLateDepthData = true
        depthOutput.setDelegate(self, callbackQueue: depthQueue)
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
    private func setupLenses(keepZoom: Bool = false) {
        var newStops: [Stop] = []
        var virtualOneX: CGFloat = 1
        let zoomBefore = totalZoom
        rig = wantedRig()

        if rig == .portrait || rig == .cinematic { newStops = depthStops(cinematic: rig == .cinematic) }
        if newStops.isEmpty && (rig == .portrait || rig == .cinematic) { rig = .virtual }

        if !newStops.isEmpty {
            // Cameras that measure depth: wide + ultra-wide for 1x, wide + tele for 3x.
        } else if position == .front {
            if let d = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) {
                // Like the native camera: 1x is a crop of the front sensor; the arrows button widens to the full sensor.
                if d.maxAvailableVideoZoomFactor >= 1.25 {
                    newStops = [Stop(mult: 0.8, device: d, factor: 1), Stop(mult: 1, device: d, factor: 1.25)]
                } else {
                    newStops = [Stop(mult: 1, device: d, factor: 1)]
                }
            }
        } else if rig == .physical {
            // Single lenses: "native lenses only" (photos), and whenever something is set by hand.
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
        applyTotalZoom(keepZoom ? zoomBefore : 1)
        updateFlickerLoop()
        updateTeleShutter()
        let list = presets
        DispatchQueue.main.async { self.lensPresets = list }
    }

    private func wantedRig() -> Rig {
        if captureMode == .video && bokehVideo { return .cinematic }
        if captureMode == .photo && portraitMode { return .portrait }
        if manualMode { return .physical }
        if captureMode == .video ? antiFlicker || nativeVideo : moonMode || panMode || nightMode || nativeLensesOnly { return .physical }
        return .virtual
    }

    private static func cinematicDevice(_ position: AVCaptureDevice.Position, _ type: AVCaptureDevice.DeviceType) -> AVCaptureDevice? {
        guard #available(iOS 26.0, *), let d = AVCaptureDevice.default(type, for: .video, position: position),
              d.formats.contains(where: { $0.isCinematicVideoCaptureSupported }) else { return nil }
        return d
    }

    /// iOS offers its own Cinematic also for the tele lens.
    private static let nativeTeleCinematic = cinematicDevice(.back, .builtInDualCamera) != nil

    /// Cinematic at 3x: Serene blurs the picture itself, with the distances measured by wide + tele.
    private func isSoftCine(_ d: AVCaptureDevice?) -> Bool {
        rig == .cinematic && d?.deviceType == .builtInDualCamera && !Self.nativeTeleCinematic
    }

    /// 1x, and 3x where the tele camera supports it too.
    private var lidarFailed = false

    private func depthStops(cinematic: Bool) -> [Stop] {
        func device(_ t: AVCaptureDevice.DeviceType) -> AVCaptureDevice? {
            cinematic && !(t == .builtInDualCamera && !Self.nativeTeleCinematic) ? Self.cinematicDevice(position, t) : AVCaptureDevice.default(t, for: .video, position: position)
        }
        if position == .front {
            guard let d = device(.builtInTrueDepthCamera) else { return [] }
            return d.maxAvailableVideoZoomFactor >= 1.25
                ? [Stop(mult: 0.8, device: d, factor: 1), Stop(mult: 1, device: d, factor: 1.25)]
                : [Stop(mult: 1, device: d, factor: 1)]
        }
        var out: [Stop] = []
        // LiDAR measures distances itself (up to about 5 m, also in the dark); two lenses only estimate them.
        if !cinematic, !lidarFailed, let d = device(.builtInLiDARDepthCamera) {
            out.append(Stop(mult: 1, device: d, factor: 1))
        } else if let d = device(.builtInDualWideCamera) {
            out.append(Stop(mult: 1, device: d, factor: d.virtualDeviceSwitchOverVideoZoomFactors.first.map { CGFloat(truncating: $0) } ?? 2))
        }
        if !(cinematic && out.isEmpty), let d = device(.builtInDualCamera), let f = d.virtualDeviceSwitchOverVideoZoomFactors.first.map({ CGFloat(truncating: $0) }) {
            out.append(Stop(mult: out.isEmpty ? 1 : f.rounded(), device: d, factor: out.isEmpty ? 1 : f))
        }
        return out
    }

    /// The set of cameras changes (manual, Portrait, Cinematic…): one covered switch. Not while recording.
    private func rebuildRig() {
        if batching { rigChanged = true; return }
        let mode = captureMode
        sessionQueue.async {
            guard self.configured, !self.dualOn, !self.recordingNow else { return }
            self.switchMode(mode, keepZoom: true)
        }
    }

    /// The camera itself blurs the background and pulls focus (iOS 26 Cinematic).
    private var isCine: Bool {
        guard !dualOn, #available(iOS 26.0, *) else { return false }
        return currentInput?.isCinematicVideoCaptureEnabled ?? false
    }

    private func applyAperture() {
        guard isCine, !recordingNow, #available(iOS 26.0, *), let input = currentInput else { return }
        let f = input.device.activeFormat
        guard f.minSimulatedAperture > 0 else { return }
        input.simulatedAperture = min(max(Float(aperture), f.minSimulatedAperture), f.maxSimulatedAperture)
    }

    /// Faces for exposure. Cinematic refuses a metadata output with other types, so it leaves the session then.
    private func syncMetadata() {
        if isCine || (rig == .cinematic && !isSoftCine(device)) {
            if session.outputs.contains(metadataOutput) { session.removeOutput(metadataOutput) }
            return
        }
        if !session.outputs.contains(metadataOutput), session.canAddOutput(metadataOutput) { session.addOutput(metadataOutput) }
        if session.outputs.contains(metadataOutput), metadataOutput.availableMetadataObjectTypes.contains(.face) {
            metadataOutput.metadataObjectTypes = [.face]
        }
    }

    // MARK: Colour lock + anti-flicker (sessionQueue)
    private func setColorLock(_ on: Bool) {
        colorLockOn = on
        guard let d = device, (try? d.lockForConfiguration()) != nil else { return }
        defer { d.unlockForConfiguration() }
        if on {
            if d.exposureMode != .custom, d.isExposureModeSupported(.locked) { d.exposureMode = .locked }
            if d.isWhiteBalanceModeSupported(.locked) { d.whiteBalanceMode = .locked }
        } else {
            var manualExposure = false, manualWB = false
            DispatchQueue.main.sync {
                manualExposure = self.manualISO != nil || self.manualShutter != nil
                manualWB = self.manualKelvin != nil
            }
            if !manualExposure, flickerTimer == nil, d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
            if !manualWB, d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { d.whiteBalanceMode = .continuousAutoWhiteBalance }
        }
    }

    /// A new lens starts on auto: let it settle, then lock again.
    private func relockColor() {
        guard colorLockOn else { return }
        colorLockOn = false
        sessionQueue.asyncAfter(deadline: .now() + 0.9) {
            var want = false
            DispatchQueue.main.sync { want = self.colorLock }
            if want { self.setColorLock(true) }
        }
    }

    private func updateFlickerLoop() {
        let want = antiFlicker && captureMode == .video && rig == .physical && !dualOn
        if !want {
            guard flickerTimer != nil else { return }
            flickerTimer?.cancel()
            flickerTimer = nil
            applyManualExposure()       // back to auto, or to what is set by hand
            return
        }
        guard flickerTimer == nil else { return }
        flickerBright = false
        let t = DispatchSource.makeTimerSource(queue: sessionQueue)
        t.schedule(deadline: .now() + 0.4, repeating: 0.1)
        t.setEventHandler { [weak self] in self?.flickerTick() }
        flickerTimer = t
        t.resume()
    }

    // MARK: Panning exposure (sessionQueue)
    private var panTimer: DispatchSourceTimer?

    private func updatePanLoop() {
        let want = panMode && captureMode == .photo && rig == .physical && !dualOn
        if !want {
            guard panTimer != nil else { return }
            panTimer?.cancel()
            panTimer = nil
            applyManualExposure()
            return
        }
        guard panTimer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: sessionQueue)
        t.schedule(deadline: .now() + 0.4, repeating: 0.15)
        t.setEventHandler { [weak self] in self?.panTick() }
        panTimer = t
        t.resume()
    }

    /// The shutter stays slow, ISO follows the light. Only in bright light the shutter has to get faster.
    private func panTick() {
        guard session.isRunning, let d = device, d.isExposureModeSupported(.custom), (try? d.lockForConfiguration()) != nil else { return }
        defer { d.unlockForConfiguration() }
        let f = d.activeFormat, now = CMTimeGetSeconds(d.exposureDuration)
        guard now.isFinite, now > 0 else { return }
        let wish = Self.panShutters[min(max(panLevel, 0), Self.panShutters.count - 1)]
        let off = d.exposureMode == .custom ? max(min(Double(d.exposureTargetOffset - exposureBias) * 0.6, 1.5), -1.5) : 0
        let need = now * Double(d.iso) * pow(2, -off)
        let dur = min(max(min(wish, need / Double(f.minISO)), CMTimeGetSeconds(f.minExposureDuration)), CMTimeGetSeconds(f.maxExposureDuration))
        let iso = min(max(Float(need / dur), f.minISO), f.maxISO)
        let bright = dur < wish * 0.7
        DispatchQueue.main.async { if self.panTooBright != bright { self.panTooBright = bright } }
        if d.exposureMode == .custom && abs(off) < 0.06 && abs(now - dur) < dur * 0.03 { return }
        d.setExposureModeCustom(duration: CMTime(seconds: dur, preferredTimescale: 1_000_000), iso: iso, completionHandler: nil)
    }

    // MARK: Silhouette
    private func exposeForSky() {
        guard let frame = latestFrame, !moonMode, !panMode else { silhouette = false; return }
        rescueToken += 1
        userFocusAt = .distantFuture        // faces don't change the exposure meanwhile
        let front = mainIsFront
        meterQueue.async {
            // The brightest broad area, not a single lamp.
            let e = frame.extent, w = 48, h = max(Int(48 * e.height / max(e.width, 1)), 16)
            let small = Portrait.fit(frame.applyingGaussianBlur(sigma: Double(e.width) / 60).cropped(to: e), to: CGRect(x: 0, y: 0, width: w, height: h))
            var px = [UInt8](repeating: 0, count: w * h * 4)
            self.processingContext.render(small, toBitmap: &px, rowBytes: w * 4, bounds: CGRect(x: 0, y: 0, width: w, height: h),
                                          format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            let n = 4
            var best = (value: -1.0, x: w / 2, y: h / 4)
            for y in stride(from: n, to: h - n, by: 2) {
                for x in stride(from: n, to: w - n, by: 2) {
                    var v: [Int] = []
                    for j in -n...n { for i in -n...n { v.append(Int(px[((y + j) * w + x + i) * 4 + 1])) } }
                    v.sort()
                    let value = Double(v[v.count / 4]) * (1.1 - 0.4 * Double(y) / Double(h))
                    if value > best.value { best = (value, x, y) }
                }
            }
            let u = CGPoint(x: (Double(best.x) + 0.5) / Double(w), y: (Double(best.y) + 0.5) / Double(h))
            let point = front ? CGPoint(x: u.y, y: u.x) : CGPoint(x: u.y, y: 1 - u.x)
            self.sessionQueue.async {
                guard let d = self.device, (try? d.lockForConfiguration()) != nil else { return }
                if d.isExposurePointOfInterestSupported, d.isExposureModeSupported(.continuousAutoExposure) {
                    d.exposurePointOfInterest = point
                    d.exposureMode = .continuousAutoExposure
                }
                let b = max(-0.3, d.minExposureTargetBias)
                d.setExposureTargetBias(b, completionHandler: nil)
                d.unlockForConfiguration()
                DispatchQueue.main.async { self.exposureBias = b; self.aeafLocked = false }
            }
        }
    }

    // MARK: 3x video: a fast shutter (sessionQueue)
    private var teleTimer: DispatchSourceTimer?

    /// Every step smears a 3x picture, and a steadied smear looks like trembling. 1/100 fits lamps at 50 Hz too.
    /// In the dark the camera gets its light back.
    private func updateTeleShutter() {
        let want = captureMode == .video && rig == .physical && !dualOn && !antiFlicker
        if !want {
            guard teleTimer != nil else { return }
            teleTimer?.cancel()
            teleTimer = nil
            if let d = device, abs(CMTimeGetSeconds(d.activeMaxExposureDuration) - 0.01) < 0.0005, (try? d.lockForConfiguration()) != nil {
                d.activeMaxExposureDuration = .invalid
                d.unlockForConfiguration()
            }
            return
        }
        guard teleTimer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: sessionQueue)
        t.schedule(deadline: .now() + 0.4, repeating: 0.5)
        t.setEventHandler { [weak self] in self?.teleTick() }
        teleTimer = t
        t.resume()
    }

    private func teleTick() {
        guard session.isRunning, let d = device, d.deviceType == .builtInTelephotoCamera,
              d.exposureMode == .continuousAutoExposure else { return }
        let fast = CMTime(value: 1, timescale: 100), f = d.activeFormat
        guard f.minExposureDuration < fast, f.maxExposureDuration > fast else { return }
        let now = CMTimeGetSeconds(d.exposureDuration), limited = abs(CMTimeGetSeconds(d.activeMaxExposureDuration) - 0.01) < 0.0005
        // How much gain the fast shutter needs, compared with what the sensor has.
        let gain = Double(d.iso) * now / 0.01 / Double(f.maxISO)
        let next: CMTime
        if limited { if gain > 0.6 || (d.exposureTargetOffset < -0.7 && now > 0.0095) { next = .invalid } else { return } }
        else if gain < 0.35, d.exposureTargetOffset > -0.4 { next = fast } else { return }
        guard (try? d.lockForConfiguration()) != nil else { return }
        d.activeMaxExposureDuration = next
        d.unlockForConfiguration()
    }

    // MARK: Moon exposure (sessionQueue)
    private var moonTimer: DispatchSourceTimer?
    private weak var moonDevice: AVCaptureDevice?
    private var moonHold = false
    private var moonPoint = CGPoint.zero
    private var moonLight = 0.0          // shutter × ISO

    private func updateMoonLoop() {
        let want = moonMode && captureMode == .photo && rig == .physical && !dualOn
        if !want {
            guard moonTimer != nil else { return }
            moonTimer?.cancel()
            moonTimer = nil
            if let d = moonDevice, (try? d.lockForConfiguration()) != nil {
                if d.isAutoFocusRangeRestrictionSupported { d.autoFocusRangeRestriction = .none }
                if d.isFocusPointOfInterestSupported { d.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5) }
                if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
                if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
                if d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { d.whiteBalanceMode = .continuousAutoWhiteBalance }
                d.unlockForConfiguration()
            }
            applyManualExposure(); applyManualWhiteBalance()
            return
        }
        guard moonTimer == nil else { return }
        moonHold = false
        moonLight = 0
        moonPoint = .zero
        let t = DispatchSource.makeTimerSource(queue: sessionQueue)
        t.schedule(deadline: .now() + 0.3, repeating: 0.22)
        t.setEventHandler { [weak self] in self?.moonTick() }
        moonTimer = t
        t.resume()
    }

    /// Exposes for the moon only, whatever is around it.
    private func moonTick() {
        guard !moonHold, session.isRunning, let d = device, d.isExposureModeSupported(.custom), let frame = latestFrame else { return }
        // Small copy of the picture, as bright as it looks.
        let e = frame.extent, w = 192, h = max(Int(192 * e.height / max(e.width, 1)), 16)
        let small = Portrait.fit(frame.applyingGaussianBlur(sigma: Double(e.width) / 192 / 3).cropped(to: e), to: CGRect(x: 0, y: 0, width: w, height: h))
        var px = [UInt8](repeating: 0, count: w * h * 4)
        processingContext.render(small, toBitmap: &px, rowBytes: w * 4, bounds: CGRect(x: 0, y: 0, width: w, height: h),
                                 format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        var lum = [Float](repeating: 0, count: w * h)
        for i in 0..<lum.count { lum[i] = (Float(px[i * 4]) + 2 * Float(px[i * 4 + 1]) + Float(px[i * 4 + 2])) / 1020 }
        let spot = MoonFinder.find(lum, w, h, keep: 0.6).flatMap { $0.radius < Double(w) * 0.42 && $0.level > 0.12 ? $0 : nil }

        guard (try? d.lockForConfiguration()) != nil else { return }
        defer { d.unlockForConfiguration() }
        let f = d.activeFormat
        if moonDevice !== d {
            moonDevice = d
            moonLight = 0
            if d.isAutoFocusRangeRestrictionSupported { d.autoFocusRangeRestriction = .far }
            if d.isLockingWhiteBalanceWithCustomDeviceGainsSupported {
                var g = d.deviceWhiteBalanceGains(for: .init(temperature: 5000, tint: 0))
                let m = d.maxWhiteBalanceGain
                g.redGain = min(max(g.redGain, 1), m); g.greenGain = min(max(g.greenGain, 1), m); g.blueGain = min(max(g.blueGain, 1), m)
                d.setWhiteBalanceModeLocked(with: g, completionHandler: nil)
            }
        }
        let target = min(max(0.55 * pow(2, exposureBias * 0.35), 0.25), 0.85)
        if moonLight == 0 { moonLight = Double(f.minISO) / 125 }
        else if let s = spot {
            var k = s.level > 0.95 ? 0.35 : Double(pow(target / s.level, 2.2))
            k = min(max(k, 0.2), 2.5)
            if abs(k - 1) > 0.08 { moonLight *= pow(k, 0.7) }
        } else { moonLight *= 1.7 }
        // Fast shutter first (hands shake), then ISO, a slower shutter last.
        let minISO = Double(f.minISO), maxISO = min(Double(f.maxISO), 800)
        moonLight = min(max(moonLight, minISO / 4000), maxISO / 50)
        var dur = min(max(moonLight / minISO, 1.0 / 4000), 1.0 / 160)
        var iso = moonLight / dur
        if iso > maxISO { iso = maxISO; dur = min(moonLight / iso, 1.0 / 50) }
        iso = min(max(iso, minISO), maxISO)
        d.setExposureModeCustom(duration: CMTime(seconds: dur, preferredTimescale: 1_000_000), iso: Float(iso), completionHandler: nil)

        if let s = spot, d.isFocusPointOfInterestSupported {
            // Focus on the moon itself.
            let p = CGPoint(x: s.y / Double(h), y: 1 - s.x / Double(w))
            if hypot(p.x - moonPoint.x, p.y - moonPoint.y) > 0.08, d.isFocusModeSupported(.continuousAutoFocus) {
                moonPoint = p
                d.focusPointOfInterest = p
                d.focusMode = .continuousAutoFocus
            }
        }
        let ok = spot.map { $0.level > target * 0.75 && $0.level < 0.95 && $0.around < 0.3 && !$0.cut } ?? false
        DispatchQueue.main.async {
            if self.moonFound != ok { self.moonFound = ok }
            self.liveISO = Float(iso)
            self.liveShutter = dur
        }
    }

    /// Auto exposure of our own: the shutter only takes multiples of a lamp's half cycle, ISO does the rest.
    private func flickerTick() {
        guard !colorLockOn, manualISO == nil, manualShutter == nil, !aeafLocked,
              let d = device, d.isExposureModeSupported(.custom), (try? d.lockForConfiguration()) != nil else { return }
        defer { d.unlockForConfiguration() }
        let f = d.activeFormat
        let now = CMTimeGetSeconds(d.exposureDuration)
        let slow = CMTimeGetSeconds(d.activeVideoMaxFrameDuration) >= 1.0 / 50 ? 1.0 / 50 : 1.0 / 100
        guard now.isFinite, now > 0 else { return }
        if flickerBright {
            // Daylight: shorter than 1/100 is needed, lamps don't matter. Come back when it gets darker.
            if now < 1.0 / 105 || d.iso <= f.minISO * 1.2 { return }
            flickerBright = false
        }
        // Light needed (shutter × ISO), corrected by what the meter says.
        let off = Double(d.exposureTargetOffset)
        let step = d.exposureMode == .custom ? max(min(off * 0.45, 1), -1) : 0
        let need = now * Double(d.iso) * pow(2, -step)
        var dur = slow
        if need / dur < Double(f.minISO) { dur = 1.0 / 100 }
        if need / dur < Double(f.minISO) * 0.8 {
            flickerBright = true
            if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
            return
        }
        if d.exposureMode == .custom && abs(off) < 0.07 && abs(now - dur) < 0.0005 { return }
        let iso = min(max(Float(need / dur), f.minISO), f.maxISO)
        d.setExposureModeCustom(duration: CMTime(seconds: dur, preferredTimescale: 1_000_000), iso: iso, completionHandler: nil)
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
        relockColor()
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
            (depthOutput.connection(with: .depthData), front),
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
            // Serene's own Cinematic: the picture has to stay exactly on its distance map.
            let shake = captureMode == .video && steady != .off && !isSoftCine(device) && !session.outputs.contains(recordOutput)
            c.preferredVideoStabilizationMode = shake ? .standard : .off
        }
        if let c = recordOutput.connection(with: .video), c.isVideoStabilizationSupported, let d = device {
            c.preferredVideoStabilizationMode = Self.stabilization(steady, d.activeFormat)
        }
    }

    private static func stabilization(_ s: Steady, _ f: AVCaptureDevice.Format) -> AVCaptureVideoStabilizationMode {
        switch s {
        case .off: return .off
        case .natural: return f.isVideoStabilizationModeSupported(.standard) ? .standard : .off
        case .strong: return bestStabilization(f)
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
        guard !isRecording || dualLive else { return }
        if dualLive {
            guard !dualHolding else { return }
            let swapped = !dualSwapped
            dualSwapped = swapped
            sessionQueue.async { self.focusDual(onFront: swapped) }
            return
        }
        if moonMode { moonMode = false }
        if silhouette { silhouette = false }
        position = position == .back ? .front : .back
        portraitFocus = nil
        lock.lock(); _focusAt = nil; _target = nil; _focusToken += 1; _outline = nil; _depth = nil; lock.unlock()
        let mode = captureMode
        sessionQueue.async { self.switchMode(mode) }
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
            // Single lenses don't change under the fingers; now the right one takes over.
            if self.rig != .virtual, !self.recordingNow, !self.dualOn { self.applyTotalZoom(self.totalZoom) }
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
        let frameStyle = (zoomStyle == .frame || moonMode) && captureMode == .photo && !dualOn
        let animate = move == .glide     // the frame itself always follows the fingers directly
        var move = move

        // Which lens: native lenses don't switch while pinching (switching swaps cameras).
        var stop = stops.last(where: { $0.mult <= z + 0.001 }) ?? stops[0]
        if (rig != .virtual && pinching) || recordingNow, let cur = stops.last(where: { $0.device.uniqueID == device?.uniqueID && $0.mult <= z + 0.001 })
            ?? stops.first(where: { $0.device.uniqueID == device?.uniqueID }) {
            // (Also never in the middle of a recording: another camera would mean a cut.)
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
            if captureMode == .video {
                applyVideoFormat(stop.device)
                fixConnections()
                readManualRanges(stop.device)
            }
            session.commitConfiguration()
            enableCinematicIfNeeded()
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
        } else if device.isVirtualDevice && rig == .virtual {
            deviceZoom = z * oneXFactor
        } else {
            deviceZoom = stop.factor * z / stop.mult
        }
        if rig != .virtual { oneXFactor = stop.factor / stop.mult }
        deviceZoom = min(max(deviceZoom, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
        if isCine, #available(iOS 26.0, *) {
            let f = device.activeFormat
            deviceZoom = min(max(deviceZoom, f.videoMinZoomFactorForCinematicVideo), max(f.videoMaxZoomFactorForCinematicVideo, f.videoMinZoomFactorForCinematicVideo))
            z = deviceZoom * stop.mult / stop.factor
        }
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
        guard configured, !dualOn else { return }
        guard DualCamera.isSupported else {
            if captureMode == .video { DispatchQueue.main.async { self.dualMode = false; self.toast = L("This iPhone can't film with both cameras") } }
            return
        }
        flickerTimer?.cancel()
        flickerTimer = nil
        moonTimer?.cancel()
        moonTimer = nil
        panTimer?.cancel()
        panTimer = nil
        _ = pendingPhotos.wait(timeout: .now() + 3)
        session.stopRunning()
        // Always a fresh one: the normal camera changes the formats in between, and a session with formats
        // that don't allow two cameras refuses to run (this is why Dual only worked the first time).
        let d = DualCamera()
        d.onFrame = { [weak self] isFront, image, time in
            guard let self else { return }
            self.lock.lock()
            if isFront { self._dualFront = image } else { self._dualBack = image }
            let isMain = isFront == self._dualFlip
            if isMain { self._frameSerial &+= 1 }
            let small = self._dualFlip ? self._dualBack : self._dualFront
            let film = self._recording && isMain && self._dualQueued < 3
            if film { self._dualQueued += 1 }
            self.lock.unlock()
            guard film else { return }
            self.videoQueue.async {
                self.recordDual(main: image, small: small, mainIsFront: isFront, time: time)
                self.lock.lock(); self._dualQueued -= 1; self.lock.unlock()
            }
        }
        d.onAudio = { [weak self] sample in self?.videoQueue.async { self?.collectAudio(sample) } }
        guard d.configure(), d.start(), d.back != nil else {
            d.stop()
            let why = d.problem
            restoreAfterDual()
            session.startRunning()
            DispatchQueue.main.async {
                if self.captureMode == .video {
                    self.dualMode = false
                    self.toast = LF("Dual video didn't start (%@)", why)
                } else {
                    self.toast = LF("Dual live didn't start (%@). Back first, then front.", why)
                }
            }
            return
        }
        d.setAudio(captureMode == .video)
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
            if self.isRecording { self.stopRecording() }
            if !again && self.captureMode == .video { self.dualMode = false }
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
        switchMode(captureMode)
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
        applyCaptureMode(captureMode)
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
    private var rescueToken = 0

    /// A lamp or a sign in the dark: the camera's own metering takes in the dark around it and burns it out.
    /// Looks at the tapped spot and lowers the exposure until it has detail again.
    private func rescueHighlights(at p: CGPoint, token: Int, left: Int = 10, bias: Float = 0) {
        DispatchQueue.main.asyncAfter(deadline: .now() + (left == 10 ? 0.6 : 0.25)) { [weak self] in
            guard let self, token == self.rescueToken, left > 0, !self.aeafLocked, abs(self.exposureBias - bias) < 0.05,
                  let frame = self.latestFrame else { return }
            self.meterQueue.async {
                let burnt = self.burntShare(frame, at: p)
                DispatchQueue.main.async {
                    guard token == self.rescueToken, burnt > 0.12, bias > -5.9 else { return }
                    let next = max(bias - (burnt > 0.4 ? 1 : 0.5), -6)
                    self.sessionQueue.async {
                        guard let d = self.device, d.exposureMode != .custom, (try? d.lockForConfiguration()) != nil else { return }
                        let b = max(next, d.minExposureTargetBias)
                        d.setExposureTargetBias(b, completionHandler: nil)
                        d.unlockForConfiguration()
                        DispatchQueue.main.async {
                            self.exposureBias = b
                            if b == next { self.rescueHighlights(at: p, token: token, left: left - 1, bias: b) }
                        }
                    }
                }
            }
        }
    }

    private let meterQueue = DispatchQueue(label: "serene.meter", qos: .userInitiated)

    /// Share of pure white in a small square around an upright point.
    private func burntShare(_ frame: CIImage, at p: CGPoint) -> Double {
        let e = frame.extent, side = e.width * 0.09, n = 24
        let c = CGPoint(x: e.minX + p.x * e.width, y: e.maxY - p.y * e.height)
        let box = CGRect(x: c.x - side / 2, y: c.y - side / 2, width: side, height: side).intersection(e)
        guard box.width > 4, box.height > 4 else { return 0 }
        let small = Portrait.fit(frame.cropped(to: box), to: CGRect(x: 0, y: 0, width: n, height: n))
        var px = [UInt8](repeating: 0, count: n * n * 4)
        processingContext.render(small, toBitmap: &px, rowBytes: n * 4, bounds: CGRect(x: 0, y: 0, width: n, height: n),
                                 format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        var white = 0
        for i in 0..<(n * n) where min(px[i * 4], px[i * 4 + 1], px[i * 4 + 2]) > 244 { white += 1 }
        return Double(white) / Double(n * n)
    }

    /// Tap: focus + expose at a point (continuous), resets lock and bias.
    func focus(at devicePoint: CGPoint) {
        guard !moonMode else { return }
        if silhouette { silhouette = false }
        userFocusAt = Date()
        rescueToken += 1
        if !panMode && !colorLock && !antiFlicker && manualISO == nil && manualShutter == nil {
            let up = mainIsFront ? CGPoint(x: devicePoint.y, y: devicePoint.x) : CGPoint(x: 1 - devicePoint.y, y: devicePoint.x)
            rescueHighlights(at: up, token: rescueToken)
        }
        let byHand = manualISO != nil || manualShutter != nil, focusByHand = manualFocus != nil
        sessionQueue.async {
            guard let device = self.device, (try? device.lockForConfiguration()) != nil else { return }
            if self.isCine {
                // Cinematic pulls focus itself; changing the focus mode is forbidden there.
                if #available(iOS 26.0, *) { device.setCinematicVideoTrackingFocus(at: devicePoint, focusMode: .strong) }
            } else if device.isFocusPointOfInterestSupported, !focusByHand {
                device.focusPointOfInterest = devicePoint
                if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
            }
            let keep = self.colorLockOn || byHand || self.panTimer != nil
            if device.isExposurePointOfInterestSupported, !keep {
                device.exposurePointOfInterest = devicePoint
                if self.flickerTimer == nil || self.flickerBright, device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                }
            }
            if !keep { device.setExposureTargetBias(0, completionHandler: nil) }
            device.unlockForConfiguration()
            DispatchQueue.main.async {
                self.aeafLocked = false
                if !keep { self.exposureBias = 0 }
            }
        }
    }

    /// Long press: focus + expose at a point, then lock both.
    func lockFocusExposure(at devicePoint: CGPoint) {
        guard !moonMode else { return }
        rescueToken += 1
        sessionQueue.async {
            guard let device = self.device, (try? device.lockForConfiguration()) != nil else { return }
            if self.isCine {
                if #available(iOS 26.0, *) { device.setCinematicVideoFixedFocus(at: devicePoint, focusMode: .strong) }
            } else if device.isFocusPointOfInterestSupported {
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
            if !self.isCine, device.isFocusModeSupported(.locked) { device.focusMode = .locked }
            if device.isExposureModeSupported(.locked) { device.exposureMode = .locked }
            device.unlockForConfiguration()
            DispatchQueue.main.async { self.aeafLocked = true }
        }
    }

    /// Cinematic: let the camera choose the subject again.
    func autoCinematicFocus() {
        sessionQueue.async {
            guard self.isCine, #available(iOS 26.0, *), let d = self.device, (try? d.lockForConfiguration()) != nil else { return }
            d.setCinematicVideoTrackingFocus(at: CGPoint(x: 0.5, y: 0.5), focusMode: .weak)
            d.unlockForConfiguration()
        }
    }

    /// Portrait: which spot stays sharp (upright portrait frame, 0…1 from the top-left); nil = automatic.
    func setPortraitFocus(_ p: CGPoint?) {
        portraitFocus = p
        lock.lock(); _focusAt = p; _target = p; _focusToken += 1; _depthFocus = 0; lock.unlock()
    }

    /// Vertical drag: exposure compensation (up = brighter).
    func dragExposure(deltaY: CGFloat, began: Bool) {
        if began { biasStart = exposureBias; rescueToken += 1 }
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
        rescueToken += 1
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

    func resetExposure(centre: Bool = false) {
        if centre { userFocusAt = .distantPast }
        sessionQueue.async {
            guard let device = self.device, (try? device.lockForConfiguration()) != nil else { return }
            if centre, device.isExposurePointOfInterestSupported, device.exposureMode != .custom,
               device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposurePointOfInterest = CGPoint(x: 0.5, y: 0.5)
                device.exposureMode = .continuousAutoExposure
            }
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
        if dualMode && !dualLive { dualMode = false }
        if dualHolding { retakeDual() }
        captureMode = mode
        cancelCountdown()
        if dualLive {
            // Both cameras keep running; video only adds the microphone.
            let go = {
                self.sessionQueue.async {
                    // Dual may just have been switched off as well.
                    if self.dualOn { self.dual?.setAudio(mode == .video) } else { self.switchMode(mode) }
                }
            }
            if mode == .video && AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                AVCaptureDevice.requestAccess(for: .audio) { _ in _ = go() }
            } else { _ = go() }
            return
        }
        if mode == .video && AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                self.sessionQueue.async { self.switchMode(mode) }
            }
        } else {
            sessionQueue.async { self.switchMode(mode) }
        }
    }

    /// Which microphone films use.
    @Published var mic = MicRoute.saved {
        didSet {
            guard mic != oldValue else { return }
            MicRoute.saved = mic
            sessionQueue.async {
                if self.dualOn {
                    guard self.captureMode == .video, !self.wantsRecordingSnapshot() else { return }
                    self.dual?.setAudio(false); self.dual?.setAudio(true)
                    return
                }
                guard self.captureMode == .video, let a = self.audioInput, !self.wantsRecordingSnapshot() else { return }
                self.session.beginConfiguration()
                self.session.removeInput(a)
                self.audioInput = nil
                _ = MicRoute.apply(to: self.session, problem: { m in DispatchQueue.main.async { self.toast = m } })
                if let m = AVCaptureDevice.default(for: .audio), let i = try? AVCaptureDeviceInput(device: m), self.session.canAddInput(i) {
                    self.session.addInput(i)
                    self.audioInput = i
                }
                self.session.commitConfiguration()
            }
        }
    }

    private func reapplyVideoConfig() {
        sessionQueue.async {
            if self.captureMode == .video && !self.wantsRecordingSnapshot() { self.switchMode(.video, keepZoom: true) }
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
        drainRecording()
        session.beginConfiguration()
        if mode == .video {
            // The format is chosen below; no preset in between.
            if session.canSetSessionPreset(.inputPriority) { session.sessionPreset = .inputPriority }
            if audioInput == nil, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
               let mic = AVCaptureDevice.default(for: .audio), MicRoute.apply(to: session, problem: { m in DispatchQueue.main.async { self.toast = m } }),
               let input = try? AVCaptureDeviceInput(device: mic), session.canAddInput(input) {
                session.addInput(input)
                audioInput = input
            }
            if !session.outputs.contains(audioOutput), session.canAddOutput(audioOutput) {
                session.addOutput(audioOutput)
            }
            // A second output only for strong stabilisation, which delays its pictures too much for a viewfinder.
            // Two stabilised outputs at once can bring down the camera service of iOS (the viewfinder freezes).
            if rig == .cinematic || steady != .strong {
                if session.outputs.contains(recordOutput) { session.removeOutput(recordOutput) }
            } else if !session.outputs.contains(recordOutput), session.canAddOutput(recordOutput) {
                session.addOutput(recordOutput)
            }
        } else {
            if session.outputs.contains(recordOutput) { session.removeOutput(recordOutput) }
            if let a = audioInput { session.removeInput(a); audioInput = nil }
            if session.outputs.contains(audioOutput) { session.removeOutput(audioOutput) }
            meter.reset()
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
        if mode == .video, let d = device { readManualRanges(d) }
    }

    /// Mode change; also swaps between separate lenses (photo) and the seamless multi-camera (video).
    private func switchMode(_ mode: CaptureMode, keepZoom: Bool = false) {
        guard configured, !dualOn else { return }
        _ = pendingPhotos.wait(timeout: .now() + 3)
        // One single change of the camera instead of several restarts; the last picture covers it.
        lens.begin(from: latestFrame, ratio: 1)
        lock.lock(); _depth = nil; _outline = nil; lock.unlock()
        session.beginConfiguration()
        if isCine, #available(iOS 26.0, *) { currentInput?.isCinematicVideoCaptureEnabled = false }
        removeDepthOutput()
        if mode == .video { configureDepth() }     // photo depth and Cinematic don't go together
        rig = wantedRig()
        if mode == .photo { applyCaptureMode(mode) }
        setupLenses(keepZoom: keepZoom)
        syncMetadata()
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
            readManualRanges(d)
        }
        enableCinematicIfNeeded()
        applyTotalZoom(totalZoom)
        updateFlickerLoop()
        updateTeleShutter()
        updateMoonLoop()
        updatePanLoop()
        relockColor()
        lens.switched()
    }

    /// Some configurations only allow Cinematic after the change is through; second try, then give up openly.
    private func enableCinematicIfNeeded() {
        guard rig == .cinematic, !isCine, !isSoftCine(device), #available(iOS 26.0, *), let input = currentInput else { return }
        session.beginConfiguration()
        syncMetadata()
        if input.isCinematicVideoCaptureSupported { input.isCinematicVideoCaptureEnabled = true }
        session.commitConfiguration()
        if isCine { applyAperture(); return }
        DispatchQueue.main.async {
            self.toast = L("Cinematic isn't available with this camera")
            self.bokehVideo = false
        }
    }

    private var videoFormat: AVCaptureDevice.Format?

    /// Picks a camera format with the wanted resolution and frame rate (1080p/4K, 24/30/60).
    private func applyVideoFormat(_ d: AVCaptureDevice) {
        if isSoftCine(d) { applySoftCinematicFormat(d); return }
        if rig == .cinematic, #available(iOS 26.0, *) {
            applyCinematicFormat(d)
            return
        }
        let fps = Double(cinematic ? 24 : videoFPS)
        let target: (Int32, Int32) = video4K ? (3840, 2160) : (1920, 1080)
        func matches(_ f: AVCaptureDevice.Format, _ size: (Int32, Int32)) -> Bool {
            let dims = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            let sub = CMFormatDescriptionGetMediaSubType(f.formatDescription)
            let ok420 = sub == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || sub == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            return dims.width == size.0 && dims.height == size.1 && ok420 &&
                f.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= fps && fps <= $0.maxFrameRate }
        }
        // Of the formats that fit, take the one with the wanted stabilisation (then the widest view).
        func best(_ size: (Int32, Int32)) -> AVCaptureDevice.Format? {
            d.formats.filter { matches($0, size) }.max {
                (Self.stabilization(steady, $0).rawValue, $0.videoFieldOfView)
                    < (Self.stabilization(steady, $1).rawValue, $1.videoFieldOfView)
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
            // Focus glides instead of snapping back and forth while walking.
            if d.isSmoothAutoFocusSupported { d.isSmoothAutoFocusEnabled = true }
        } else {
            DispatchQueue.main.async { self.toast = LF("%d fps is not available at this resolution", Int(fps)) }
        }
        d.unlockForConfiguration()
    }

    /// 1080p with a distance map for every frame.
    private func applySoftCinematicFormat(_ d: AVCaptureDevice) {
        let fps = cinematic ? 24.0 : 30.0
        func width(_ f: AVCaptureDevice.Format) -> Int32 { CMVideoFormatDescriptionGetDimensions(f.formatDescription).width }
        let usable = d.formats.filter { f in
            let dims = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            let sub = CMFormatDescriptionGetMediaSubType(f.formatDescription)
            return dims.width == 1920 && dims.height == 1080 && !f.supportedDepthDataFormats.isEmpty
                && (sub == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || sub == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
                && f.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= fps && fps <= $0.maxFrameRate }
        }
        guard let f = usable.first, (try? d.lockForConfiguration()) != nil else {
            DispatchQueue.main.async { self.toast = L("Cinematic isn't available with this camera") }
            return
        }
        videoFormat = f
        d.activeFormat = f
        if let depth = f.supportedDepthDataFormats.filter({ width($0) <= 640 }).max(by: { width($0) < width($1) }) {
            d.activeDepthDataFormat = depth
        }
        let t = CMTime(value: 1, timescale: CMTimeScale(fps))
        d.activeVideoMinFrameDuration = t
        d.activeVideoMaxFrameDuration = t
        d.unlockForConfiguration()
        syncMetadata()
        configureDepth()
    }

    @available(iOS 26.0, *)
    private func applyCinematicFormat(_ d: AVCaptureDevice) {
        func width(_ f: AVCaptureDevice.Format) -> Int32 { CMVideoFormatDescriptionGetDimensions(f.formatDescription).width }
        let usable = d.formats.filter { f in
            let sub = CMFormatDescriptionGetMediaSubType(f.formatDescription)
            return f.isCinematicVideoCaptureSupported
                && (sub == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || sub == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
        }
        let want: Int32 = video4K ? 3840 : 1920
        guard let f = usable.first(where: { width($0) == want }) ?? usable.first(where: { width($0) == 1920 }) ?? usable.first,
              (try? d.lockForConfiguration()) != nil else { return }
        videoFormat = f
        d.activeFormat = f
        var fps = cinematic ? 24.0 : 30.0
        if let r = f.videoFrameRateRangeForCinematicVideo { fps = min(max(fps, r.minFrameRate), r.maxFrameRate) }
        let t = CMTime(value: 1000, timescale: CMTimeScale((fps * 1000).rounded()))
        d.activeVideoMinFrameDuration = t
        d.activeVideoMaxFrameDuration = t
        d.unlockForConfiguration()
        syncMetadata()
        if let input = currentInput, input.device.uniqueID == d.uniqueID, input.isCinematicVideoCaptureSupported {
            input.isCinematicVideoCaptureEnabled = true
            applyAperture()
        }
    }

    private func resetFrameRate(_ d: AVCaptureDevice) {
        guard (try? d.lockForConfiguration()) != nil else { return }
        d.activeVideoMinFrameDuration = .invalid
        d.activeVideoMaxFrameDuration = .invalid
        if d.isSmoothAutoFocusSupported { d.isSmoothAutoFocusEnabled = false }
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
            angle = HoldAngle.next(x: g.x, y: g.y, current: angle)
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
        let fps = dualLive || rig == .cinematic ? 30 : cinematic ? 24 : videoFPS
        guard Storage.free > 300_000_000 else {
            isRecording = false
            toast = L("Storage is full, nothing can be recorded")
            return
        }
        lock.lock(); _recording = true; _filming = true; _dualQueued = 0; lock.unlock()
        startAutoZoom()
        if clipSeconds > 0 {
            let work = DispatchWorkItem { [weak self] in
                self?.stopRecording()
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            }
            clipWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(clipSeconds), execute: work)
        }
        // Dual: the pictures are mirrored one by one while they are put together.
        let unmirror = !dualLive && position == .front && !mirrorFront
        // A mirrored picture turns the same way as the screen; only the un-mirrored one turns the other way.
        let angle = unmirror ? outputAngle() : captureAngle
        let now = captureTime(), lookID = look.id, small = smallVideo
        recordTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.recordingSeconds += 1
            if self.recordingSeconds % 5 == 0 {
                self.updateMinutesLeft()
                if Storage.free < 200_000_000 {
                    self.stopRecording()
                    self.toast = L("Storage full: the recording was saved up to here")
                }
            }
        }
        videoQueue.async {
            self.finishRecording()      // a previous clip still waiting for its last frames
            self.recordStart = now
            self.recordEnd = nil
            self.recordLookID = lookID
            self.recordFrame = 0
            self.recordFPS = fps
            self.recordSmall = small
            self.dropped = 0
            self.dropReason = ""
            self.recordAngle = angle
            self.recordUnmirror = unmirror
            self.wantsRecording = true
            // Films rather wait than lose a picture; the viewfinder alone always takes the newest.
            self.videoOutput.alwaysDiscardsLateVideoFrames = false
            self.lock.lock(); self._filming = true; self.lock.unlock()
        }
    }

    /// Lets a clip that was just stopped get its last (delayed) pictures before the camera changes. sessionQueue.
    private func drainRecording() {
        var tries = 0
        while wantsRecordingSnapshot() && tries < 40 { usleep(50_000); tries += 1 }
        videoQueue.sync { self.finishRecording() }
    }

    /// The camera was taken away (a call, another app): save what there is, at once.
    private func saveInterrupted(_ message: String) {
        guard isRecording else { return }
        let task = UIApplication.shared.beginBackgroundTask()
        stopRecording()
        videoQueue.async { self.finishRecording() }
        toast = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { UIApplication.shared.endBackgroundTask(task) }
    }

    private var watching = false

    /// Calls, other apps, heat.
    private func watchSystem() {
        guard !watching else { return }
        watching = true
        let center = NotificationCenter.default
        center.addObserver(forName: .AVCaptureSessionWasInterrupted, object: nil, queue: .main) { [weak self] _ in
            self?.saveInterrupted(L("Interrupted: the recording was saved up to here"))
        }
        center.addObserver(forName: .AVCaptureSessionInterruptionEnded, object: session, queue: .main) { [weak self] _ in
            guard let self, UIApplication.shared.applicationState == .active else { return }
            self.configureAndRun()
        }
        center.addObserver(forName: .AVCaptureSessionRuntimeError, object: session, queue: .main) { [weak self] note in
            guard let self else { return }
            self.saveInterrupted(L("Interrupted: the recording was saved up to here"))
            let code = (note.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.code ?? 0
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.revive("\(code)") }
        }
        // Whatever stopped it: a viewfinder without new pictures is noticed and started again.
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.watchFrames() }
        let heat: () -> Void = { [weak self] in
            guard let self else { return }
            let s = ProcessInfo.processInfo.thermalState, hot = s == .serious || s == .critical
            self.lock.lock(); self._hot = hot; self.lock.unlock()
            if self.tooHot != hot { self.tooHot = hot }
            if s == .critical && self.isRecording { self.toast = L("The iPhone is very hot, recording may stop") }
        }
        center.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { _ in heat() }
        heat()
    }

    // MARK: Frozen camera (main)
    private var wantsCamera = false
    private var lastSerial = 0, lastPicture = Date(), revivals = 0, revivedAt = Date.distantPast, reviving = false

    private func watchFrames() {
        let n = frameSerial, now = Date()
        // Not running on purpose, busy with a long exposure, or taken by a call: not frozen.
        let expected = wantsCamera && permission == .authorized && UIApplication.shared.applicationState == .active
            && !session.isInterrupted && !reviving && (!isCapturing || now.timeIntervalSince(lastPicture) > 20)
        if n != lastSerial || !expected {
            if n != lastSerial, now.timeIntervalSince(revivedAt) > 15 { revivals = 0 }
            lastSerial = n
            lastPicture = now
            return
        }
        guard now.timeIntervalSince(lastPicture) > (dualMode ? 5 : 2.5) else { return }
        saveInterrupted(L("Interrupted: the recording was saved up to here"))
        revive("0")
    }

    /// After a crash of the camera service the session still says that it runs, but nothing comes any more:
    /// it has to be stopped and started, and if that is not enough the lens is connected again.
    private func revive(_ code: String) {
        guard wantsCamera, !reviving, UIApplication.shared.applicationState == .active else { return }
        guard revivals < 4 else {
            if revivals == 4 { revivals += 1; toast = LF("The camera doesn't answer (%@). Close Serene and open it again.", code) }
            return
        }
        revivals += 1
        reviving = true
        revivedAt = Date()
        let again = revivals > 1, before = frameSerial, crashed = code != "0"
        sessionQueue.async {
            // It may only have been slow: a start or a change of the lens was still in the queue.
            if !crashed {
                usleep(400_000)
                if self.frameSerial != before { DispatchQueue.main.async { self.reviving = false; self.lastPicture = Date() }; return }
            }
            if self.dualOn {
                self.dualBroke(Int(code) ?? 0)
            } else if self.configured {
                self.drainRecording()
                self.session.stopRunning()
                if again { self.switchMode(self.captureMode, keepZoom: true) }
                self.session.startRunning()
            }
            DispatchQueue.main.async {
                self.reviving = false
                self.lastPicture = Date()
                // After "the recording was saved", so that one can be read first.
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { self.toast = LF("Camera restarted (%@)", code) }
            }
        }
    }

    @Published private(set) var tooHot = false
    /// Recording time that still fits, only when it gets short.
    @Published private(set) var minutesLeft: Int?

    func updateMinutesLeft() {
        guard captureMode == .video else { if minutesLeft != nil { minutesLeft = nil }; return }
        let size = video4K && !dualLive ? (3840, 2160) : (1920, 1080)
        let rate = Double(FilmRecorder.bitRate(width: size.0, height: size.1, fps: cinematic ? 24 : videoFPS, small: smallVideo)) / 8
        let m = Int(Double(max(Storage.free - 300_000_000, 0)) / rate / 60)
        let next = m < 20 ? m : nil
        if minutesLeft != next { minutesLeft = next }
    }

    func stopRecording() {
        guard isRecording else { return }
        isRecording = false
        lock.lock(); _recording = false; lock.unlock()
        clipWork?.cancel()
        clipWork = nil
        stopAutoZoom()
        recordTimer?.invalidate()
        recordTimer = nil
        let now = captureTime()
        videoQueue.async {
            guard self.wantsRecording else { return }
            // Stabilised frames arrive late: keep going until the picture reaches this moment.
            self.recordEnd = now
            let started = self.recordStart
            self.videoQueue.asyncAfter(deadline: .now() + (self.dualAudioLive ? 0.3 : 2.5)) {
                if self.wantsRecording && self.recordStart == started { self.finishRecording() }
            }
        }
    }

    private var dualAudioLive: Bool {
        lock.lock(); defer { lock.unlock() }
        return _dualOn
    }

    private func captureTime() -> CMTime {
        let clock = dualAudioLive ? dual?.session.synchronizationClock : session.synchronizationClock
        return CMClockGetTime(clock ?? CMClockGetHostTimeClock())
    }

    // MARK: Automatic zoom (A → B while recording)
    private func startAutoZoom() {
        guard autoZoom else { return }
        autoZoomToken += 1
        let token = autoZoomToken
        let from = CGFloat(autoZoomFrom), to = CGFloat(autoZoomTo), seconds = CGFloat(max(autoZoomSeconds, 0.5))
        sessionQueue.async { self.applyTotalZoom(from) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            guard token == self.autoZoomToken, self.isRecording else { return }
            self.sessionQueue.async {
                guard let d = self.device, (try? d.lockForConfiguration()) != nil else { return }
                let k = to / max(self.totalZoom, 0.01)
                var target = d.videoZoomFactor * k
                target = min(max(target, d.minAvailableVideoZoomFactor), d.maxAvailableVideoZoomFactor)
                if self.isCine, #available(iOS 26.0, *) {
                    target = min(max(target, d.activeFormat.videoMinZoomFactorForCinematicVideo), d.activeFormat.videoMaxZoomFactorForCinematicVideo)
                }
                let octaves = abs(log2(target / max(d.videoZoomFactor, 0.01)))
                if octaves > 0.01 {
                    self.rampTarget = target
                    d.ramp(toVideoZoomFactor: target, withRate: Float(octaves / seconds))
                }
                d.unlockForConfiguration()
                self.totalZoom = to
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(seconds)) {
                if token == self.autoZoomToken { self.zoomDisplay = to }
            }
        }
    }

    private func stopAutoZoom() {
        guard autoZoom else { return }
        autoZoomToken += 1
        sessionQueue.async {
            guard let d = self.device, d.isRampingVideoZoom, (try? d.lockForConfiguration()) != nil else { return }
            d.cancelVideoZoomRamp()
            d.unlockForConfiguration()
        }
    }

    /// Closes the file and saves it. videoQueue; does nothing when not recording.
    private func finishRecording() {
        guard wantsRecording else { return }
        wantsRecording = false
        videoOutput.alwaysDiscardsLateVideoFrames = true
        lock.lock(); _filming = false; lock.unlock()
        let lost = dropped, why = dropReason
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
                        // More than a few lost pictures: say it, with the reason iOS gives.
                        self.toast = lost > 5 ? LF("Video saved, %d frames were lost (%@)", lost, why) : L("Video saved to the Serene album")
                        self.refreshThumbnail()
                    case .failure(let e):
                        self.toast = e.localizedDescription
                    }
                }
            }
        }
    }

    // MARK: Shutter
    /// Hands-free (open palm): a short countdown, then photo or start / stop recording.
    func palmShutter() {
        guard countdown == 0, !isCapturing else { return }
        if captureMode == .video && isRecording { stopRecording(); return }
        runCountdown(3) { [weak self] in
            guard let self else { return }
            if self.captureMode == .video { self.startRecording() } else { self.fire() }
        }
    }

    private func runCountdown(_ seconds: Int, then action: @escaping () -> Void) {
        countdown = seconds
        countdownTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            self.countdown -= 1
            if self.countdown <= 0 {
                t.invalidate()
                self.countdownTimer = nil
                action()
            }
        }
    }

    func shutter() {
        if countdown > 0 { cancelCountdown(); return }
        if captureMode == .video {
            if isRecording { stopRecording() } else { startRecording() }
            return
        }
        if timerSeconds > 0 {
            runCountdown(timerSeconds) { [weak self] in self?.fire() }
        } else {
            fire()
        }
    }

    /// One shot, or a burst of `burstShots`.
    private func fire() {
        if burstShots > 0 && !doubleExposure && !dualLive && !moonMode && !panMode { startBurst(limit: burstShots) } else { capture() }
    }

    func cancelCountdown() {
        countdownTimer?.invalidate()
        countdownTimer = nil
        countdown = 0
    }

    // MARK: Burst (hold the shutter)
    func startBurst(limit: Int = 30) {
        guard captureMode == .photo, !isBursting, !doubleExposure, !dualLive, !moonMode else { return }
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
        let frame = CMTimeGetSeconds(d.activeVideoMaxFrameDuration)
        let maxS = min(CMTimeGetSeconds(f.maxExposureDuration), captureMode == .video && frame.isFinite && frame > 0 ? frame : 1.0)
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
            guard self.moonTimer == nil, self.panTimer == nil, let d = self.device, (try? d.lockForConfiguration()) != nil else { return }
            defer { d.unlockForConfiguration() }
            if iso == nil && shutter == nil {
                if !self.colorLockOn, self.flickerTimer == nil, d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
                return
            }
            guard d.isExposureModeSupported(.custom) else { return }
            let f = d.activeFormat
            let useISO = min(max(iso ?? d.iso, f.minISO), f.maxISO)
            var dur = shutter.map { CMTime(seconds: $0, preferredTimescale: 1_000_000) } ?? d.exposureDuration
            if CMTimeCompare(dur, f.minExposureDuration) < 0 { dur = f.minExposureDuration }
            if CMTimeCompare(dur, f.maxExposureDuration) > 0 { dur = f.maxExposureDuration }
            // Video: longer than one frame would lower the frame rate.
            if self.captureMode == .video, d.activeVideoMaxFrameDuration.isValid,
               CMTimeCompare(dur, d.activeVideoMaxFrameDuration) > 0 { dur = d.activeVideoMaxFrameDuration }
            d.setExposureModeCustom(duration: dur, iso: useISO, completionHandler: nil)
        }
    }

    private func applyManualWhiteBalance() {
        let k = manualKelvin
        sessionQueue.async {
            guard self.moonTimer == nil, let d = self.device, (try? d.lockForConfiguration()) != nil else { return }
            defer { d.unlockForConfiguration() }
            guard let k else {
                if !self.colorLockOn, d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { d.whiteBalanceMode = .continuousAutoWhiteBalance }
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
            guard self.moonTimer == nil, !self.isCine, let d = self.device, (try? d.lockForConfiguration()) != nil else { return }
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
        // Live depth for the blur in the viewfinder.
        if (want && !isCine) || isSoftCine(device) {
            if !session.outputs.contains(depthOutput), session.canAddOutput(depthOutput) {
                session.beginConfiguration()
                session.addOutput(depthOutput)
                session.commitConfiguration()
                fixConnections()
            }
        } else {
            removeDepthOutput()
        }
        // No distances from LiDAR in this configuration: back to the two lenses.
        if !supported, portraitMode, captureMode == .photo, session.isRunning, device?.deviceType == .builtInLiDARDepthCamera, !lidarFailed {
            sessionQueue.async {
                // Only when it stays that way once the change of camera is through.
                guard !self.lidarFailed, self.portraitMode, self.device?.deviceType == .builtInLiDARDepthCamera,
                      !self.photoOutput.isDepthDataDeliverySupported else { return }
                self.lidarFailed = true
                self.switchMode(.photo, keepZoom: true)
            }
        }
        DispatchQueue.main.async { self.depthSupported = supported }
    }

    private func removeDepthOutput() {
        if session.outputs.contains(depthOutput) {
            session.beginConfiguration()
            session.removeOutput(depthOutput)
            session.commitConfiguration()
        }
        lock.lock(); _depth = nil; _depthFocus = 0; lock.unlock()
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
        let frames = 10
        nightProgress = frames
        toast = L("Hold still…")
        sessionQueue.async {
            if let c = self.photoOutput.connection(with: .video), c.isVideoRotationAngleSupported(angle) {
                c.videoRotationAngle = angle
            }
            let collector = NightFrameCollector(count: frames) { [weak self] datas in
                guard let self else { return }
                DispatchQueue.main.async { self.nightProgress = 0; self.nightCollector = nil; self.applyManualExposure() }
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
            let shoot = {
              for _ in 0..<frames {
                let st: AVCapturePhotoSettings = self.photoOutput.availablePhotoCodecTypes.contains(.hevc)
                    ? AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc]) : AVCapturePhotoSettings()
                // Plain photos: the merging happens here, without the phone's smearing noise reduction.
                st.photoQualityPrioritization = .speed
                st.flashMode = .off
                ShutterFeedback.silenceSystemSound(st, on: self.photoOutput)
                if let d = self.device?.activeFormat.supportedMaxPhotoDimensions.min(by: {
                    Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height) }) {
                    st.maxPhotoDimensions = d
                }
                self.photoOutput.capturePhoto(with: st, delegate: collector)
              }
            }
            // Shorter exposures at a higher ISO: hands and people blur less, ten photos take care of the noise.
            guard self.panTimer == nil, let d = self.device, d.isExposureModeSupported(.custom), d.exposureMode != .custom,
                  !self.colorLockOn, (try? d.lockForConfiguration()) != nil else { shoot(); return }
            let f = d.activeFormat, now = CMTimeGetSeconds(d.exposureDuration), light = now * Double(d.iso)
            let tele = d.deviceType == .builtInTelephotoCamera
            let short = tele ? 1.0 / 100 : 1.0 / 50
            guard now > short * 1.1, light.isFinite else { d.unlockForConfiguration(); shoot(); return }
            let iso = min(light / short, Double(f.maxISO) * 0.7)
            let dur = min(light / iso, now)
            d.setExposureModeCustom(duration: CMTime(seconds: dur, preferredTimescale: 1_000_000),
                                    iso: min(max(Float(light / dur), f.minISO), f.maxISO)) { _ in self.sessionQueue.async { shoot() } }
            d.unlockForConfiguration()
        }
    }

    // MARK: Moon photo
    private var moonCapture: MoonCapture?

    private func captureMoon(recipe: FilmRecipe, angle: CGFloat) {
        let total = 12, zoom = Double(cropFactor), withClouds = moonClouds
        var recipe = recipe
        recipe.zoom = nil          // cropped while stacking
        let final = recipe
        let inRoll = RollStore.shared.active != nil
        nightProgress = total
        toast = L("Hold still…")
        sessionQueue.async {
            guard let d = self.device, self.moonTimer != nil else {
                DispatchQueue.main.async { self.nightProgress = 0; self.isCapturing = false }
                return
            }
            self.moonHold = true
            if (try? d.lockForConfiguration()) != nil {
                if d.isFocusModeSupported(.locked) { d.focusMode = .locked }
                d.unlockForConfiguration()
            }
            if let c = self.photoOutput.connection(with: .video), c.isVideoRotationAngleSupported(angle) { c.videoRotationAngle = angle }
            let same: () -> Bool = { self.device === d && self.moonTimer != nil && self.session.isRunning && !self.dualOn }
            let pending = self.pendingPhotos
            pending.enter()

            let take: (MoonCapture) -> Bool = { capture in
                guard same() else { return false }
                let out = self.photoOutput
                let st: AVCapturePhotoSettings
                if d.videoZoomFactor == 1, let raw = out.availableRawPhotoPixelFormatTypes.first(where: { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) }) {
                    st = AVCapturePhotoSettings(rawPixelFormatType: raw)
                } else {
                    st = AVCapturePhotoSettings()
                }
                st.photoQualityPrioritization = .speed
                st.flashMode = .off
                ShutterFeedback.silenceSystemSound(st, on: out)
                out.capturePhoto(with: st, delegate: capture)
                return true
            }
            let clouds: (MoonCapture) -> Bool = { capture in
                guard same(), (try? d.lockForConfiguration()) != nil else { return false }
                let f = d.activeFormat
                let light = CMTimeGetSeconds(d.exposureDuration) * Double(d.iso) * 45
                let dur = 1.0 / 25, iso = min(max(light / dur, Double(f.minISO)), min(Double(f.maxISO), 1600))
                d.setExposureModeCustom(duration: CMTime(seconds: min(dur, max(light / Double(f.minISO), 1.0 / 1000)), preferredTimescale: 1_000_000), iso: Float(iso)) { _ in
                    self.sessionQueue.async {
                        guard same() else { capture.cancel(); return }
                        let st = AVCapturePhotoSettings()
                        st.photoQualityPrioritization = .balanced
                        st.flashMode = .off
                        ShutterFeedback.silenceSystemSound(st, on: self.photoOutput)
                        self.photoOutput.capturePhoto(with: st, delegate: capture)
                    }
                }
                d.unlockForConfiguration()
                return true
            }
            let upright = angle == 90 || angle == 270
            let capture = MoonCapture(total: total, stack: MoonStack(portrait: upright), take: take, takeClouds: withClouds ? clouds : nil) { [weak self] left in
                DispatchQueue.main.async { self?.nightProgress = max(left, 1) }
            } taken: { [weak self] in
                pending.leave()
                self?.sessionQueue.async {
                    self?.moonHold = false
                    guard let d = self?.moonDevice, self?.moonTimer != nil, (try? d.lockForConfiguration()) != nil else { return }
                    if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
                    d.unlockForConfiguration()
                }
                // The phone may move now, and the next photo can be taken; the rest happens in the background.
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.nightProgress = 0
                    self.isCapturing = false
                    self.moonCapture = nil
                    self.toast = L("Done, you can move. Stacking…")
                }
            } done: { [weak self] stack, info in
                guard let self else { return }
                let picture = stack.count > 0 ? stack.result(zoom: zoom) : nil
                guard let picture else {
                    DispatchQueue.main.async { self.toast = L("The moon wasn't found. Aim at it and wait for the yellow mark.") }
                    return
                }
                let processor = PhotoCaptureProcessor(recipe: final, mode: .bake, context: self.processingContext, queue: self.processQueue) { result in
                    DispatchQueue.main.async {
                        switch result {
                        case .success(.saved(let thumb)): self.lastThumbnail = thumb
                        case .success(.rolled(let n, let size)): self.rollShot(n, size)
                        case .success: break
                        case .failure(let e): self.toast = e.localizedDescription
                        }
                    }
                }
                processor.toRoll = inRoll
                processor.processPicture(picture, info: info)
            }
            DispatchQueue.main.async { self.moonCapture = capture }
            // A stop darker than it looks: the bright plains keep their detail, twelve photos take care of the noise.
            let f = d.activeFormat
            let light = CMTimeGetSeconds(d.exposureDuration) * Double(d.iso) * 0.55
            let iso = max(Double(d.iso) * 0.55, Double(f.minISO))
            let dur = min(max(light / iso, CMTimeGetSeconds(f.minExposureDuration)), 1.0 / 50)
            guard d.isExposureModeSupported(.custom), light.isFinite, light > 0, (try? d.lockForConfiguration()) != nil else { capture.start(); return }
            d.setExposureModeCustom(duration: CMTime(seconds: dur, preferredTimescale: 1_000_000), iso: Float(iso)) { _ in
                self.sessionQueue.async { capture.start() }
            }
            d.unlockForConfiguration()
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
            shotSettings.portraitBlur = Portrait.amount(fNumber: aperture)
            if let p = portraitSpot {
                var q = FramingCoach.toUpright(p, angle: captureAngle)
                if position == .front && !mirrorFront { q.x = 1 - q.x }
                shotSettings.focusX = Double(q.x)
                shotSettings.focusY = Double(q.y)
            }
        } else {
            shotSettings.portraitBlur = 0
        }
        if silhouette { shotSettings.shadows = max(shotSettings.shadows - 0.35, -1) }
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
        if moonMode && !burst {
            captureMoon(recipe: recipe, angle: angle)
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
            // Panning: exactly one slow photo; fusing several would take the streaks away again.
            photoSettings.photoQualityPrioritization = burst || self.panTimer != nil ? .speed : .quality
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
            collectAudio(sampleBuffer)
            return
        }
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let image = CIImage(cvPixelBuffer: buffer)
        // While the lens changes the viewfinder keeps its last picture; a film goes on.
        let hold = output === videoOutput && lens.shouldHold(adjusting: device?.isAdjustingExposure ?? false)
        lock.lock()
        let separate = _recordOutputOn
        if output === videoOutput && !hold {
            _latestFrame = image
            _frameSerial &+= 1
        }
        lock.unlock()

        guard wantsRecording, separate == (output === recordOutput) else { return }
        let audio = audioInput != nil
            ? audioOutput.recommendedAudioSettingsForAssetWriter(writingTo: .mov) as? [String: Any] : nil
        var picture = image
        if let p = portraitPreview {
            // Cinematic at 3x: the blur of the viewfinder goes into the film.
            picture = Portrait.live(image, depth: Portrait.fit(p.image, to: image.extent), cells: p.cells,
                                    focus: p.focus, scale: p.scale, amount: p.amount, outline: p.outline)
        }
        film(picture, at: CMSampleBufferGetPresentationTimeStamp(sampleBuffer), audio: audio)
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        lock.lock(); let separate = _recordOutputOn; lock.unlock()
        guard wantsRecording, output !== audioOutput, separate == (output === recordOutput), recorder?.started == true else { return }
        dropped += 1
        if let r = CMGetAttachment(sampleBuffer, key: kCMSampleBufferAttachmentKey_DroppedFrameReason, attachmentModeOut: nil) as? String { dropReason = r }
    }

    private func collectAudio(_ sample: CMSampleBuffer) {
        meter.feed(sample)
        guard wantsRecording else { return }
        let t = CMSampleBufferGetPresentationTimeStamp(sample)
        if t >= recordStart && (recordEnd.map { t < $0 } ?? true) { pendingAudio.append(sample) }
    }

    /// Dual video: both pictures put together like in the viewfinder, then filmed as one. videoQueue.
    private func recordDual(main: CIImage, small: CIImage?, mainIsFront: Bool, time: CMTime) {
        guard wantsRecording, time >= recordStart || recorder == nil else { return }
        var big = RecipeRenderer.normalized(main), inset = small.map(RecipeRenderer.normalized)
        if !mirrorFront {
            // Un-mirror the front picture; held sideways that is the other axis.
            let sideways = recordAngle == 0 || recordAngle == 180
            let flip = CGAffineTransform(scaleX: sideways ? 1 : -1, y: sideways ? -1 : 1)
            if mainIsFront { big = RecipeRenderer.normalized(big.transformed(by: flip)) }
            else { inset = inset.map { RecipeRenderer.normalized($0.transformed(by: flip)) } }
        }
        big = RecipeRenderer.crop(big, aspect: 9.0 / 16.0)
        if let inset { big = DualComposer.compose(back: big, front: inset) }
        film(big, at: time, audio: dual?.audioSettings)
    }

    /// One upright portrait picture → filtered → file. videoQueue.
    private func film(_ image: CIImage, at time: CMTime, audio: [String: Any]?) {
        // Stabilised pictures from just before the button arrive first: the time to get the file ready.
        guard wantsRecording, time >= recordStart || recorder == nil else { return }
        let fresh = recorder == nil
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
            recorder = FilmRecorder(width: w, height: h, fps: recordFPS, small: recordSmall, audioSettings: audio, context: videoContext)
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
        if fresh {
            // This picture only warms everything up; the film starts with the next one that comes without a break.
            recorder?.prepare(with: filtered)
            return
        }
        guard time >= recordStart else { return }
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
        if let f = objects.compactMap({ $0 as? AVMetadataFaceObject })
            .max(by: { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }) {
            let x = f.bounds.midX, y = f.bounds.midY
            lock.lock()
            _face = (position == .front ? CGPoint(x: y, y: x) : CGPoint(x: 1 - y, y: x), Date())
            lock.unlock()
        }
        guard !moonMode, Date().timeIntervalSince(lastFaceUpdate) > 0.5,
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
            guard !locked, !manual, !self.colorLockOn, !self.isCine, self.flickerTimer == nil, self.panTimer == nil,
                  (try? d.lockForConfiguration()) != nil else { return }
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

// MARK: Live depth (Portrait viewfinder)
extension CameraModel: AVCaptureDepthDataOutputDelegate {
    func depthDataOutput(_ output: AVCaptureDepthDataOutput, didOutput depthData: AVDepthData,
                         timestamp: CMTime, connection: AVCaptureConnection) {
        guard var map = Portrait.liveMap(depthData, front: position == .front) else { return }
        let back = position == .back
        if back { followSubject() } else { findSubject() }
        // Front (Face ID) and LiDAR measure; the pair of lenses estimates and needs a steadier hand.
        let guessed = device?.deviceType == .builtInDualCamera || device?.deviceType == .builtInDualWideCamera
        if guessed { map.median() }
        map.settle(with: lastMap, slow: guessed)
        lastMap = map
        lock.lock()
        let tapped = back ? _target : _focusAt, before = _depthFocus, scaleBefore = _depthScale
        lock.unlock()
        let raw = map.disparity(at: back ? tapped : tapped ?? recentFace)
        if before == 0 { keeper.reset() }
        let focus = back ? keeper.step(raw, scale: scaleBefore) : raw
        let scale = map.scale(focus: focus)
        lock.lock()
        _depth = map.image
        _depthCells = map.w
        // Glides to a new distance like a focus pull.
        _depthFocus = before == 0 || back ? focus : before + (focus - before) * 0.25
        _depthScale = before == 0 ? scale : scaleBefore + (scale - scaleBefore) * (back ? 0.08 : 0.25)
        lock.unlock()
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
