import AVFoundation
import SwiftUI

/// Loudness of the microphone, for the small meter in video mode. Its own object, so only the meter redraws.
final class AudioMeter: ObservableObject {
    static let shared = AudioMeter()
    /// 0…1 (‑50 dB … 0 dB); nil = no microphone.
    @Published private(set) var level: Double?
    /// Too loud a moment ago.
    @Published private(set) var clipping = false
    private var peak: Float = 0
    private var last = Date.distantPast
    private var clippedAt = Date.distantPast

    /// Capture queue.
    func feed(_ sample: CMSampleBuffer) {
        peak = max(peak, Self.peak(sample))
        guard Date().timeIntervalSince(last) > 0.08 else { return }
        last = Date()
        let p = peak
        peak = 0
        if p > 0.97 { clippedAt = Date() }
        let loud = Date().timeIntervalSince(clippedAt) < 1
        let v = Double(min(max((20 * log10(max(p, 0.00001)) + 50) / 50, 0), 1))
        DispatchQueue.main.async {
            // Rises at once, falls slowly.
            self.level = max(v, (self.level ?? 0) - 0.08)
            if self.clipping != loud { self.clipping = loud }
        }
    }

    func reset() { DispatchQueue.main.async { self.level = nil; self.clipping = false } }

    private static func peak(_ sample: CMSampleBuffer) -> Float {
        guard let f = CMSampleBufferGetFormatDescription(sample), let d = CMAudioFormatDescriptionGetStreamBasicDescription(f)?.pointee,
              d.mFormatID == kAudioFormatLinearPCM, let block = CMSampleBufferGetDataBuffer(sample) else { return 0 }
        var length = 0
        var bytes: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &length, totalLengthOut: nil, dataPointerOut: &bytes) == noErr,
              let bytes else { return 0 }
        let raw = UnsafeRawPointer(bytes)
        var p: Float = 0
        if d.mFormatFlags & kAudioFormatFlagIsFloat != 0, d.mBitsPerChannel == 32 {
            for i in Swift.stride(from: 0, to: length - 3, by: 8) { p = max(p, abs(raw.loadUnaligned(fromByteOffset: i, as: Float.self))) }
        } else if d.mBitsPerChannel == 16 {
            for i in Swift.stride(from: 0, to: length - 1, by: 4) { p = max(p, abs(Float(raw.loadUnaligned(fromByteOffset: i, as: Int16.self))) / 32768) }
        }
        return p
    }
}

struct AudioMeterView: View {
    @ObservedObject var meter = AudioMeter.shared

    var body: some View {
        if let level = meter.level {
            HStack(spacing: 5) {
                Image(systemName: "mic.fill").font(.system(size: 9, weight: .bold))
                    .foregroundStyle(meter.clipping ? .red : .white)
                HStack(spacing: 2) {
                    ForEach(0..<10, id: \.self) { i in
                        Capsule()
                            .fill(Double(i) < level * 10 ? (i > 8 ? Color.red : i > 6 ? .yellow : .white) : .white.opacity(0.25))
                            .frame(width: 3, height: 9)
                    }
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(Capsule().fill(.black.opacity(0.45)))
            .accessibilityLabel(L("Microphone level"))
        }
    }
}

/// Which microphone is used for films.
enum MicRoute: String, CaseIterable, Identifiable {
    case auto, iphone, external, bluetooth
    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: return L("Automatic")
        case .iphone: return "iPhone"
        case .external: return L("Plugged in (clip-on, USB)")
        case .bluetooth: return L("Bluetooth (AirPods)")
        }
    }

    static var saved: MicRoute {
        get { UserDefaults.standard.string(forKey: "micRoute").flatMap(MicRoute.init) ?? .auto }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "micRoute") }
    }

    /// Before the microphone joins the camera. Automatic leaves everything to iOS.
    static func apply(to session: AVCaptureSession, problem: @escaping (String) -> Void) -> Bool {
        let choice = saved
        session.automaticallyConfiguresApplicationAudioSession = choice == .auto
        guard choice != .auto else { return true }
        let audio = AVAudioSession.sharedInstance()
        do {
            var options: AVAudioSession.CategoryOptions = [.defaultToSpeaker, .mixWithOthers]
            if choice == .bluetooth { options.insert(.allowBluetooth) }
            try audio.setCategory(.playAndRecord, mode: .videoRecording, options: options)
            try audio.setActive(true)
            let ports: Set<AVAudioSession.Port> = choice == .iphone ? [.builtInMic]
                : choice == .bluetooth ? [.bluetoothHFP, .bluetoothLE] : [.headsetMic, .usbAudio, .lineIn]
            if let port = audio.availableInputs?.first(where: { ports.contains($0.portType) }) {
                try audio.setPreferredInput(port)
            } else {
                problem(LF("%@ not found, using the iPhone's microphone", choice.label))
            }
        } catch {
            session.automaticallyConfiguresApplicationAudioSession = true
            problem(L("This microphone can't be used, using the iPhone's"))
        }
        return true
    }
}

enum Storage {
    /// Free space in bytes.
    static var free: Int64 {
        let v = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        guard let n = v?.volumeAvailableCapacityForImportantUsage, n > 0 else { return .max }     // unknown: don't stand in the way
        return n
    }
}
