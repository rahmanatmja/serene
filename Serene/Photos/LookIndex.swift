import Foundation

/// Which look each photo was made with (asset local identifier → look id).
/// Filled when Serene saves or re-edits a photo; Editable photos without an entry are read from their recipe.
final class LookIndex {
    static let shared = LookIndex()
    private var map: [String: String] = [:]
    private let lock = NSLock()
    private let url: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("look-index.json")

    private init() {
        if let d = try? Data(contentsOf: url), let m = try? JSONDecoder().decode([String: String].self, from: d) {
            map = m
        }
    }

    func look(for assetID: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return map[assetID]
    }

    func set(_ lookID: String?, for assetID: String?) {
        guard let assetID, let lookID else { return }
        lock.lock()
        map[assetID] = lookID
        let copy = map
        lock.unlock()
        DispatchQueue.global(qos: .utility).async { [url] in
            if let d = try? JSONEncoder().encode(copy) { try? d.write(to: url, options: .atomic) }
        }
    }

    var all: [String: String] {
        lock.lock(); defer { lock.unlock() }
        return map
    }
}
