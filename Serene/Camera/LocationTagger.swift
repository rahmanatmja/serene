import CoreLocation

/// Keeps a rough current location so new photos can be placed on the map.
final class LocationTagger: NSObject, CLLocationManagerDelegate {
    static let shared = LocationTagger()
    private let manager = CLLocationManager()
    private(set) var current: CLLocation?

    var enabled: Bool {
        (UserDefaults.standard.object(forKey: "saveLocation") as? Bool) ?? true
    }

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.distanceFilter = 50
    }

    func start() {
        guard enabled else { stop(); return }
        switch manager.authorizationStatus {
        case .notDetermined: manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse, .authorizedAlways: manager.startUpdatingLocation()
        default: break
        }
    }

    func stop() { manager.stopUpdatingLocation() }

    /// Location for a photo taken now (nil when off, denied or stale).
    var forPhoto: CLLocation? {
        guard enabled, let c = current, abs(c.timestamp.timeIntervalSinceNow) < 600 else { return nil }
        return c
    }

    func locationManagerDidChangeAuthorization(_ m: CLLocationManager) {
        if enabled, m.authorizationStatus == .authorizedWhenInUse || m.authorizationStatus == .authorizedAlways {
            m.startUpdatingLocation()
        }
    }

    func locationManager(_ m: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        current = locations.last
    }
}
