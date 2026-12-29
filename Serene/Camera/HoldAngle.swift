import CoreGraphics
import Foundation

/// How the phone is held, from gravity. Also when it points steeply down, like at a cup on a table.
enum HoldAngle {
    /// 90 upright, 270 upside down, 0 and 180 on its sides.
    static func next(x: Double, y: Double, current: CGFloat) -> CGFloat {
        let lean = hypot(x, y)                       // 0 = lying flat, 1 = standing
        guard lean > 0.25 else { return current }    // nearly flat: no up or down, keep the last one
        let turn = atan2(x, -y) * 180 / .pi          // 0 upright, ±90 on a side, 180 upside down
        func distance(_ a: CGFloat) -> Double {
            let at: Double = a == 90 ? 0 : a == 180 ? 90 : a == 0 ? -90 : 180
            let d = abs(turn - at).truncatingRemainder(dividingBy: 360)
            return min(d, 360 - d)
        }
        // A little past the diagonal, so it doesn't jump back and forth.
        guard distance(current) > 55 else { return current }
        let new = [CGFloat(90), 180, 270, 0].min { distance($0) < distance($1) } ?? current
        // Held flat over a table the top can dip a little: that alone is not turning the phone over.
        if distance(current) > 135, lean < 0.5 { return current }
        return new
    }
}
