import SwiftUI

/// Start / end a film roll (from the ••• panel).
struct RollSheet: View {
    @ObservedObject var camera: CameraModel
    @ObservedObject private var store = RollStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var size = 24
    @State private var delay: TimeInterval = 0

    private let delays: [(String, TimeInterval)] = [
        ("Right away", 0), ("1 hour", 3600), ("Next day", 86400),
    ]

    var body: some View {
        NavigationStack {
            Form {
                if let roll = store.active {
                    Section {
                        HStack {
                            Image(systemName: "film").font(.title2)
                            VStack(alignment: .leading) {
                                Text(roll.name).font(.headline)
                                Text(FilmLook.find(roll.lookID).name).font(.subheadline).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text("\(roll.shots.count) / \(roll.size)").font(.title3.monospacedDigit())
                        }
                        ProgressView(value: Double(roll.shots.count), total: Double(roll.size))
                    } footer: {
                        Text(L("Photos stay hidden until the roll is finished and developed."))
                    }
                    Section {
                        Button(L("Finish roll now"), role: .destructive) {
                            store.finishActive()
                            dismiss()
                        }
                    }
                } else {
                    Section {
                        Picker(L("Exposures"), selection: $size) {
                            Text("12").tag(12); Text("24").tag(24); Text("36").tag(36)
                        }
                        .pickerStyle(.segmented)
                        Picker(L("Develop"), selection: $delay) {
                            ForEach(delays, id: \.1) { Text(L($0.0)).tag($0.1) }
                        }
                    } header: {
                        Text(LF("Film: %@", camera.look.name))
                    } footer: {
                        Text(L("Like a disposable camera: you can't see the photos until the roll is full and developed. The look stays loaded for the whole roll."))
                    }
                    Section {
                        Button(L("Load film")) {
                            camera.startRoll(size: size, delay: delay)
                            dismiss()
                        }
                        .font(.headline)
                    }
                }
            }
            .navigationTitle(L("Film roll"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(L("Done")) { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }
}

/// List of rolls: in camera, at the lab (countdown), ready to develop, developed.
struct RollsView: View {
    @ObservedObject private var store = RollStore.shared
    @State private var developing: String?
    @State private var now = Date()
    private let tick = Timer.publish(every: 30, on: .main, in: .common).autoconnect()

    var body: some View {
        List {
            if store.rolls.isEmpty {
                Text(L("No rolls yet. Load one from the ••• menu on the camera."))
                    .foregroundStyle(.secondary)
            }
            ForEach(store.rolls) { roll in
                HStack(spacing: 12) {
                    Image(systemName: roll.developed ? "photo.stack" : "film")
                        .font(.title2).frame(width: 34)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(roll.name).font(.headline)
                        Text("\(FilmLook.find(roll.lookID).name) · \(roll.shots.count)/\(roll.size)")
                            .font(.caption).foregroundStyle(.secondary)
                        Text(status(roll)).font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !roll.developed && roll.finishedAt != nil && roll.isReady {
                        Button {
                            developing = roll.id
                            store.develop(roll) { _ in developing = nil }
                        } label: {
                            if developing == roll.id { ProgressView() } else { Text(L("Develop")) }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.yellow)
                        .foregroundStyle(.black)
                    }
                }
                .swipeActions {
                    if roll.finishedAt != nil {
                        Button(role: .destructive) { store.delete(roll) } label: { Label(L("Delete"), systemImage: "trash") }
                    }
                }
            }
        }
        .navigationTitle(L("Film rolls"))
        .onReceive(tick) { now = $0 }
    }

    private func status(_ r: FilmRoll) -> String {
        if r.developed { return L("Developed — in your gallery") }
        guard let ready = r.readyAt else { return L("In the camera") }
        if now >= ready { return L("Ready to develop") }
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .full
        return LF("At the lab — ready %@", f.localizedString(for: ready, relativeTo: now))
    }
}
