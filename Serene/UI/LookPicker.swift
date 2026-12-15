import SwiftUI
import UniformTypeIdentifiers
import PhotosUI
import CoreImage

/// Look picker with category tabs, so the strip stays short:
/// ★ Favourites · Serene · Pack · Presets · Imported.
struct LookPicker: View {
    let selectedID: String
    var activePresetID: String? = nil
    let onSelect: (FilmLook) -> Void
    var onSelectPreset: ((UserPreset) -> Void)? = nil
    /// The image a reference look is matched from (current camera frame / photo being edited).
    var referenceSource: (() -> CIImage?)? = nil

    enum Tab: String, CaseIterable, Identifiable {
        case favorites, serene, pack, presets, imported
        var id: String { rawValue }
        var title: String {
            switch self {
            case .favorites: return "★"
            case .serene: return "Serene"
            case .pack: return "Pack"
            case .presets: return L("Presets")
            case .imported: return L("Import")
            }
        }
    }

    @ObservedObject private var library = LookLibrary.shared
    @ObservedObject private var store = PresetStore.shared
    @AppStorage("lookTab") private var tabRaw = Tab.serene.rawValue
    @State private var message: String?
    @State private var importAlert: String?
    @State private var referenceItem: PhotosPickerItem?
    @State private var buildingReference = false

    private var tab: Tab { Tab(rawValue: tabRaw) ?? .serene }

    private func importLUTs() {
        LUTImporter.shared.present { r in
            tabRaw = Tab.imported.rawValue
            var text: String
            if r.failed.isEmpty {
                text = LF("%d LUT(s) added", r.added.count)
            } else if r.added.isEmpty, let f = r.failed.first {
                text = f.0.isEmpty ? f.1 : "\(f.0): \(f.1)"
            } else {
                text = LF("%d LUT(s) added, %d failed", r.added.count, r.failed.count)
            }
            importAlert = text
        }
    }

