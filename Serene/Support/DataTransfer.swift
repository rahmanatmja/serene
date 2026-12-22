import UIKit
import UniformTypeIdentifiers

/// Moves everything that lives inside the app (settings, sliders, presets, own LUTs, film rolls, look index)
/// to another installation, e.g. from LiveContainer to a normal one. Photos are in the Photos library anyway.
final class DataTransfer: NSObject, UIDocumentPickerDelegate {
    static let shared = DataTransfer()
    private var completion: ((String) -> Void)?
    private static var documents: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }

    /// Keys iOS (or LiveContainer) puts into the app's settings itself.
    private static let foreign = ["Apple", "NS", "AK", "com.apple", "INNext", "PK", "WebKit", "LC", "UI", "MetalCapture"]

    /// One file with everything in it.
    static func export() -> URL? {
        var files: [String: Data] = [:]
        let root = documents.resolvingSymlinksInPath().path + "/"
        if let e = FileManager.default.enumerator(at: documents, includingPropertiesForKeys: [.isRegularFileKey]) {
            for case let u as URL in e {
                guard (try? u.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                      let d = try? Data(contentsOf: u) else { continue }
                let p = u.resolvingSymlinksInPath().path
                if p.hasPrefix(root) { files[String(p.dropFirst(root.count))] = d }
            }
        }
        let settings = UserDefaults.standard.dictionaryRepresentation().filter { kv in
            !foreign.contains { kv.key.hasPrefix($0) }
                && PropertyListSerialization.propertyList(kv.value, isValidFor: .binary)
        }
        let all: [String: Any] = ["serene": 1, "settings": settings, "files": files]
        guard let data = try? PropertyListSerialization.data(fromPropertyList: all, format: .binary, options: 0) else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Serene \(f.string(from: Date())).serenedata")
        do { try data.write(to: url, options: .atomic); return url } catch { return nil }
    }

    func pick(completion: @escaping (String) -> Void) {
        self.completion = completion
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data, .item], asCopy: true)
        picker.delegate = self
        LUTImporter.topController()?.present(picker, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        let ok = urls.first.map(Self.restore) ?? false
        completion?(ok ? L("Done. Close Serene completely and open it again.") : L("This is not a Serene data file."))
        completion = nil
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { completion = nil }

    private static func restore(_ url: URL) -> Bool {
        guard let d = try? Data(contentsOf: url),
              let all = (try? PropertyListSerialization.propertyList(from: d, format: nil)) as? [String: Any],
              all["serene"] != nil else { return false }
        let root = documents.standardizedFileURL
        for (name, data) in all["files"] as? [String: Data] ?? [:] {
            let to = root.appendingPathComponent(name).standardizedFileURL
            guard to.path.hasPrefix(root.path + "/") else { continue }      // never outside the app's own folder
            try? FileManager.default.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: to, options: .atomic)
        }
        for (k, v) in all["settings"] as? [String: Any] ?? [:] { UserDefaults.standard.set(v, forKey: k) }
        return true
    }
}
