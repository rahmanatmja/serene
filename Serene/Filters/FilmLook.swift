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
    var grain: Double = 0           // 0...1
    var halation: Double = 0        // 0...1   red glow around highlights
    var vignette: Double = 0.25     // 0...1
    var lightLeak: Double = 0       // 0...1
    var grainType: String = "iso400"  // see GrainType
    var grainSize: Double = 1.0     // 0.5...2
    var grainColor: Double = 0      // 0 mono ... 1 colour grain
    var bloom: Double = 0           // 0...1   soft glow on highlights
    var dust: Double = 0            // 0...1
    var scratches: Double = 0       // 0...1
    var filmBurn: Double = 0        // 0...1   orange burn from a frame edge
    var portraitBlur: Double = 0    // 0...1   background blur (photos with depth only)
    var focusX: Double = -1         // what stays sharp (upright photo, 0...1 from the top-left); -1 = automatic
    var focusY: Double = -1
    // Editor tools (v1.6)
    var highlights: Double = 0      // -1...1  negative = recover
    var shadows: Double = 0         // -1...1  positive = lift
    var clarity: Double = 0         // -1...1  local contrast
    var sharpen: Double = 0         // 0...1
    var curve: [Double] = [0, 0, 0, 0, 0]          // tone curve offsets at 0, .25, .5, .75, 1 (-0.25...0.25)
    var hsl: [Double] = Array(repeating: 0, count: 24) // 8 colours × (hue, sat, lum), each -1...1
    var splitShadowHue: Double = 0.55   // 0...1
    var splitShadowSat: Double = 0      // 0...1
    var splitHighHue: Double = 0.08     // 0...1
    var splitHighSat: Double = 0        // 0...1
    var splitBalance: Double = 0        // -1...1
}

extension FilmSettings {
    /// Tolerant decoding: recipes saved by older versions miss newer keys.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = FilmSettings()
        intensity = try c.decodeIfPresent(Double.self, forKey: .intensity) ?? d.intensity
        exposure = try c.decodeIfPresent(Double.self, forKey: .exposure) ?? d.exposure
        temperature = try c.decodeIfPresent(Double.self, forKey: .temperature) ?? d.temperature
        contrast = try c.decodeIfPresent(Double.self, forKey: .contrast) ?? d.contrast
        saturation = try c.decodeIfPresent(Double.self, forKey: .saturation) ?? d.saturation
        fade = try c.decodeIfPresent(Double.self, forKey: .fade) ?? d.fade
        grain = try c.decodeIfPresent(Double.self, forKey: .grain) ?? d.grain
        halation = try c.decodeIfPresent(Double.self, forKey: .halation) ?? d.halation
        vignette = try c.decodeIfPresent(Double.self, forKey: .vignette) ?? d.vignette
        lightLeak = try c.decodeIfPresent(Double.self, forKey: .lightLeak) ?? d.lightLeak
        grainType = try c.decodeIfPresent(String.self, forKey: .grainType) ?? d.grainType
        grainSize = try c.decodeIfPresent(Double.self, forKey: .grainSize) ?? d.grainSize
        grainColor = try c.decodeIfPresent(Double.self, forKey: .grainColor) ?? d.grainColor
        bloom = try c.decodeIfPresent(Double.self, forKey: .bloom) ?? d.bloom
        dust = try c.decodeIfPresent(Double.self, forKey: .dust) ?? d.dust
        scratches = try c.decodeIfPresent(Double.self, forKey: .scratches) ?? d.scratches
        filmBurn = try c.decodeIfPresent(Double.self, forKey: .filmBurn) ?? d.filmBurn
        portraitBlur = try c.decodeIfPresent(Double.self, forKey: .portraitBlur) ?? d.portraitBlur
        focusX = try c.decodeIfPresent(Double.self, forKey: .focusX) ?? d.focusX
        focusY = try c.decodeIfPresent(Double.self, forKey: .focusY) ?? d.focusY
        highlights = try c.decodeIfPresent(Double.self, forKey: .highlights) ?? d.highlights
        shadows = try c.decodeIfPresent(Double.self, forKey: .shadows) ?? d.shadows
        clarity = try c.decodeIfPresent(Double.self, forKey: .clarity) ?? d.clarity
        sharpen = try c.decodeIfPresent(Double.self, forKey: .sharpen) ?? d.sharpen
        let cv = try c.decodeIfPresent([Double].self, forKey: .curve) ?? d.curve
        curve = cv.count == 5 ? cv : d.curve
        let h = try c.decodeIfPresent([Double].self, forKey: .hsl) ?? d.hsl
        hsl = h.count == 24 ? h : d.hsl
        splitShadowHue = try c.decodeIfPresent(Double.self, forKey: .splitShadowHue) ?? d.splitShadowHue
        splitShadowSat = try c.decodeIfPresent(Double.self, forKey: .splitShadowSat) ?? d.splitShadowSat
        splitHighHue = try c.decodeIfPresent(Double.self, forKey: .splitHighHue) ?? d.splitHighHue
        splitHighSat = try c.decodeIfPresent(Double.self, forKey: .splitHighSat) ?? d.splitHighSat
        splitBalance = try c.decodeIfPresent(Double.self, forKey: .splitBalance) ?? d.splitBalance
    }
}

