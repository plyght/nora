import AppKit
import CoreBluetooth
import Foundation
import Observation
import Security
import SwiftUI

nonisolated enum DesktopPaths {
    static let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("com.plyght.nora.desktop", isDirectory: true)
    static let live = LiveHeartRateStore(url: directory.appendingPathComponent("live-heart-rate.sqlite"))
    static let snapshot = directory.appendingPathComponent("snapshot.json")
    static let relaySnapshot = directory.appendingPathComponent("relay-snapshot.json")
    static let relayLive = LiveHeartRateStore(url: directory.appendingPathComponent("relay-live.sqlite"))

    static func cachedSnapshot(at url: URL = snapshot) -> HealthSnapshot? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(HealthSnapshot.self, from: data)
    }

    static func save(_ value: HealthSnapshot, at url: URL = snapshot) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}

enum Keychain {
    private static func query(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.plyght.nora.desktop",
            kSecAttrAccount as String: account,
        ]
    }

    static func loadKey(_ account: String = "ring-auth-key") -> String? {
        var match = query(account)
        match[kSecReturnData as String] = true
        var found: CFTypeRef?
        guard SecItemCopyMatching(match as CFDictionary, &found) == errSecSuccess,
              let data = found as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func saveKey(_ key: String, account: String = "ring-auth-key") throws {
        let query = query(account)
        let data = [kSecValueData as String: Data(key.utf8)]
        var status = SecItemUpdate(query as CFDictionary, data as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(data) { _, new in new } as CFDictionary, nil)
        }
        if status != errSecSuccess {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    static func deleteKey() {
        SecItemDelete(query("ring-auth-key") as CFDictionary)
    }

    static func normalized(_ input: String) -> String? {
        let key = input.lowercased().filter { !$0.isWhitespace && $0 != ":" }
        return key.utf8.count == 32 && key.allSatisfy { "0123456789abcdef".contains($0) } ? key : nil
    }
}

nonisolated extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}

nonisolated enum Palette {
    static let stageAwake = Color(red: 0.84, green: 0.64, blue: 0.43)
    static let stageREM = Color(red: 0.65, green: 0.60, blue: 0.97)
    static let stageLight = Color(red: 0.43, green: 0.55, blue: 0.89)
    static let stageDeep = Color(red: 0.30, green: 0.35, blue: 0.67)
    static let good = Color(red: 0.24, green: 0.63, blue: 0.44)
    static let caution = Color(red: 0.80, green: 0.60, blue: 0.24)
    static let attention = Color(red: 0.88, green: 0.42, blue: 0.35)
    static let textSecondary = Color.secondary
    static let heart = Color(red: 0.88, green: 0.33, blue: 0.43)
}

@MainActor
@Observable
final class RingLocator {
    private(set) var lastSeen = UserDefaults.standard.object(forKey: "ring.lastSeen") as? Date

    func ringConnected() {
        ringStillConnected()
    }

    func ringStillConnected() {
        lastSeen = .now
        UserDefaults.standard.set(lastSeen, forKey: "ring.lastSeen")
    }

    func ringDisconnected() {
        ringStillConnected()
    }
}

@MainActor
@Observable
final class LiveFeed {
    enum State {
        case idle, connecting, waitingForSignal, noSignal, streaming
    }

    private(set) var state = State.idle
    private(set) var ringSessionID: UUID?
    private(set) var beatCount = 0
    private(set) var last: LiveHeartRateReading?
    private var readings: [LiveHeartRateReading] = []

    var samples: [(Date, Double)] {
        readings.map { ($0.date, $0.bpm) }
    }

    var stressSamples: [TimedValue] {
        readings.suffix(120).compactMap { reading in
            reading.stress.map { TimedValue(date: reading.date, value: $0) }
        }
    }

    private let store: LiveHeartRateStore?

    init(store: LiveHeartRateStore? = DesktopPaths.live) {
        self.store = store
    }

