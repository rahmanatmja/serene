import CoreMotion
import Foundation

/// Reports how far the phone is tilted from level (portrait), for the level overlay.
final class LevelMonitor: ObservableObject {
    @Published private(set) var roll: Double = 0      // degrees, 0 = level
    @Published private(set) var isFlat = false        // phone pointing up/down
    private let motion = CMMotionManager()

    func start() {
        guard motion.isDeviceMotionAvailable, !motion.isDeviceMotionActive else { return }
        motion.deviceMotionUpdateInterval = 1.0 / 30
        motion.startDeviceMotionUpdates(to: .main) { [weak self] data, _ in
            guard let self, let g = data?.gravity else { return }
            self.isFlat = abs(g.z) > 0.85
            let angle = atan2(g.x, -g.y) * 180 / .pi
            self.roll = self.roll * 0.6 + angle * 0.4
        }
    }

    func stop() {
        if motion.isDeviceMotionActive { motion.stopDeviceMotionUpdates() }
    }
}
