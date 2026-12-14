import Foundation

/// Adjustable parameters layered on top of a look's LUT.
/// Codable so it can be stored as a re-editable "recipe".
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

/// The full description of an edit, stored with editable photos.
struct FilmRecipe: Codable, Equatable {
    var version = 1
    var lookID: String
    var settings: FilmSettings
}

struct FilmLook: Identifiable, Equatable, Hashable {
    enum Kind { case builtIn, pack, imported }

    let id: String
    let name: String
    let kind: Kind
    /// LUT bundled with the app (file name without extension, in LUTs/).
    let lutName: String?
    /// LUT imported by the user (in Documents/LUTs/).
    let lutFile: URL?
    let defaults: FilmSettings

    init(id: String, name: String, kind: Kind = .builtIn, lutName: String?, lutFile: URL? = nil,
         defaults: FilmSettings) {
        self.id = id
        self.name = name
        self.kind = kind
        self.lutName = lutName
        self.lutFile = lutFile
        self.defaults = defaults
    }

    var hasLUT: Bool { lutName != nil || lutFile != nil }

    static func == (a: FilmLook, b: FilmLook) -> Bool { a.id == b.id }
    func hash(into h: inout Hasher) { h.combine(id) }

    static func pack(_ file: String, _ name: String) -> FilmLook {
        FilmLook(id: file, name: name, kind: .pack, lutName: file,
                 defaults: FilmSettings(grain: 0.2, vignette: 0.15))
    }

    /// Serene's own film looks.
    static let builtIn: [FilmLook] = [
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

    /// Curated pack from Rahman's own LUT folders (rough ones pre-smoothed).
    static let pack: [FilmLook] = [
        .pack("pack_arabica", "Arabica"),
        .pack("pack_cobi", "Cobi"),
        .pack("pack_folger", "Folger"),
        .pack("pack_mckinnon", "McKinnon"),
        .pack("pack_korben", "Korben"),
        .pack("pack_trent", "Trent"),
        .pack("pack_sprocket", "Sprocket"),
        .pack("pack_faded", "Faded"),
        .pack("pack_fusion", "Fusion"),
        .pack("pack_pasadena", "Pasadena"),
        .pack("pack_vireo", "Vireo"),
        .pack("pack_clayton_bw", "Clayton BW"),
        .pack("pack_huji", "Huji"),
        .pack("pack_8mm", "8mm"),
        .pack("pack_dark_green", "Dark Green"),
        .pack("pack_film1", "Film1"),
        .pack("pack_blvck", "Blvck"),
        .pack("pack_moody", "Moody"),
        .pack("pack_rusty", "Rusty"),
        .pack("pack_k_pastel", "K-Pastel"),
        .pack("pack_latte", "Latte"),
        .pack("pack_stellar", "Stellar"),
        .pack("pack_warm", "Warm"),
        .pack("pack_oldish", "Oldish"),
    ]

    static var natural: FilmLook { builtIn[0] }
    static var defaultLook: FilmLook { builtIn[1] }

    static func find(_ id: String) -> FilmLook { LookLibrary.shared.find(id) }
}
