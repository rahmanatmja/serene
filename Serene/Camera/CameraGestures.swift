import SwiftUI
import UIKit

/// Transparent UIKit layer over the viewfinder:
/// tap = focus/expose, long press = AE/AF lock, vertical drag = exposure,
/// pinch = continuous zoom.
struct CameraGestureLayer: UIViewRepresentable {
    var onTap: (CGPoint, CGSize) -> Void
    var onLongPress: (CGPoint, CGSize) -> Void
    var onExposureDrag: (_ deltaY: CGFloat, _ began: Bool) -> Void
    var onPinch: (_ scale: CGFloat, _ began: Bool) -> Void
    var onPinchEnded: () -> Void
    /// Horizontal swipe: -1 = left, +1 = right.
    var onSwipe: ((Int) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UIView {
        let v = UIView()
        v.backgroundColor = .clear
        let c = context.coordinator

        let tap = UITapGestureRecognizer(target: c, action: #selector(Coordinator.tap(_:)))
        let long = UILongPressGestureRecognizer(target: c, action: #selector(Coordinator.long(_:)))
        long.minimumPressDuration = 0.6
        let pan = UIPanGestureRecognizer(target: c, action: #selector(Coordinator.pan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.delegate = c
        let pinch = UIPinchGestureRecognizer(target: c, action: #selector(Coordinator.pinch(_:)))
        pinch.delegate = c
        tap.require(toFail: long)
        let left = UISwipeGestureRecognizer(target: c, action: #selector(Coordinator.swipe(_:)))
        left.direction = .left
        let right = UISwipeGestureRecognizer(target: c, action: #selector(Coordinator.swipe(_:)))
        right.direction = .right

        [tap, long, pan, pinch, left, right].forEach(v.addGestureRecognizer)
        return v
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.parent = self
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: CameraGestureLayer
        private var panActive = false
        init(_ p: CameraGestureLayer) { parent = p }

        @objc func tap(_ g: UITapGestureRecognizer) {
            guard let v = g.view else { return }
            parent.onTap(g.location(in: v), v.bounds.size)
        }

        @objc func long(_ g: UILongPressGestureRecognizer) {
            guard g.state == .began, let v = g.view else { return }
            parent.onLongPress(g.location(in: v), v.bounds.size)
        }

        @objc func pan(_ g: UIPanGestureRecognizer) {
            guard let v = g.view else { return }
            let t = g.translation(in: v)
            switch g.state {
            case .began:
                panActive = abs(t.y) >= abs(t.x)
                if panActive { parent.onExposureDrag(0, true) }
            case .changed:
                if panActive { parent.onExposureDrag(t.y, false) }
            default:
                panActive = false
            }
        }

        @objc func swipe(_ g: UISwipeGestureRecognizer) {
            parent.onSwipe?(g.direction == .left ? 1 : -1)
        }

        @objc func pinch(_ g: UIPinchGestureRecognizer) {
            switch g.state {
            case .began: parent.onPinch(g.scale, true)
            case .changed: parent.onPinch(g.scale, false)
            case .ended, .cancelled, .failed: parent.onPinchEnded()
            default: break
            }
        }

        func gestureRecognizer(_ g: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            false
        }

        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            if let pan = g as? UIPanGestureRecognizer, let v = pan.view {
                let vel = pan.velocity(in: v)
                return abs(vel.y) > abs(vel.x)
            }
            return true
        }
    }
}