    var body: some View {
        VStack(spacing: 6) {
            tabs
            strip
        }
        .overlay(alignment: .top) {
            if let message {
                Text(message).font(.caption2.weight(.medium))
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(.ultraThinMaterial, in: Capsule())
                    .offset(y: 2)
            }
        }
        .alert(L("Import LUT"), isPresented: Binding(get: { importAlert != nil }, set: { if !$0 { importAlert = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(importAlert ?? "")
        }
    }

    private var tabs: some View {
        HStack(spacing: 4) {
            ForEach(Tab.allCases) { t in
                Button {
                    withAnimation(.easeOut(duration: 0.15)) { tabRaw = t.rawValue }
                } label: {
                    Text(t.title)
                        .font(.system(size: 12, weight: t == tab ? .bold : .medium))
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Capsule().fill(.white.opacity(t == tab ? 0.16 : 0)))
                        .foregroundStyle(t == tab ? Color.yellow : .white.opacity(0.6))
                }
            }
        }
    }

    @ViewBuilder
    private var strip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 10) {
                    switch tab {
                    case .favorites:
                        let favs = store.favorites.map { library.find($0) }.filter { store.isFavorite($0.id) }
                        if favs.isEmpty { hint(L("Long-press a look to add it to favourites")) }
                        ForEach(favs) { tile($0) }
                    case .serene:
                        ForEach(FilmLook.builtIn) { tile($0) }
                    case .pack:
                        ForEach(FilmLook.pack) { tile($0) }
                    case .presets:
                        if store.presets.isEmpty { hint(L("Save your settings as a preset from the adjust panel")) }
                        ForEach(store.presets) { presetTile($0) }
                    case .imported:
                        referenceTile
                        importTile
                        ForEach(library.imported) { tile($0) }
                    }
                }
                .padding(.horizontal, 16)
            }
            .onAppear { proxy.scrollTo(selectedID, anchor: .center) }
            .onChange(of: tabRaw) { _, _ in proxy.scrollTo(selectedID, anchor: .center) }
        }
        .frame(height: 74)
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.white.opacity(0.5))
            .frame(height: 60)
    }

    private func tile(_ look: FilmLook) -> some View {
        let selected = look.id == selectedID && activePresetID == nil
        return Button {
            withAnimation(.easeOut(duration: 0.15)) { onSelect(look) }
        } label: {
            VStack(spacing: 4) {
                LookSwatch(look: look)
                    .frame(width: 50, height: 50)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(selected ? Color.yellow : .clear, lineWidth: 2)
                    )
                    .overlay(alignment: .topTrailing) {
                        if store.isFavorite(look.id) {
                            Image(systemName: "star.fill").font(.system(size: 8))
                                .foregroundStyle(.yellow).padding(3)
                        }
                    }
                Text(look.name)
                    .font(.system(size: 10.5, weight: selected ? .bold : .regular))
                    .foregroundStyle(selected ? Color.yellow : .white.opacity(0.75))
                    .lineLimit(1)
                    .frame(maxWidth: 58)
            }
        }
        .id(look.id)
        .contextMenu {
            Button {
                store.toggleFavorite(look.id)
            } label: {
                Label(store.isFavorite(look.id) ? L("Remove from favourites") : L("Add to favourites"),
                      systemImage: store.isFavorite(look.id) ? "star.slash" : "star")
            }
            if look.kind == .imported {
                Button(role: .destructive) { library.delete(look) } label: {
                    Label(L("Delete LUT"), systemImage: "trash")
                }
            }
        }
    }

    private func presetTile(_ preset: UserPreset) -> some View {
        let selected = preset.id == activePresetID
        return Button {
            withAnimation(.easeOut(duration: 0.15)) { onSelectPreset?(preset) }
        } label: {
            VStack(spacing: 4) {
                LookSwatch(look: library.find(preset.lookID))
                    .frame(width: 50, height: 50)
                    .overlay(Image(systemName: "slider.horizontal.3").font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.85)))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(selected ? Color.yellow : .clear, lineWidth: 2)
                    )
                Text(preset.name)
                    .font(.system(size: 10.5, weight: selected ? .bold : .regular))
                    .foregroundStyle(selected ? Color.yellow : .white.opacity(0.75))
                    .lineLimit(1)
                    .frame(maxWidth: 58)
            }
        }
        .contextMenu {
            Button(role: .destructive) { store.deletePreset(preset) } label: {
                Label(L("Delete preset"), systemImage: "trash")
            }
        }
    }

    /// "From photo": builds a look that matches a reference photo.
    private var referenceTile: some View {
        PhotosPicker(selection: $referenceItem, matching: .images, photoLibrary: .shared()) {
            VStack(spacing: 4) {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [4]))
                    .foregroundStyle(.white.opacity(0.4))
                    .frame(width: 50, height: 50)
                    .overlay {
                        if buildingReference { ProgressView() }
                        else { Image(systemName: "eyedropper.halffull").foregroundStyle(.white.opacity(0.8)) }
                    }
                Text(L("From photo")).font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.6))
            }
        }
        .disabled(buildingReference)
        .onChange(of: referenceItem) { _, item in
            guard let item else { return }
            buildingReference = true
            let source = referenceSource?()
            item.loadTransferable(type: Data.self) { result in
                var name: String?
                if case .success(let data?) = result,
                   let ref = CIImage(data: data, options: [.applyOrientationProperty: true]) {
                    name = ReferenceLook.create(reference: ref, source: source)
                }
                DispatchQueue.main.async {
                    buildingReference = false
                    referenceItem = nil
                    if let name {
                        message = LF("Look \"%@\" created from your photo", name)
                        onSelect(library.find("user:" + name + ".cube"))
                    } else {
                        message = L("Could not read that photo")
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { message = nil }
                }
            }
        }
    }

    private var importTile: some View {
        Button { importLUTs() } label: {
            VStack(spacing: 4) {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [4]))
                    .foregroundStyle(.white.opacity(0.4))
                    .frame(width: 50, height: 50)
                    .overlay(Image(systemName: "plus").foregroundStyle(.white.opacity(0.7)))
                Text(L("Import .cube")).font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.6))
            }
        }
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
