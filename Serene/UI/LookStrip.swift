import SwiftUI

struct LookStrip: View {
    let selectedID: String
    let onSelect: (FilmLook) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(FilmLook.all) { look in
                        let selected = look.id == selectedID
                        Button {
                            withAnimation(.easeOut(duration: 0.15)) { onSelect(look) }
                            withAnimation { proxy.scrollTo(look.id, anchor: .center) }
                        } label: {
                            VStack(spacing: 6) {
                                LookSwatch(look: look)
                                    .frame(width: 54, height: 54)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10)
                                            .stroke(selected ? Color.yellow : .clear, lineWidth: 2)
                                    )
                                Text(look.name)
                                    .font(.system(size: 11, weight: selected ? .bold : .regular))
                                    .foregroundStyle(selected ? Color.yellow : .white.opacity(0.75))
                            }
                        }
                        .id(look.id)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
        .frame(height: 84)
    }
}

/// Small colour chip that hints at each look without rendering a photo.
struct LookSwatch: View {
    let look: FilmLook

    private var colors: [Color] {
        switch look.id {
        case "classic_chrome": return [Color(red: 0.35, green: 0.38, blue: 0.40), Color(red: 0.78, green: 0.72, blue: 0.62)]
        case "classic_neg":    return [Color(red: 0.18, green: 0.32, blue: 0.32), Color(red: 0.86, green: 0.70, blue: 0.64)]
        case "nostalgic_neg":  return [Color(red: 0.30, green: 0.24, blue: 0.20), Color(red: 0.98, green: 0.76, blue: 0.48)]
        case "eterna":         return [Color(red: 0.16, green: 0.24, blue: 0.27), Color(red: 0.62, green: 0.56, blue: 0.48)]
        case "velvia":         return [Color(red: 0.05, green: 0.35, blue: 0.55), Color(red: 0.95, green: 0.35, blue: 0.15)]
        case "portra_400":     return [Color(red: 0.45, green: 0.50, blue: 0.52), Color(red: 0.96, green: 0.80, blue: 0.66)]
        case "gold_200":       return [Color(red: 0.55, green: 0.42, blue: 0.22), Color(red: 1.00, green: 0.82, blue: 0.40)]
        case "cinestill_800t": return [Color(red: 0.08, green: 0.22, blue: 0.35), Color(red: 0.95, green: 0.35, blue: 0.25)]
        case "ccd_2005":       return [Color(red: 0.30, green: 0.45, blue: 0.70), Color(red: 0.92, green: 0.92, blue: 0.98)]
        case "acros":          return [Color(white: 0.1), Color(white: 0.85)]
        default:               return [Color(white: 0.35), Color(white: 0.7)]
        }
    }

    var body: some View {
        RoundedRectangle(cornerRadius: 10)
            .fill(LinearGradient(colors: colors, startPoint: .bottomLeading, endPoint: .topTrailing))
    }
}
