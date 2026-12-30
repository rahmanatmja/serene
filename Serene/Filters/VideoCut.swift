import CoreGraphics
import CoreImage
import Foundation

/// Which part of the picture is used, and which way up.
struct VideoShape: Equatable {
    /// Quarter turns, clockwise.
    var turns = 0
    /// Width : height of the result, nil = as filmed.
    var aspect: Double?
    /// Where the cut-out sits: 0…1 of the free room, from the left and from the top.
    var x = 0.5, y = 0.5
    var zoom = 1.0

    func turned(_ size: CGSize) -> CGSize { turns % 2 == 0 ? size : CGSize(width: size.height, height: size.width) }

    /// The cut-out inside the turned picture, from the top-left.
    func rect(in size: CGSize) -> CGRect {
        var w = size.width, h = size.height
        if let aspect {
            if w / h > aspect { w = h * aspect } else { h = w / aspect }
        }
        w /= max(zoom, 1)
        h /= max(zoom, 1)
        return CGRect(x: (size.width - w) * x, y: (size.height - h) * y, width: w, height: h)
    }

    /// Turns and cuts `img` (its corner at zero) and brings it to `size`.
    func apply(_ img: CIImage, size: CGSize) -> CIImage {
        var out = img
        switch turns % 4 {
        case 1: out = out.oriented(.right)
        case 2: out = out.oriented(.down)
        case 3: out = out.oriented(.left)
        default: break
        }
        let e = out.extent, r = rect(in: e.size)
        out = out.transformed(by: CGAffineTransform(translationX: -e.minX - r.minX, y: -e.minY - (e.height - r.maxY)))
        if abs(r.width - size.width) > 0.5 || abs(r.height - size.height) > 0.5 {
            out = out.clampedToExtent().transformed(by: CGAffineTransform(scaleX: size.width / r.width, y: size.height / r.height))
        }
        return out.cropped(to: CGRect(origin: .zero, size: size))
    }
}

/// A piece of a film in seconds, never shorter or longer than allowed.
struct VideoSpan: Equatable {
    var lo: Double, hi: Double
    var least: Double, most: Double, length: Double

    init(length: Double, least: Double, most: Double, around t: Double? = nil) {
        self.length = length
        self.least = min(least, length)
        self.most = min(most, length)
        let d = self.most
        lo = min(max((t ?? 0) - d / 2, 0), length - d)
        hi = lo + d
    }

    var duration: Double { hi - lo }

    mutating func start(_ t: Double) {
        lo = min(max(t, 0), length - least)
        hi = min(max(hi, lo + least), lo + most)
    }

    mutating func end(_ t: Double) {
        hi = min(max(t, least), length)
        lo = max(min(lo, hi - least), hi - most)
    }

    mutating func move(to t: Double) {
        let d = duration
        lo = min(max(t, 0), length - d)
        hi = lo + d
    }
}
