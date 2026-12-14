import Foundation

/// A saved combination of look + slider settings ("my own camera").
struct UserPreset: Codable, Identifiable, Equatable {
    var id: String = UUID().uuidString
    var name: String
    var lookID: String
    var settings: FilmSettings
}

/// Favourite looks and user presets, persisted in UserDefaults.
final class PresetStore: ObservableObject {
    static let shared = PresetStore()

    @Published private(set) var favorites: [String] = []
    @Published private(set) var presets: [UserPreset] = []

    private let favKey = "favoriteLooks"
    private let presetKey = "userPresets"

    init() {
        favorites = UserDefaults.standard.stringArray(forKey: favKey) ?? []
        if let data = UserDefaults.standard.data(forKey: presetKey),
           let list = try? JSONDecoder().decode([UserPreset].self, from: data) {
            presets = list
        }
    }

    func isFavorite(_ id: String) -> Bool { favorites.contains(id) }

    func toggleFavorite(_ id: String) {
        if let i = favorites.firstIndex(of: id) { favorites.remove(at: i) } else { favorites.append(id) }
        UserDefaults.standard.set(favorites, forKey: favKey)
    }

    func addPreset(name: String, lookID: String, settings: FilmSettings) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        presets.append(UserPreset(name: trimmed.isEmpty ? L("Preset") : trimmed, lookID: lookID, settings: settings))
        savePresets()
    }

    func deletePreset(_ preset: UserPreset) {
        presets.removeAll { $0.id == preset.id }
        savePresets()
    }

    private func savePresets() {
        if let data = try? JSONEncoder().encode(presets) {
            UserDefaults.standard.set(data, forKey: presetKey)
        }
    }
}

/// Copy / paste of an edit between photos in the gallery.
enum RecipeClipboard {
    static var recipe: FilmRecipe?
}