    func attach(stop _: @escaping () -> Void) -> UUID {
        let id = UUID()
        ringSessionID = id
        state = .connecting
        return id
    }

    func update(state: State) {
        self.state = state
    }

    func reset() {
        detach()
        readings = []
        last = nil
    }

    func detach() {
        ringSessionID = nil
        state = .idle
    }

    func restore() async {
        let history = await store?.recent() ?? []
        guard readings.isEmpty else { return }
        readings = history
        last = history.last
    }

    func ingestRingBeat(_ beat: LiveBeat, sessionID: UUID) {
        guard ringSessionID == sessionID else { return }
        let reading = LiveHeartRateReading(
            date: Date(timeIntervalSince1970: beat.unixMs / 1000),
            bpm: beat.smoothedBpm,
            hrv: beat.rmssdMs,
            stress: beat.stress
        )
        ingest(reading)
    }

    func ingest(_ reading: LiveHeartRateReading) {
        guard last.map({ $0.date < reading.date }) ?? true else { return }
        store?.record(reading)
        last = reading
        readings.append(reading)
        if readings.count > 900 { readings.removeFirst(readings.count - 900) }
        beatCount += 1
        state = .streaming
    }
}

@MainActor
@Observable
final class RingDiscovery: NSObject, @preconcurrency CBCentralManagerDelegate {
    struct Candidate: Identifiable, Equatable {
        let id: UUID
        let name: String
        var signal: Int
    }

    private(set) var status = "Search for nearby rings."
    private(set) var candidates: [Candidate] = []
    private(set) var scanning = false
    private var central: CBCentralManager?
    private var expiry: Task<Void, Never>?

    func start() {
        stop()
        candidates = []
        scanning = true
        status = "Looking for your ring…"
        if let central {
            centralManagerDidUpdateState(central)
        } else {
            central = CBCentralManager(delegate: self, queue: .main)
        }
    }

    func stop() {
        expiry?.cancel()
        expiry = nil
        if let central, central.isScanning { central.stopScan() }
        scanning = false
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard scanning else { return }
        switch central.state {
        case .poweredOn:
            for peer in central.retrieveConnectedPeripherals(withServices: [RingGATT.service]) {
                remember(peer, name: peer.name ?? "Oura Ring", signal: 0)
            }
            central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
            expiry?.cancel()
            expiry = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(40)) } catch { return }
                guard let self, self.scanning else { return }
                self.stop()
                self.status = self.candidates.isEmpty ? "No ring found. Place it on the charger and try again." : "Select your ring."
            }
        case .poweredOff:
            status = "Turn on Bluetooth in System Settings."
            stop()
        case .unauthorized:
            status = "Allow Nora to use Bluetooth in System Settings."
            stop()
        case .unsupported:
            status = "This Mac does not support Bluetooth Low Energy."
            stop()
        default:
            break
        }
    }

    func centralManager(
        _: CBCentralManager, didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any], rssi RSSI: NSNumber
    ) {
        guard scanning else { return }
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? "Oura Ring"
        let service = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID])?.contains(RingGATT.service) == true
        let named = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? ""
        guard service || named.localizedCaseInsensitiveContains("oura") else { return }
        guard (advertisementData[CBAdvertisementDataIsConnectable] as? Bool) != false else { return }
        remember(peripheral, name: name, signal: RSSI.intValue)
    }

    private func remember(_ peripheral: CBPeripheral, name: String, signal: Int) {
        if let index = candidates.firstIndex(where: { $0.id == peripheral.identifier }) {
            guard candidates[index].signal != signal || candidates[index].name != name else { return }
            candidates[index] = Candidate(id: peripheral.identifier, name: name, signal: signal)
        } else {
            candidates.append(Candidate(id: peripheral.identifier, name: name, signal: signal))
        }
        candidates.sort { $0.signal > $1.signal }
        status = "Select your ring."
    }
}
