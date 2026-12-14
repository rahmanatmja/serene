import Foundation

/// In-app language switch (System / Indonesia / English) that applies instantly,
/// without restarting: every UI string goes through `L("English text")`.
final class L10n {
    static let shared = L10n()

    enum Lang: String, CaseIterable, Identifiable {
        case system, id, en
        var id: String { rawValue }
    }

    private var bundles: [String: Bundle] = [:]
    private let lock = NSLock()

    var lang: Lang {
        Lang(rawValue: UserDefaults.standard.string(forKey: "lang") ?? "system") ?? .system
    }

    var code: String {
        switch lang {
        case .id: return "id"
        case .en: return "en"
        case .system:
            let first = Locale.preferredLanguages.first ?? "en"
            return first.hasPrefix("id") || first.hasPrefix("in") ? "id" : "en"
        }
    }

    func bundle() -> Bundle {
        let c = code
        lock.lock(); defer { lock.unlock() }
        if let b = bundles[c] { return b }
        let b = Bundle.main.path(forResource: c, ofType: "lproj").flatMap(Bundle.init(path:)) ?? .main
        bundles[c] = b
        return b
    }
}

/// Localised string for an English key.
func L(_ key: String) -> String {
    L10n.shared.bundle().localizedString(forKey: key, value: key, table: nil)
}

/// Localised format string, e.g. `LF("%d LUTs added", n)`.
func LF(_ key: String, _ args: CVarArg...) -> String {
    String(format: L(key), arguments: args)
}
