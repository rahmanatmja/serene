import SwiftUI
import UIKit

/// Icon for a look: a camera / film symbol on a tile in the look's own colour.
struct LookIcon: View {
    let look: FilmLook
    var size: CGFloat = 60
    @ObservedObject private var library = LookLibrary.shared

    static func symbol(for look: FilmLook) -> String {
        switch look.id {
        case "portra_400", "nostalgic_neg": return "camera.fill"
        case "gold_200": return "camera.circle.fill"
        case "classic_chrome", "classic_neg", "acros": return "camera"
        case "golden_night": return "moon.stars.fill"
        case "velvia": return "photo"
        case "cinestill_800t": return "movieclapper"
        case "eterna": return "video"
        case "ccd_2005": return "camera.on.rectangle"
        case "natural": return "circle.dashed"
        default: return look.kind == .pack ? "paintpalette" : "cube"
        }
    }

    /// The look's middle swatch colour (skin tone), or grey while swatches load.
    private var tint: Color {
        let s = library.swatches[look.id] ?? []
        return s.count > 1 ? s[1] : (s.first ?? Color(white: 0.3))
    }

    private var symbolColor: Color {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(tint).getRed(&r, green: &g, blue: &b, alpha: &a)
        let l = 0.2126 * r + 0.7152 * g + 0.0722 * b
        return l > 0.55 ? Color.black.opacity(0.78) : Color.white.opacity(0.92)
    }

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
            .fill(tint)
            .overlay(
                Image(systemName: Self.symbol(for: look))
                    .font(.system(size: size * 0.46, weight: .regular))
                    .foregroundStyle(symbolColor)
            )
            .frame(width: size, height: size)
    }
}
