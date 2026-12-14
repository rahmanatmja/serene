import SwiftUI

struct SettingsSheet: View {
    @ObservedObject var camera: CameraModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Macro otomatis", isOn: $camera.macroEnabled)
                        .disabled(camera.nativeLensesOnly)
                    Toggle("Lensa native saja", isOn: $camera.nativeLensesOnly)
                    Toggle("Apple ProRAW", isOn: $camera.proRAW)
                        .disabled(!camera.proRAWSupported)
                } header: {
                    Text("Kamera")
                } footer: {
                    Text("Macro otomatis: kamera pindah ke ultra wide saat objek dekat. Matikan kalau nggak mau gambar tiba-tiba ganti lensa.\n\nLensa native saja: tombol .5 / 1 / 3 selalu pakai lensa aslinya. Tele 3x nggak akan diganti crop dari lensa utama walau gelap. Tombol 2x (crop) disembunyikan, dan macro otomatis mati.\n\nApple ProRAW: foto diambil dalam RAW (DNG). Mode Bake: look diolah dari RAW lalu disimpan HEIC. Mode Editable: DNG asli ikut disimpan (file besar, ±25 MB per foto).")
                }

                Section {
                    Picker("Mode simpan", selection: $camera.saveMode) {
                        ForEach(SaveMode.allCases) { m in
                            Text(m.title).tag(m)
                        }
                    }
                } header: {
                    Text("Simpan")
                } footer: {
                    Text("Bake: filter langsung dicetak, foto asli tidak disimpan (hemat).\nEditable: foto asli disimpan bersama resep filter, bisa diedit ulang di galeri Serene atau di-revert di app Photos.\n\nSemua foto masuk album \"Serene\" di Photos.")
                }
            }
            .navigationTitle("Pengaturan")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Selesai") { dismiss() }
                }
            }
        }
    }
}
