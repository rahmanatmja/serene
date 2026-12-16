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
                         defaults: Self.sidecarDefaults(for: url))
            }
        if Thread.isMainThread { imported = looks } else { DispatchQueue.main.sync { self.imported = looks } }
        computeSwatches(looks)
    }

    /// Looks made in the look builder keep their texture settings next to the .cube ("Name.serene.json").
    static func sidecarURL(for cube: URL) -> URL {
        cube.deletingPathExtension().appendingPathExtension("serene.json")
    }

    static func sidecarDefaults(for cube: URL) -> FilmSettings {
        if let d = try? Data(contentsOf: sidecarURL(for: cube)),
           let s = try? JSONDecoder().decode(FilmSettings.self, from: d) { return s }
        return FilmSettings(grain: 0.2, vignette: 0.15)
    }

    func find(_ id: String) -> FilmLook {
        if let l = FilmLook.builtIn.first(where: { $0.id == id }) { return l }
        if let l = FilmLook.pack.first(where: { $0.id == id }) { return l }
        if let l = imported.first(where: { $0.id == id }) { return l }
        if id.hasPrefix("user:") {
            let url = folder.appendingPathComponent(String(id.dropFirst(5)))
            if FileManager.default.fileExists(atPath: url.path) {
                return FilmLook(id: id, name: url.deletingPathExtension().lastPathComponent, kind: .imported,
                                lutName: nil, lutFile: url, defaults: Self.sidecarDefaults(for: url))
            }
        }
        return FilmLook.natural
    }

    /// Copies .cube files picked from Files into the app. Returns (imported, rejected names).
    @discardableResult
    func importFiles(_ urls: [URL]) -> LUTImporter.ImportResult {
        var result = LUTImporter.ImportResult()
        for src in urls {
            let scoped = src.startAccessingSecurityScopedResource()
            defer { if scoped { src.stopAccessingSecurityScopedResource() } }
            let file = src.lastPathComponent
            let ext = src.pathExtension.lowercased()
            guard ["cube", "txt", ""].contains(ext) else {
                result.failed.append((file, L("not a .cube file"))); continue
            }
            guard let data = try? Data(contentsOf: src), !data.isEmpty else {
                result.failed.append((file, L("could not read the file"))); continue
            }
            var text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
            if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
            text = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            if let problem = CubeParser.problem(text) {
                result.failed.append((file, problem)); continue
            }
            // Clean name: drop extension (also ".cube.txt") and any leading "uuid-" from downloads.
            var base = src.deletingPathExtension().lastPathComponent
            if base.lowercased().hasSuffix(".cube") { base = String(base.dropLast(5)) }
            base = base.replacingOccurrences(of: "_", with: " ")
            var name = base, n = 2
            var dest = folder.appendingPathComponent(name + ".cube")
            while FileManager.default.fileExists(atPath: dest.path) {
                name = "\(base) \(n)"; n += 1
                dest = folder.appendingPathComponent(name + ".cube")
            }
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try text.write(to: dest, atomically: true, encoding: .utf8)
                result.added.append(name)
            } catch {
                result.failed.append((file, error.localizedDescription))
            }
        }
        reload()
        return result
    }

    func delete(_ look: FilmLook) {
        guard look.kind == .imported, let url = look.lutFile else { return }
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: Self.sidecarURL(for: url))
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
