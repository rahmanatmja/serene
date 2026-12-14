import SwiftUI
import UniformTypeIdentifiers

struct LookStrip: View {
    let selectedID: String
    let onSelect: (FilmLook) -> Void
    var allowImport: Bool = true

    @ObservedObject private var library = LookLibrary.shared
    @State private var importing = false
    @State private var message: String?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 10) {
                    section("SERENE", FilmLook.builtIn)
                    divider
                    section("PACK", FilmLook.pack)
                    if !library.imported.isEmpty {
                        divider
                        section("IMPORT", library.imported)
                    }
                    if allowImport { importTile }
                }
                .padding(.horizontal, 16)
            }
            .onAppear { proxy.scrollTo(selectedID, anchor: .center) }
        }
        .frame(height: 92)
        .fileImporter(isPresented: $importing,
                      allowedContentTypes: [UTType(filenameExtension: "cube") ?? .data, .data, .plainText],
                      allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            let (ok, bad) = library.importFiles(urls)
            message = bad.isEmpty ? "\(ok) LUT ditambahkan"
                                  : "\(ok) LUT ditambahkan, \(bad.count) gagal (bukan 3D .cube)"
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { message = nil }
        }
        .overlay(alignment: .top) {
            if let message {
                Text(message).font(.caption2.weight(.medium))
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(.ultraThinMaterial, in: Capsule())
                    .offset(y: -26)
            }
        }
    }

    private var divider: some View {
        Rectangle().fill(.white.opacity(0.15)).frame(width: 1, height: 54).padding(.top, 14)
    }

    private func section(_ title: String, _ looks: [FilmLook]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 8, weight: .bold)).tracking(1.2)
                .foregroundStyle(.white.opacity(0.4))
            HStack(spacing: 10) {
                ForEach(looks) { look in tile(look) }
            }
        }
    }

    private func tile(_ look: FilmLook) -> some View {
        let selected = look.id == selectedID
        return Button {
            withAnimation(.easeOut(duration: 0.15)) { onSelect(look) }
        } label: {
            VStack(spacing: 5) {
                LookSwatch(look: look)
                    .frame(width: 54, height: 54)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(selected ? Color.yellow : .clear, lineWidth: 2)
                    )
                Text(look.name)
                    .font(.system(size: 11, weight: selected ? .bold : .regular))
                    .foregroundStyle(selected ? Color.yellow : .white.opacity(0.75))
                    .lineLimit(1)
                    .frame(maxWidth: 60)
            }
        }
        .id(look.id)
        .contextMenu {
            if look.kind == .imported {
                Button(role: .destructive) { library.delete(look) } label: {
                    Label("Hapus LUT", systemImage: "trash")
                }
            }
        }
    }

    private var importTile: some View {
        Button { importing = true } label: {
            VStack(spacing: 5) {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [4]))
                    .foregroundStyle(.white.opacity(0.4))
                    .frame(width: 54, height: 54)
                    .overlay(Image(systemName: "plus").foregroundStyle(.white.opacity(0.7)))
                Text("Import").font(.system(size: 11)).foregroundStyle(.white.opacity(0.6))
            }
        }
        .padding(.top, 12)
    }
}

/// Colour chip showing what a look does to shadow, skin and sky.
struct LookSwatch: View {
    let look: FilmLook
    @ObservedObject private var library = LookLibrary.shared
    var body: some View {
        RoundedRectangle(cornerRadius: 10)
            .fill(LinearGradient(colors: library.swatches[look.id] ?? [Color(white: 0.2), Color(white: 0.35)],
                                 startPoint: .bottomLeading, endPoint: .topTrailing))
    }
}
