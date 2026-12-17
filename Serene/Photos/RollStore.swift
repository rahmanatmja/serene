import Foundation
import Photos
import CoreLocation
import UserNotifications
import UIKit

/// A film roll: shots stay hidden inside the app until the roll is finished and "developed".
struct FilmRoll: Codable, Identifiable, Equatable {
    var id: String = UUID().uuidString
    var name: String
    var lookID: String
    var size: Int                 // 12 / 24 / 36
    var developDelay: TimeInterval
    var started = Date()
    var shots: [Shot] = []
    var finishedAt: Date?
    var developed = false

    struct Shot: Codable, Equatable {
        var file: String
        var date: Date
        var lat: Double? = nil
        var lon: Double? = nil
    }

    var isFull: Bool { shots.count >= size }
    var readyAt: Date? { finishedAt.map { $0.addingTimeInterval(developDelay) } }
    var isReady: Bool { if let r = readyAt { return Date() >= r } else { return false } }
}

final class RollStore: ObservableObject {
    static let shared = RollStore()

    @Published private(set) var rolls: [FilmRoll] = []
    var active: FilmRoll? { rolls.first { $0.finishedAt == nil } }

    private let folder: URL = {
        let u = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Rolls")
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()
    private var indexURL: URL { folder.appendingPathComponent("rolls.json") }
    private let lock = NSLock()

    private init() {
        if let d = try? Data(contentsOf: indexURL), let r = try? JSONDecoder().decode([FilmRoll].self, from: d) {
            rolls = r
        }
    }

    private func save() {
        if let d = try? JSONEncoder().encode(rolls) { try? d.write(to: indexURL, options: .atomic) }
    }

    func start(lookID: String, size: Int, delay: TimeInterval) {
        guard active == nil else { return }
        let n = rolls.count + 1
        rolls.insert(FilmRoll(name: LF("Roll %d", n), lookID: lookID, size: size, developDelay: delay), at: 0)
        save()
    }

    /// Stores a finished (baked) shot. Returns shots taken / roll size, or nil when no roll is active.
    @discardableResult
    func addShot(_ data: Data, ext: String = "heic") -> (Int, Int)? {
        lock.lock(); defer { lock.unlock() }
        guard let i = rolls.firstIndex(where: { $0.finishedAt == nil }) else { return nil }
        let name = "\(rolls[i].id)-\(rolls[i].shots.count + 1).\(ext)"
        do { try data.write(to: folder.appendingPathComponent(name), options: .atomic) } catch { return nil }
        var roll = rolls[i]
        let loc = LocationTagger.shared.forPhoto
        roll.shots.append(.init(file: name, date: Date(), lat: loc?.coordinate.latitude, lon: loc?.coordinate.longitude))
        if roll.isFull { roll.finishedAt = Date() }
        let result = (roll.shots.count, roll.size)
        DispatchQueue.main.async {
            if let j = self.rolls.firstIndex(where: { $0.id == roll.id }) { self.rolls[j] = roll }
            self.save()
            if roll.finishedAt != nil { self.notifyWhenReady(roll) }
        }
        return result
    }

    /// End early (fewer shots than the roll holds).
    func finishActive() {
        guard let i = rolls.firstIndex(where: { $0.finishedAt == nil }) else { return }
        if rolls[i].shots.isEmpty { rolls.remove(at: i) } else {
            rolls[i].finishedAt = Date()
            notifyWhenReady(rolls[i])
        }
        save()
    }

    /// Develop: move every shot into the Serene album (with its original date), then delete the hidden files.
    func develop(_ roll: FilmRoll, completion: @escaping (Bool) -> Void) {
        let urls = roll.shots.map { s -> (URL, Date, CLLocation?) in
            let loc = s.lat.flatMap { lat in s.lon.map { CLLocation(latitude: lat, longitude: $0) } }
            return (folder.appendingPathComponent(s.file), s.date, loc)
        }
        PhotoLibrary.shared.saveRoll(urls, lookID: roll.lookID) { ok in
            DispatchQueue.main.async {
                if ok, let i = self.rolls.firstIndex(where: { $0.id == roll.id }) {
                    self.rolls[i].developed = true
                    for (u, _, _) in urls { try? FileManager.default.removeItem(at: u) }
                    self.save()
                }
                completion(ok)
            }
        }
    }

    func delete(_ roll: FilmRoll) {
        for s in roll.shots { try? FileManager.default.removeItem(at: folder.appendingPathComponent(s.file)) }
        rolls.removeAll { $0.id == roll.id }
        save()
    }

    private func notifyWhenReady(_ roll: FilmRoll) {
        guard let ready = roll.readyAt, ready > Date().addingTimeInterval(5) else { return }
        let c = UNUserNotificationCenter.current()
        c.requestAuthorization(options: [.alert, .sound]) { ok, _ in
            guard ok else { return }
            let content = UNMutableNotificationContent()
            content.title = L("Your film is developed")
            content.body = LF("%@ is ready to view in Serene.", roll.name)
            let t = UNTimeIntervalNotificationTrigger(timeInterval: ready.timeIntervalSinceNow, repeats: false)
            c.add(UNNotificationRequest(identifier: "roll-\(roll.id)", content: content, trigger: t))
        }
    }
}
