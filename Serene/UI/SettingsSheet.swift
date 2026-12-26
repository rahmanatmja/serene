import SwiftUI

struct SettingsSheet: View {
    @State private var exported: URL?
    @State private var dataMessage: String?
    @State private var geminiKey = GeminiKey.value
    @AppStorage("useGemini") private var useGemini = true
    @AppStorage(ShutterFeedback.soundKey) private var shutterSound = ShutterSound.slr.rawValue
    @AppStorage(ShutterFeedback.hapticKey) private var shutterHaptic = true
    @AppStorage("saveLocation") private var saveLocation = true
    @ObservedObject var camera: CameraModel
    @Environment(\.dismiss) private var dismiss
    @AppStorage("lang") private var lang = L10n.Lang.system.rawValue
    @AppStorage("showGrid") private var showGrid = false
    @AppStorage("showLevel") private var showLevel = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker(L("Language"), selection: $lang) {
                        Text(L("System")).tag(L10n.Lang.system.rawValue)
                        Text("Bahasa Indonesia").tag(L10n.Lang.id.rawValue)
                        Text("English").tag(L10n.Lang.en.rawValue)
                    }
                } header: { Text(L("Language")) }

                Section {
                    Toggle(L("Grid"), isOn: $showGrid)
                    Toggle(L("Level"), isOn: $showLevel)
                    Picker(L("Viewfinder"), selection: $camera.fullLayout) {
                        Text(L("Card")).tag(false)
                        Text(L("Full screen")).tag(true)
                    }
                    Picker(L("Digital zoom"), selection: $camera.zoomStyle) {
                        Text(L("Frame")).tag(ZoomStyle.frame)
                        Text(L("Zoom in")).tag(ZoomStyle.full)
                    }
                    Toggle(L("Histogram"), isOn: $camera.showHistogram)
                    Toggle(L("Zebra (overexposed areas)"), isOn: $camera.showZebra)
                    Toggle(L("Focus peaking (manual focus)"), isOn: $camera.peaking)
                } header: {
                    Text(L("Viewfinder"))
                } footer: {
                    Text(L("Tap to focus, hold to lock AE/AF, drag up/down to change brightness, pinch to zoom.\n\nFull screen: the preview fills the screen and the photo is exactly what you see.\n\nDigital zoom — Frame: the preview stays wide and a frame shows what will be captured. Zoom in: the preview zooms in."))
                }

                Section {
                    Toggle(L("Automatic macro"), isOn: $camera.macroEnabled)
                        .disabled(camera.nativeLensesOnly)
                    Toggle(L("Native lenses only"), isOn: $camera.nativeLensesOnly)
                    Toggle(L("Real lenses in video (13, 24, 77)"), isOn: $camera.nativeVideo)
                    Toggle(L("Mirror front camera"), isOn: $camera.mirrorFront)
                    Toggle(L("Remember Adjust per look"), isOn: $camera.rememberAdjust)
                    Toggle(L("Save location (for the map)"), isOn: $saveLocation)
                        .onChange(of: saveLocation) { _, _ in LocationTagger.shared.start() }
                    Toggle("Apple ProRAW", isOn: $camera.proRAW)
                        .disabled(!camera.proRAWSupported)
                    Toggle(L("48MP (main camera)"), isOn: $camera.highRes)
                } header: {
                    Text(L("Camera"))
                } footer: {
                    Text(L("Automatic macro: the camera switches to the ultra wide when you get close. Turn it off to stop sudden lens changes.\n\nNative lenses only: .5 / 1 / 3 always use the real lens, so 3x never falls back to a crop of the main camera in low light. The cropped 2x button is hidden.\n\nApple ProRAW: in Bake mode the look is developed from RAW; in Editable mode the DNG (about 25 MB) is kept."))
                }

                Section {
                    Picker(L("Shutter sound"), selection: $shutterSound) {
                        ForEach(ShutterSound.allCases) { Text($0.label).tag($0.rawValue) }
                    }
                    .onChange(of: shutterSound) { _, v in
                        if let s = ShutterSound(rawValue: v) { ShutterFeedback.shared.preview(s) }
                    }
                    Toggle(L("Shutter vibration"), isOn: $shutterHaptic)
                } header: {
                    Text(L("Shutter"))
                } footer: {
                    Text(L("Follows the ring/silent switch. Some countries don't allow the iPhone's own shutter sound to be turned off."))
                }

                Section {
                    Toggle(L("Film look (24 fps, 2.39:1 in landscape)"), isOn: $camera.cinematic)
                    Toggle("4K", isOn: $camera.video4K)
                    Picker(L("Frame rate"), selection: $camera.videoFPS) {
                        Text("24 fps").tag(24)
                        Text("30 fps").tag(30)
                        Text("60 fps").tag(60)
                    }
                    Picker(L("Stabilisation"), selection: $camera.steady) {
                        ForEach(CameraModel.Steady.allCases) { Text($0.label).tag($0) }
                    }
                    Picker(L("Video size"), selection: $camera.smallVideo) {
                        Text(L("High")).tag(false)
                        Text(L("Small")).tag(true)
                    }
                } header: {
                    Text(L("Video"))
                } footer: {
                    Text(L("4K applies the look to every frame live, which is heavy: if the video stutters, use 1080p.\n\nStabilisation: Natural keeps the feel of walking and only softens small shakes. Strong is for standing still.\n\nVideo size: Small is about half of High."))
                }

                Section {
                    Picker(L("Save mode"), selection: $camera.saveMode) {
                        ForEach(SaveMode.allCases) { m in Text(L(m.title)).tag(m) }
                    }
                } header: {
                    Text(L("Saving"))
                } footer: {
                    Text(L("Bake: the look is burned in and the original is not kept (smaller).\nEditable: the original is kept with the look recipe, so you can re-edit it in Serene or revert it in Photos.\n\nEverything goes to the \"Serene\" album in Photos."))
                }

                Section {
                    SecureField(L("Gemini API key"), text: $geminiKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onChange(of: geminiKey) { _, v in GeminiKey.value = v }
                    if !geminiKey.isEmpty { Toggle(L("Use Gemini for framing"), isOn: $useGemini) }
                    if let u = URL(string: "https://aistudio.google.com/apikey") { Link(L("Get a free key"), destination: u) }
                } header: {
                    Text(L("AI framing"))
                } footer: {
                    Text(L("Each tap on the wand sends one viewfinder picture to Google. On the free tier Google may use it to improve its products and people may review it, so don't use it for client work or people who don't want that. Without a key, everything stays on the iPhone."))
                }

                Section {
                    Button(L("Save data to a file")) {
                        if let u = DataTransfer.export() { exported = u } else { dataMessage = L("Could not create the file.") }
                    }
                    Button(L("Load data from a file")) { DataTransfer.shared.pick { dataMessage = $0 } }
                } header: {
                    Text(L("Move Serene"))
                } footer: {
                    Text(L("Settings, sliders, presets, your own LUTs and film rolls. For moving from LiveContainer to a normal installation. Your photos are in the Photos app and stay there."))
                }

                Section {
                    HStack {
                        Text(L("Version"))
                        Spacer()
                        Text(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .sheet(isPresented: Binding(get: { exported != nil }, set: { if !$0 { exported = nil } })) {
                if let exported { ShareSheet(items: [exported]) }
            }
            .alert(L("Move Serene"), isPresented: Binding(get: { dataMessage != nil }, set: { if !$0 { dataMessage = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(dataMessage ?? "") }
            .navigationTitle(L("Settings"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("Done")) { dismiss() }
                }
            }
        }
    }
}
