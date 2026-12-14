import Foundation

/// Adjustable parameters layered on top of a look's LUT.
/// Codable so it can later be stored as a re-editable "recipe" (v0.2).
struct FilmSettings: Codable, Equatable {
    var intensity: Double = 1.0     // 0...1   LUT strength
    var exposure: Double = 0        // -2...2  EV
    var temperature: Double = 0     // -1...1  cool <-> warm
    var contrast: Double = 0        // -1...1
    var saturation: Double = 0      // -1...1
    var fade: Double = 0            // 0...1   lifted blacks
    var grain: Double = 0.3         // 0...1
    var halation: Double = 0        // 0...1   red glow around highlights
    var vignette: Double = 0.25     // 0...1
    var lightLeak: Double = 0       // 0...1
}

/// The full description of an edit. Stored with the photo in v0.2 (editable mode).
struct FilmRecipe: Codable, Equatable {
    var version = 1
    var lookID: String
    var settings: FilmSettings
}

struct FilmLook: Identifiable, Equatable, Hashable {
    let id: String
    let name: String
    let lutName: String?
    let defaults: FilmSettings

    static func == (a: FilmLook, b: FilmLook) -> Bool { a.id == b.id }
    func hash(into h: inout Hasher) { h.combine(id) }

    static let all: [FilmLook] = [
        FilmLook(id: "natural", name: "Natural", lutName: nil,
                 defaults: FilmSettings(grain: 0, vignette: 0)),
        FilmLook(id: "classic_chrome", name: "Chrome", lutName: "classic_chrome",
                 defaults: FilmSettings(grain: 0.25, vignette: 0.2)),
        FilmLook(id: "classic_neg", name: "Neg", lutName: "classic_neg",
                 defaults: FilmSettings(grain: 0.3, vignette: 0.25)),
        FilmLook(id: "nostalgic_neg", name: "Nostalgic", lutName: "nostalgic_neg",
                 defaults: FilmSettings(grain: 0.3, halation: 0.1, vignette: 0.25)),
        FilmLook(id: "eterna", name: "Eterna", lutName: "eterna",
                 defaults: FilmSettings(grain: 0.25, halation: 0.15, vignette: 0.35)),
        FilmLook(id: "velvia", name: "Velvia", lutName: "velvia",
                 defaults: FilmSettings(grain: 0.15, vignette: 0.2)),
        FilmLook(id: "portra_400", name: "Portra", lutName: "portra_400",
                 defaults: FilmSettings(fade: 0.15, grain: 0.35, vignette: 0.2)),
        FilmLook(id: "gold_200", name: "Gold", lutName: "gold_200",
                 defaults: FilmSettings(fade: 0.1, grain: 0.4, vignette: 0.3, lightLeak: 0.15)),
        FilmLook(id: "cinestill_800t", name: "800T", lutName: "cinestill_800t",
                 defaults: FilmSettings(grain: 0.45, halation: 0.6, vignette: 0.3)),
        FilmLook(id: "ccd_2005", name: "CCD", lutName: "ccd_2005",
                 defaults: FilmSettings(contrast: 0.1, grain: 0.15, vignette: 0.1)),
        FilmLook(id: "acros", name: "Acros", lutName: "acros",
                 defaults: FilmSettings(grain: 0.45, vignette: 0.35)),
    ]

    static func find(_ id: String) -> FilmLook { all.first { $0.id == id } ?? all[0] }
}
