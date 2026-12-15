import UIKit
import UniformTypeIdentifiers

/// Picks .cube files with a UIKit document picker in *copy* mode: the files arrive as plain copies,
/// so no security-scoped access is needed (this is what failed under LiveContainer / inside sheets).
final class LUTImporter: NSObject, UIDocumentPickerDelegate {
    static let shared = LUTImporter()
    private var completion: ((ImportResult) -> Void)?

    struct ImportResult {
        var added: [String] = []
        var failed: [(String, String)] = []   // (file, reason)
    }

    func present(completion: @escaping (ImportResult) -> Void) {
        self.completion = completion
        var types: [UTType] = [.data, .plainText, .text]
        if let cube = UTType(filenameExtension: "cube") { types.insert(cube, at: 0) }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.allowsMultipleSelection = true
        picker.delegate = self
        guard let top = Self.topController() else {
            completion(ImportResult(failed: [("", L("Could not open Files"))]))
            return
        }
        top.present(picker, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        let r = LookLibrary.shared.importFiles(urls)
        completion?(r)
        completion = nil
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        completion = nil
    }

    static func topController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first { $0.isKeyWindow } ?? scenes.first?.windows.first
        var top = window?.rootViewController
        while let next = top?.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }
}
