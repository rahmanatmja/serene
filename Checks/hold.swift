import Foundation

/// Turn (0 upright, 180 upside down) and lean (degrees from lying flat), one after the other.
func go(_ steps: [(turn: Double, lean: Double)]) -> CGFloat {
    var a: CGFloat = 90
    for s in steps {
        let m = sin(s.lean * .pi / 180), t = s.turn * .pi / 180
        a = HoldAngle.next(x: m * sin(t), y: -m * cos(t), current: a)
    }
    return a
}
let turned = stride(from: 0.0, through: 180, by: 15).map { (turn: $0, lean: 60.0) }
let low = stride(from: 0.0, through: 180, by: 15).map { (turn: $0, lean: 22.0) }
let cases: [(String, CGFloat, CGFloat)] = [
    ("upright", go([(0, 80)]), 90),
    ("turned over", go(turned), 270),
    ("turned over, then pointing down at a cup", go(turned + [(180, 40), (175, 25), (180, 17)]), 270),
    ("turned over while already pointing down", go(low), 270),
    ("turned the other way", go(low.map { (-$0.turn, $0.lean) }), 270),
    ("back upright", go(turned + turned.reversed()), 90),
    ("on the side", go([(45, 50), (90, 50)]), 180),
    ("other side", go([(-90, 30)]), 0),
    ("flat over a table, top dips", go([(0, 40), (0, 5), (180, 15), (180, 25)]), 90),
    ("diagonal keeps", go([(50, 60)]), 90),
]
var ok = true
for c in cases where c.1 != c.2 { print(c.0, "is", c.1, "not", c.2); ok = false }
print(ok ? "hold OK" : "hold FAILED")
exit(ok ? 0 : 1)
