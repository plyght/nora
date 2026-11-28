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
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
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

    static func deleteKey(_ account: String = "ring-auth-key") {
        SecItemDelete(query(account) as CFDictionary)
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

/// Chart styling shared with the iPhone's charts (ios/Nora/Design/Components.swift),
/// which the copied chart files use by name.
enum ChartStyle {
    static let lineWidth: CGFloat = 1.8
    static var line: StrokeStyle { StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round) }
    static let axisLabel = Palette.textSecondary
    static let gridLine = Palette.hairline
    static let reference = Palette.textSecondary.opacity(0.75)
    static var referenceLine: StrokeStyle { StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [1.5, 5]) }
}

/// Nora's colour system, matching the iPhone app's `Palette` (ios/Nora/Design/Palette.swift)
/// hex for hex. Dark-first; every hue has a light variant tuned for paper-white.
/// Stress uses a muted coral rather than the iPhone's wheat so nothing reads as gold.
nonisolated enum Palette {
    // Surfaces
    static let canvas = dynamic(dark: 0x0F0F0F, light: 0xF5F3EF)
    static let surface = dynamic(dark: 0x191918, light: 0xEDEBE6)
    static let surfaceRaised = dynamic(dark: 0x242422, light: 0xE4E2DC)
    static let hairline = dynamic(dark: 0xFFFFFF, darkAlpha: 0.08, light: 0x000000, lightAlpha: 0.08)

    // Text
    static let textPrimary = dynamic(dark: 0xF2F1EE, light: 0x161615)
    static let textSecondary = dynamic(dark: 0xF2F1EE, darkAlpha: 0.70, light: 0x161615, lightAlpha: 0.64)
    static let textTertiary = dynamic(dark: 0xF2F1EE, darkAlpha: 0.52, light: 0x161615, lightAlpha: 0.50)

    // Metric hues
    static let readiness = dynamic(dark: 0x7FD3A2, light: 0x2E8A57)
    static let sleep = dynamic(dark: 0x8E9BFF, light: 0x4A57D6)
    static let activity = dynamic(dark: 0xFFA463, light: 0xD9661E)
    static let heart = dynamic(dark: 0xFF7B8C, light: 0xD63F58)
    static let stress = dynamic(dark: 0xF2A48C, light: 0xC2553A)
    static let oxygen = dynamic(dark: 0x9FD3DD, light: 0x3B8797)
    static let temperature = dynamic(dark: 0xC9A9E8, light: 0x7E58B0)

    // Sleep stages
    static let stageAwake = dynamic(dark: 0xF1E7D8, light: 0xC9B79C)
    static let stageREM = dynamic(dark: 0xB7C0FF, light: 0x7C88E6)
    static let stageLight = dynamic(dark: 0x7486D9, light: 0x5466C4)
    static let stageDeep = dynamic(dark: 0x3F4FA8, light: 0x2E3A86)

    /// Selection and controls: a quiet graphite instead of the system blue, the way
    /// the iPhone app keeps its chrome neutral.
    static let accent = dynamic(dark: 0x4A4945, light: 0x5C5A55)

    // Status
    static let good = readiness
    static let caution = activity
    static let attention = dynamic(dark: 0xF2A48C, light: 0xC2553A)

    static func dynamic(dark: UInt32, darkAlpha: Double = 1, light: UInt32, lightAlpha: Double = 1) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(hex: dark, alpha: darkAlpha)
                : NSColor(hex: light, alpha: lightAlpha)
        })
    }
}

nonisolated extension NSColor {
    convenience init(hex: UInt32, alpha: Double = 1) {
        self.init(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: CGFloat(alpha)
        )
    }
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
    private var staleCheck: Task<Void, Never>?

    var samples: [(Date, Double)] {
        readings.map { ($0.date, $0.bpm) }
    }

    /// Shared ring code (RingConnection's sleep policy) reads these two.
    var lastReadingAt: Date? {
        last?.date
    }

    var trace: [(Date, Double)] {
        samples
    }

    var stressSamples: [TimedValue] {
        readings.suffix(120).compactMap { reading in
            reading.stress.map { TimedValue(date: reading.date, value: $0) }
        }
    }

    private let store: LiveHeartRateStore?
    /// When set, a streaming feed that receives nothing for this long drops back to
    /// waiting, so "Live" never sticks after the ring goes quiet. The relay feed leaves
    /// this nil because the relay reports its own freshness.
    private let staleAfter: Duration?

    init(store: LiveHeartRateStore? = DesktopPaths.live, staleAfter: Duration? = nil) {
        self.store = store
        self.staleAfter = staleAfter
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
        staleCheck?.cancel()
        staleCheck = nil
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

    func ingestPassiveReading(bpm value: Double, at date: Date) {
        guard value.isFinite, (25...230).contains(value), date > (lastReadingAt ?? .distantPast),
              date <= .now.addingTimeInterval(60) else { return }
        storeReading(LiveHeartRateReading(date: date, bpm: value, hrv: nil, stress: nil))
    }

    func ingest(_ reading: LiveHeartRateReading) {
        guard last.map({ $0.date < reading.date }) ?? true else { return }
        storeReading(reading)
        beatCount += 1
        state = .streaming
        guard let staleAfter else { return }
        staleCheck?.cancel()
        let currentBeatCount = beatCount
        staleCheck = Task { [weak self] in
            do { try await Task.sleep(for: staleAfter) } catch { return }
            guard let self, self.state == .streaming, self.beatCount == currentBeatCount else { return }
            self.state = .waitingForSignal
        }
    }

    private func storeReading(_ reading: LiveHeartRateReading) {
        store?.record(reading)
        last = reading
        readings.append(reading)
        if readings.count > 900 { readings.removeFirst(readings.count - 900) }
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
            // Advertisements arrive many times a second; only re-sort on a real change.
            guard abs(candidates[index].signal - signal) >= 4 || candidates[index].name != name else { return }
            candidates[index] = Candidate(id: peripheral.identifier, name: name, signal: signal)
        } else {
            candidates.append(Candidate(id: peripheral.identifier, name: name, signal: signal))
        }
        candidates.sort { $0.signal > $1.signal }
        status = "Select your ring."
    }
}
