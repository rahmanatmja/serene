import Foundation
import SwiftUI

/// All looks the app can use: Serene's own, the bundled pack, and LUTs the user imported.
final class LookLibrary: ObservableObject {
    static let shared = LookLibrary()

    @Published private(set) var imported: [FilmLook] = []
    @Published private(set) var swatches: [String: [Color]] = [:]
    private let swatchQueue = DispatchQueue(label: "serene.swatch", qos: .utility)

    var all: [FilmLook] { FilmLook.builtIn + FilmLook.pack + imported }

    var folder: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("LUTs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    init() {
        reload()
        computeSwatches(FilmLook.builtIn + FilmLook.pack)
    }

    private func computeSwatches(_ looks: [FilmLook]) {
        swatchQueue.async {
            var out: [String: [Color]] = [:]
            for l in looks { out[l.id] = self.swatch(for: l) }
            DispatchQueue.main.async { self.swatches.merge(out) { _, new in new } }
        }
    }

    func reload() {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let looks = files
            .filter { $0.pathExtension.lowercased() == "cube" }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            .map { url in
                FilmLook(id: "user:" + url.lastPathComponent,
                         name: url.deletingPathExtension().lastPathComponent,
                         kind: .imported, lutName: nil, lutFile: url,
                         defaults: FilmSettings(grain: 0.2, vignette: 0.15))
            }
        if Thread.isMainThread { imported = looks } else { DispatchQueue.main.sync { self.imported = looks } }
        computeSwatches(looks)
    }

    func find(_ id: String) -> FilmLook {
        if let l = FilmLook.builtIn.first(where: { $0.id == id }) { return l }
        if let l = FilmLook.pack.first(where: { $0.id == id }) { return l }
        if let l = imported.first(where: { $0.id == id }) { return l }
        if id.hasPrefix("user:") {
            let url = folder.appendingPathComponent(String(id.dropFirst(5)))
            if FileManager.default.fileExists(atPath: url.path) {
                return FilmLook(id: id, name: url.deletingPathExtension().lastPathComponent, kind: .imported,
                                lutName: nil, lutFile: url, defaults: FilmSettings(grain: 0.2, vignette: 0.15))
            }
        }
        return FilmLook.natural
    }

    /// Copies .cube files picked from Files into the app. Returns (imported, rejected names).
    @discardableResult
    func importFiles(_ urls: [URL]) -> (Int, [String]) {
        var ok = 0
        var rejected: [String] = []
        for src in urls {
            let scoped = src.startAccessingSecurityScopedResource()
            defer { if scoped { src.stopAccessingSecurityScopedResource() } }
            let text = (try? String(contentsOf: src, encoding: .utf8))
                ?? (try? String(contentsOf: src, encoding: .isoLatin1))
            guard let text, CubeParser.parse(text) != nil else {
                rejected.append(src.lastPathComponent); continue
            }
            var name = src.deletingPathExtension().lastPathComponent
            var dest = folder.appendingPathComponent(name + ".cube")
            var n = 2
            while FileManager.default.fileExists(atPath: dest.path) {
                name = src.deletingPathExtension().lastPathComponent + " \(n)"
                dest = folder.appendingPathComponent(name + ".cube")
                n += 1
            }
            do {
                try text.write(to: dest, atomically: true, encoding: .utf8)
                ok += 1
            } catch {
                rejected.append(src.lastPathComponent)
            }
        }
        reload()
        return (ok, rejected)
    }

    func delete(_ look: FilmLook) {
        guard look.kind == .imported, let url = look.lutFile else { return }
        try? FileManager.default.removeItem(at: url)
        LUTStore.shared.forget(look.id)
        reload()
    }

    /// Three colours that show what a look does: shadow, skin, sky.
    func swatch(for look: FilmLook) -> [Color] {
        let refs: [(Double, Double, Double)] = [(0.16, 0.17, 0.22), (0.78, 0.56, 0.45), (0.58, 0.72, 0.9)]
        guard let lut = LUTStore.shared.lut(for: look) else {
            return refs.map { Color(red: $0.0, green: $0.1, blue: $0.2) }
        }
        return refs.map {
            let c = lut.sample($0.0, $0.1, $0.2)
            return Color(red: c.0, green: c.1, blue: c.2)
        }
    }
}
