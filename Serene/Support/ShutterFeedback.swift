import AVFoundation
import AudioToolbox
import UIKit

/// Shutter sound of an old camera + a two-step vibration (first and second curtain).
enum ShutterSound: String, CaseIterable, Identifiable {
    case slr, rangefinder, compact, system, off
    var id: String { rawValue }
    var label: String {
        switch self {
        case .slr: return "SLR"
        case .rangefinder: return "Rangefinder"
        case .compact: return "Compact"
        case .system: return L("iPhone sound")
        case .off: return L("Silent")
        }
    }
    fileprivate var file: String? {
        switch self {
        case .slr, .rangefinder, .compact: return rawValue
        default: return nil
        }
    }
}

final class ShutterFeedback {
    static let shared = ShutterFeedback()
    static let soundKey = "shutterSound", hapticKey = "shutterHaptic"

    static var sound: ShutterSound {
        ShutterSound(rawValue: UserDefaults.standard.string(forKey: soundKey) ?? "") ?? .slr
    }
    static var haptic: Bool { (UserDefaults.standard.object(forKey: hapticKey) as? Bool) ?? true }

    private var ids: [String: SystemSoundID] = [:]
    private let first = UIImpactFeedbackGenerator(style: .rigid)
    private let second = UIImpactFeedbackGenerator(style: .soft)

    /// Turns off the iPhone's own shutter sound where the region allows it (iOS 18+).
    static func silenceSystemSound(_ s: AVCapturePhotoSettings, on output: AVCapturePhotoOutput) {
        guard sound != .system else { return }
        if #available(iOS 18.0, *), output.isShutterSoundSuppressionSupported {
            s.isShutterSoundSuppressionEnabled = true
        }
    }

    func prepare() { first.prepare(); second.prepare() }

    /// Main thread, at the moment the photo is taken.
    func fire(quiet: Bool = false) {
        if Self.haptic {
            first.impactOccurred(intensity: quiet ? 0.5 : 1)
            if !quiet {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.075) { self.second.impactOccurred(intensity: 0.8) }
            }
        }
        if let f = Self.sound.file { play(f) }
    }

    /// Film advance after a shot on a roll.
    func wind() {
        guard Self.sound.file != nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { self.play("wind") }
    }

    func preview(_ s: ShutterSound) { if let f = s.file { play(f) } }

    /// System sounds follow the ring / silent switch and don't disturb the camera's audio session.
    private func play(_ name: String) {
        if ids[name] == nil, let url = Bundle.main.url(forResource: name, withExtension: "wav", subdirectory: "Sounds") {
            var id: SystemSoundID = 0
            if AudioServicesCreateSystemSoundID(url as CFURL, &id) == kAudioServicesNoError { ids[name] = id }
        }
        if let id = ids[name] { AudioServicesPlaySystemSound(id) }
    }
}
