import CoreBluetooth
import CoreLocation
import Observation

/// "Find my ring", two ways:
///
/// 1. **Last seen** — while Nora is connected to the ring, the phone's location is the
///    ring's location (it's within BLE range). Nora keeps that fix fresh and, the moment
///    the link drops, pins it with a timestamp: "last seen here, 9:42 pm".
/// 2. **Nearby** — when the ring is in Bluetooth range, its signal strength (RSSI) is
///    turned into a warmer/colder proximity reading for hunting it down in a room.
///
/// Apple's Find My network needs Find My-certified hardware; a ring without it can only
/// be located by our own phone, which is exactly what this does.
@Observable
final class RingLocator: NSObject, CLLocationManagerDelegate {
    struct Sighting: Codable, Equatable {
        var latitude: Double
        var longitude: Double
        var accuracy: Double
        var date: Date
        /// True while the ring is connected right now (the fix is "live").
        var connected: Bool

        var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
    }

    private(set) var lastSeen: Sighting? = RingLocator.loadSighting()
    private(set) var authorization: CLAuthorizationStatus = .notDetermined

    private let manager = CLLocationManager()
    private var connected = false

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        authorization = manager.authorizationStatus
    }

    func requestPermission() {
        if manager.authorizationStatus == .notDetermined {
            manager.requestWhenInUseAuthorization()
        } else if manager.authorizationStatus == .authorizedWhenInUse {
            // "Always" lets the last-seen pin update when the link drops in the background.
            manager.requestAlwaysAuthorization()
        }
    }

    // MARK: Ring link events (from RingConnection)

    func ringConnected() {
        connected = true
        refresh()
    }

    func ringDisconnected() {
        connected = false
        if var s = lastSeen, s.connected {
            s.connected = false
            s.date = .now
            save(s)
        }
        refresh()   // one last fix right at the drop
    }

    /// Called on each sync while connected, keeping the pin fresh.
    func ringStillConnected() { refresh() }

    private func refresh() {
        guard manager.authorizationStatus == .authorizedAlways
                || manager.authorizationStatus == .authorizedWhenInUse else { return }
        manager.requestLocation()
    }

    // MARK: CLLocationManagerDelegate

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        let fix = (loc.coordinate.latitude, loc.coordinate.longitude, loc.horizontalAccuracy)
        Task { @MainActor in self.record(fix) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in
            self.authorization = status
            self.refresh()
        }
    }

    private func record(_ fix: (Double, Double, Double)) {
        // A fix only describes the ring while connected, or as the final fix at a drop.
        let justDropped = !connected && (lastSeen.map { Date.now.timeIntervalSince($0.date) < 60 } ?? true)
        guard connected || justDropped else { return }
        save(Sighting(latitude: fix.0, longitude: fix.1, accuracy: fix.2,
                      date: connected ? .now : (lastSeen?.date ?? .now), connected: connected))
    }

    private func save(_ s: Sighting) {
        lastSeen = s
        if let data = try? JSONEncoder().encode(s) { UserDefaults.standard.set(data, forKey: "ring.lastSeen") }
    }

    private static func loadSighting() -> Sighting? {
        UserDefaults.standard.data(forKey: "ring.lastSeen").flatMap { try? JSONDecoder().decode(Sighting.self, from: $0) }
    }
}

/// Turns a stream of RSSI readings into a smoothed proximity: 0 (lost) … 1 (touching).
/// RSSI is noisy (body, walls, orientation), so it's averaged and mapped to coarse,
/// honest bands rather than fake metres.
nonisolated struct Proximity: Equatable, Sendable {
    var rssi: Double?
    var level: Double { rssi.map { (($0 + 95) / 55).clamped(to: 0...1) } ?? 0 }

    var band: String {
        guard let rssi else { return "Searching" }
        switch rssi {
        case (-55.0)...: return "Right here"
        case -67.0 ..< -55.0: return "Very close"
        case -78.0 ..< -67.0: return "Nearby"
        default: return "In range — far"
        }
    }

    mutating func add(_ value: Double) {
        guard value < 0, value > -110 else { return }   // 127 = unavailable
        rssi = rssi.map { $0 * 0.7 + value * 0.3 } ?? value
    }
}

/// Scans for the ring's advertisements (when not connected) and reports RSSI
/// continuously for the hot/cold finder. Duplicate reports on, so it updates ~10×/s.
nonisolated final class RingFinderScanner: NSObject, CBCentralManagerDelegate, @unchecked Sendable {
    private var central: CBCentralManager!
    private let queue = DispatchQueue(label: "nora.ring.finder")
    private let target: UUID?
    private let onRSSI: @Sendable (Double) -> Void

    init(target: UUID?, onRSSI: @escaping @Sendable (Double) -> Void) {
        self.target = target
        self.onRSSI = onRSSI
        super.init()
        central = CBCentralManager(delegate: self, queue: queue)
    }

    func stop() { queue.async { self.central.stopScan() } }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central.state == .poweredOn else { return }
        central.scanForPeripherals(withServices: [RingGATT.service],
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        if let target, peripheral.identifier != target { return }
        onRSSI(RSSI.doubleValue)
    }
}