/// The full description of an edit, stored with editable photos.
struct FilmRecipe: Codable, Equatable {
    var version = 1
    var lookID: String
    var settings: FilmSettings
    /// Date stamp text burned into the photo, if any.
    var stamp: String? = nil
    /// Crop aspect (width / height), if the photo was cropped to a ratio.
    var aspect: Double? = nil
    /// Digital zoom crop (Frame zoom style), e.g. 1.46 for 35mm on the 24mm lens.
    var zoom: Double? = nil
    /// Random variant for light leak / film burn / dust placement.
    var seed: Int? = nil
    /// Geometry from the editor: quarter turns, straighten angle (degrees), crop aspect override.
    var quarterTurns: Int? = nil
    var straighten: Double? = nil
    /// Free crop: how far it is zoomed in (1 = as big as fits) and where it sits (-1...1, 0 = middle; y down).
    var cropZoom: Double? = nil
    var cropX: Double? = nil
    var cropY: Double? = nil
    /// Border style (FilmBorder raw value) and the text printed on it.
    var border: String? = nil
    var borderText: String? = nil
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
                 defaults: FilmSettings(vignette: 0.15))
    }

    /// Serene's own film looks.
    static let builtIn: [FilmLook] = [
        FilmLook(id: "natural", name: "Natural", lutName: nil,
                 defaults: FilmSettings(vignette: 0)),
        FilmLook(id: "classic_chrome", name: "Chrome", lutName: "classic_chrome",
                 defaults: FilmSettings(vignette: 0.2)),
        FilmLook(id: "classic_neg", name: "Neg", lutName: "classic_neg",
                 defaults: FilmSettings(vignette: 0.25)),
        FilmLook(id: "nostalgic_neg", name: "Nostalgic", lutName: "nostalgic_neg",
                 defaults: FilmSettings(vignette: 0.25)),
        FilmLook(id: "eterna", name: "Eterna", lutName: "eterna",
                 defaults: FilmSettings(vignette: 0.3, grainType: "16mm")),
        FilmLook(id: "velvia", name: "Velvia", lutName: "velvia",
                 defaults: FilmSettings(vignette: 0.2, grainType: "fine")),
        FilmLook(id: "portra_400", name: "Portra", lutName: "portra_400",
                 defaults: FilmSettings(fade: 0.15, vignette: 0.2)),
        FilmLook(id: "gold_200", name: "Gold", lutName: "gold_200",
                 defaults: FilmSettings(fade: 0.1, vignette: 0.25, lightLeak: 0.15)),
        FilmLook(id: "cinestill_800t", name: "800T", lutName: "cinestill_800t",
                 defaults: FilmSettings(vignette: 0.25, grainType: "push")),
        FilmLook(id: "golden_night", name: "Golden Night", lutName: "golden_night",
                 defaults: FilmSettings(vignette: 0.15, bloom: 0.12)),
        FilmLook(id: "ccd_2005", name: "CCD", lutName: "ccd_2005",
                 defaults: FilmSettings(contrast: 0.1, vignette: 0.1)),
        FilmLook(id: "acros", name: "Acros", lutName: "acros",
                 defaults: FilmSettings(vignette: 0.3, grainType: "push")),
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

    /// Grain and halation used to be on by default. Remembered sliders that still hold such an old default
    /// are switched off once; values you set yourself stay.
    static func dropOldGrainDefaults() {
        let d = UserDefaults.standard
        guard !d.bool(forKey: "grainDefaultsOff"),
              let data = d.data(forKey: "adjustByLook"),
              var all = try? JSONDecoder().decode([String: FilmSettings].self, from: data) else {
            d.set(true, forKey: "grainDefaultsOff"); return
        }
        let grain: [String: Double] = ["classic_chrome": 0.25, "classic_neg": 0.3, "nostalgic_neg": 0.3, "eterna": 0.3,
                                       "velvia": 0.15, "portra_400": 0.35, "gold_200": 0.35, "cinestill_800t": 0.4, "acros": 0.45]
        let halation: [String: Double] = ["nostalgic_neg": 0.15, "eterna": 0.15, "cinestill_800t": 0.5]
        for (id, var v) in all {
            let g = grain[id] ?? (id.hasPrefix("pack_") ? 0.15 : id.hasPrefix("user:") ? 0.2 : 0.25)
            if abs(v.grain - g) < 0.001 { v.grain = 0 }
            if let h = halation[id], abs(v.halation - h) < 0.001 { v.halation = 0 }
            all[id] = v
        }
        if let out = try? JSONEncoder().encode(all) { d.set(out, forKey: "adjustByLook") }
        d.set(true, forKey: "grainDefaultsOff")
    }

    static func find(_ id: String) -> FilmLook { LookLibrary.shared.find(id) }
}
