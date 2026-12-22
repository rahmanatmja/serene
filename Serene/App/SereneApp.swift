import SwiftUI

@main
struct SereneApp: App {
    @AppStorage("lang") private var lang = L10n.Lang.system.rawValue

    init() { FilmLook.dropOldGrainDefaults() }

    var body: some Scene {
        WindowGroup {
            CameraScreen()
                // Rebuild the UI when the in-app language changes, so every L() is re-read.
                .id(lang)
                .preferredColorScheme(.dark)
                .statusBarHidden(true)
        }
    }
}
