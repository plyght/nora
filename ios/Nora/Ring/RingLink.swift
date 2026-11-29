import CoreBluetooth
import Foundation
import NoraCore
import OSLog

nonisolated enum RingTrace {
    #if NORA_RING_TRACE
    private static let lock = NSLock()
    private static let queue = DispatchQueue(label: "com.plyght.nora.trace", qos: .utility)
    #endif

    static func record(_ message: @autoclosure () -> String) {
        #if NORA_RING_TRACE
        // Written on a background queue: a trace line must never cost the main
        // thread a file write (at launch that showed as a hitch in the open).
        let text = "\(Date().timeIntervalSince1970) \(message())\n"
        queue.async { lock.withLock {
            guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
                return
            }
            let file = documents.appendingPathComponent("nora-ring-trace.log")
            let line = Data(text.utf8)
            do {
                try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
                if !FileManager.default.fileExists(atPath: file.path) {
                    try line.write(to: file, options: .atomic)
                    return
                }
                let handle = try FileHandle(forUpdating: file)
                defer { try? handle.close() }
                // Past the cap, keep the newer half: the lines that lead up to a
                // failure are the ones worth reading.
                if try handle.seekToEnd() + UInt64(line.count) > maxBytes {
                    try handle.seek(toOffset: maxBytes / 2)
                    let tail = handle.readDataToEndOfFile()
                    let start = tail.firstIndex(of: UInt8(ascii: "\n")).map { tail.index(after: $0) } ?? tail.startIndex
                    try handle.truncate(atOffset: 0)
                    try handle.seek(toOffset: 0)
                    try handle.write(contentsOf: tail[start...])
                }
                try handle.write(contentsOf: line)
            } catch {
                Logger(subsystem: "com.plyght.nora", category: "RingTrace").error("Could not write Bluetooth trace")
            }
        } }
        #endif
    }

    static func error(_ error: Error?) -> String {
        guard let error = error as NSError? else { return "none" }
        return "\(error.domain):\(error.code)"
    }

    /// The whole error, message included (a core sync error carries the ring's
    /// side of the story), on one line.
    static func detail(_ error: Error) -> String {
        "\(self.error(error)) \(String(describing: error))"
            .replacingOccurrences(of: "\n", with: " ")
    }

    #if NORA_RING_TRACE
    private static let maxBytes: UInt64 = 512 * 1024
    private static let frameLock = NSLock()
    nonisolated(unsafe) private static var framesOn = false
    nonisolated(unsafe) private static var framesUntil = Date.distantPast

    /// While on (a history sync, or the first seconds of any session), every
    /// frame written and every control frame received goes in the trace, so a
    /// stall or a hang-up shows what the ring was last told and answered.
    static var tracesFrames: Bool {
        get { frameLock.withLock { framesOn || Date.now < framesUntil } }
        set { frameLock.withLock { framesOn = newValue } }
    }

    /// Traces frames for the next `seconds` (a session's setup).
    static func traceFrames(for seconds: TimeInterval) {
        frameLock.withLock { framesUntil = max(framesUntil, Date.now + seconds) }
    }

    static func frame(_ direction: String, _ data: Data) {
        guard tracesFrames else { return }
        let shown = data.prefix(32).map { String(format: "%02x", $0) }.joined()
        record("BLE \(direction) \(shown)\(data.count > 32 ? "…(\(data.count)b)" : "")")
    }
    #else
    static var tracesFrames: Bool { get { false } set {} }
    static func traceFrames(for seconds: TimeInterval) {}
    static func frame(_ direction: String, _ data: Data) {}
    #endif
}

#if NORA_RING_TRACE
private nonisolated struct LiveNotificationCounts {
    var notifications = 0
    var daytimePackets = 0
    var validPackets = 0
    var plausiblePackets = 0

    mutating func record(_ data: Data) {
        notifications += 1
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var offset = 0
            while offset + 2 <= bytes.count {
                let length = Int(bytes[offset + 1])
                let end = offset + 2 + length
                guard end <= bytes.count else { break }
                if length >= 2, bytes[offset] == 0x2f, bytes[offset + 2] == 0x28, bytes[offset + 3] == 0x02 {
                    daytimePackets += 1
                    if length >= 8, (bytes[offset + 9] >> 4) == 1 {
                        validPackets += 1
                        let interval = Int(bytes[offset + 8]) | (Int(bytes[offset + 9] & 0x0f) << 8)
                        if (300...2_000).contains(interval) { plausiblePackets += 1 }
                    }
                }
                offset = end
            }
        }
    }
}
#endif

/// GATT layout shared by Oura Gen 3 / Ring 4 / Ring 5 (see core/README).
/// CBUUID isn't annotated Sendable, but these are immutable constants.
nonisolated enum RingGATT {
    nonisolated(unsafe) static let service = CBUUID(string: "98ED0001-A541-11E4-B6A0-0002A5D5C51B")
    nonisolated(unsafe) static let write = CBUUID(string: "98ED0002-A541-11E4-B6A0-0002A5D5C51B")
    /// Gen 3/4 notify on …0003; Ring 5 adds …0004/5/6. Subscribe to all present.
    nonisolated(unsafe) static let notify: Set<CBUUID> = [
        CBUUID(string: "98ED0003-A541-11E4-B6A0-0002A5D5C51B"),
        CBUUID(string: "98ED0004-A541-11E4-B6A0-0002A5D5C51B"),
        CBUUID(string: "98ED0005-A541-11E4-B6A0-0002A5D5C51B"),
        CBUUID(string: "98ED0006-A541-11E4-B6A0-0002A5D5C51B"),
    ]
}

nonisolated enum RingLinkError: LocalizedError {
    case bluetoothUnavailable(String)
    case notFound
    case missingCharacteristics
    case disconnected
    case timedOut(String)

    var errorDescription: String? {
        switch self {
        case .bluetoothUnavailable(let s): "Bluetooth is \(s)."
        case .notFound: "No ring found nearby. Make sure it's on your finger or the charger."
        case .missingCharacteristics: "This doesn't look like a supported ring."
        case .disconnected: "The ring disconnected."
        case .timedOut(let stage): "Timed out while \(stage)."
        }
    }
}

/// The one `CBCentralManager` that carries Nora's state-restoration identifier.
///
/// CoreBluetooth allows a single live manager per restore identifier: a second one
/// created while an earlier one is still alive reports `.unsupported` and never
/// recovers. A restorable `RingLink` therefore never makes its own manager; it
/// borrows this long-lived one, which receives every central callback (including
/// `willRestoreState`) and forwards it to the link that currently owns it (held
/// weakly). Everything here is confined to `queue`, which restorable links share.
nonisolated final class RingCentral: NSObject, CBCentralManagerDelegate, @unchecked Sendable {
    static let shared = RingCentral()

    let queue = DispatchQueue(label: "nora.ring.ble", qos: .userInitiated)
    private var manager: CBCentralManager?
    private weak var owner: RingLink?
    /// A restoration that arrived while no link owned the central.
    private var pendingRestore: [String: Any]?
    /// Peripherals a released link cancelled whose disconnect callback has not
    /// arrived yet: that late callback belongs to the old link, not the new owner.
    private var releasedCancels: [UUID: DispatchWorkItem] = [:]

    /// On `queue`: makes `link` the receiver of central callbacks and returns the
    /// shared manager, creating it on first use. An existing manager's state is
    /// reported to the new owner right away, as a fresh manager would.
    func adopt(_ link: RingLink) -> CBCentralManager {
        dispatchPrecondition(condition: .onQueue(queue))
        if let previous = owner, previous !== link {
            RingTrace.record("BLE central handed to a new link while the previous one was still open")
        }
        owner = link
        if let manager {
            RingTrace.record("BLE central reused state=\(manager.state)")
            if let restored = pendingRestore {
                pendingRestore = nil
                link.centralManager(manager, willRestoreState: restored)
            }
            if manager.state != .unknown {
                queue.async { [weak self, weak link] in
                    guard let self, let link, self.owner === link, let manager = self.manager else { return }
                    link.centralManagerDidUpdateState(manager)
                }
            }
            return manager
        }
        RingTrace.record("BLE central created (shared) restoration=true")
        let created = CBCentralManager(delegate: self, queue: queue, options: [
            CBCentralManagerOptionShowPowerAlertKey: true,
            CBCentralManagerOptionRestoreIdentifierKey: RingLink.restoreID,
        ])
        manager = created
        return created
    }

    /// On `queue`: `link` is done with the central. `cancelled` is the peripheral it
    /// just cancelled, whose late disconnect callback must not reach the next owner.
    func release(_ link: RingLink, cancelled: CBPeripheral?) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard owner === link else { return }
        owner = nil
        if let id = cancelled?.identifier {
            releasedCancels[id]?.cancel()
            let expiry = DispatchWorkItem { [weak self] in self?.releasedCancels[id] = nil }
            releasedCancels[id] = expiry
            queue.asyncAfter(deadline: .now() + 5, execute: expiry)
        }
    }

    /// On `queue`: drops a manager that stayed unusable, so the next link starts
    /// from a fresh one (the old one is released before the new one is created).
    func discardManager() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let manager else { return }
        RingTrace.record("BLE central discarded state=\(manager.state)")
        manager.delegate = nil
        self.manager = nil
    }

    /// True (and consumed) when this is the old link's late callback for `peripheral`.
    private func isReleasedCancel(_ peripheral: CBPeripheral) -> Bool {
        guard let expiry = releasedCancels.removeValue(forKey: peripheral.identifier) else { return false }
        expiry.cancel()
        RingTrace.record("BLE ignored a released link's disconnect callback")
        return true
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        if let owner { owner.centralManager(central, willRestoreState: dict) } else { pendingRestore = dict }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if owner == nil { RingTrace.record("BLE manager state=\(central.state) (no link)") }
        owner?.centralManagerDidUpdateState(central)
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        owner?.centralManager(central, didDiscover: peripheral, advertisementData: advertisementData, rssi: RSSI)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        // A new connection supersedes any cancel still pending for this ring.
        releasedCancels.removeValue(forKey: peripheral.identifier)?.cancel()
        owner?.centralManager(central, didConnect: peripheral)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        // Never swallowed: a cancel does not report a failed connect, and a link
        // waiting on a known ring must not miss a real failure.
        owner?.centralManager(central, didFailToConnect: peripheral, error: error)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        if isReleasedCancel(peripheral) { return }
        owner?.centralManager(central, didDisconnectPeripheral: peripheral, error: error)
    }
}

/// One BLE connection to a ring: write request frames, receive every notification
/// as one merged stream. Pure byte transport — the protocol lives in Rust.
///
/// A restorable link borrows `RingCentral.shared` (and its queue); any other link
/// owns a private manager without a restore identifier. All CoreBluetooth state,
/// including the write queue, is confined to `queue`; the connect continuation is
/// guarded by `lock`. Hence `@unchecked Sendable`.
nonisolated final class RingLink: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate, @unchecked Sendable {
    struct Connected: Sendable {
        let id: UUID
        let name: String
    }

    private static let logger = Logger(subsystem: "com.plyght.nora", category: "RingBluetooth")

    private let queue: DispatchQueue
    private let lock = NSLock()
    /// Set on connect; nil again once closed, so nothing keeps the manager alive.
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var writeChar: CBCharacteristic?
    private var pendingNotify: Set<CBUUID> = []
    private let preferredID: UUID?
    private let preferFreshAdvertisement: Bool
    private var cachedRingFallback: DispatchWorkItem?
    private var foregroundRecoveryEnabled = false
    private var foregroundScanStarted = false
    private var foregroundScanActive = false
    private var foregroundRecoveryTimer: DispatchWorkItem?
    private var freshRecoveryTarget: CBPeripheral?
    private var freshRecoveryDeadline: DispatchWorkItem?
    /// The always-on connection opts into CoreBluetooth state restoration, so iOS
    /// relaunches Nora in the background for ring events even if it was terminated.
    private let restorable: Bool
    private var requestedSystemAutoReconnect = false
    static let restoreID = "com.plyght.nora.central"

    private var connectCont: CheckedContinuation<Connected, Error>?
    /// FIFO of writes (on `queue`); the head is in flight. CoreBluetooth allows one
    /// write-with-response at a time, so the next is sent from `didWriteValueFor`.
    private var writeQueue: [PendingWrite] = []
    private var writeSequence = 0
    /// Fails the connection when the ring stops acknowledging writes.
    private static let writeTimeout: TimeInterval = 5
    /// Waits for a usable state after `.resetting` / `.unsupported` / `.unknown`.
    private var unusableStateTimer: DispatchWorkItem?
    private static let unusableStateTimeout: TimeInterval = 30
    private var rssiConts: [CheckedContinuation<Double?, Never>] = []
    private var frameCont: AsyncStream<Data>.Continuation?
    private var closed = false
    private var connectStage = "looking for your ring"

    #if NORA_RING_TRACE
    private let liveTraceLock = NSLock()
    private var liveNotificationCounts = LiveNotificationCounts()
    #endif

    /// History bursts arrive as thousands of tiny notifications; coalescing them
    /// keeps the stream (and Rust's channel) from drowning.
    private var historyBuffer = Data()
    /// A flush is already queued for the buffered burst.
    private var historyFlushQueued = false
    /// The longest history waits in the buffer. A slow ring (legacy GetEvent on
    /// Gen 3, ~1 KB/s) takes many seconds to fill `historyFlushBytes`, and Rust
    /// hears nothing until then: its 6 s quiet window ran out while the ring was
    /// still sending, so every sync failed and retried from the same cursor.
    private static let historyFlushDelay: DispatchTimeInterval = .milliseconds(250)
    private static let historyFlushBytes = 16 * 1024

    let frames: AsyncStream<Data>

    init(preferredID: UUID?, restorable: Bool = false, preferFreshAdvertisement: Bool = false) {
        self.preferredID = preferredID
        self.preferFreshAdvertisement = preferFreshAdvertisement
        self.restorable = restorable
        queue = restorable ? RingCentral.shared.queue : DispatchQueue(label: "nora.ring.ble.single", qos: .userInitiated)
        var cont: AsyncStream<Data>.Continuation!
        frames = AsyncStream(bufferingPolicy: .bufferingNewest(16_384)) { cont = $0 }
        super.init()
        frameCont = cont
    }

    deinit {
        RingTrace.record("BLE link deinit restoration=\(restorable)")
    }

    // MARK: Connect

    /// `timeout: nil` leaves the connect pending indefinitely. iOS keeps a pending
    /// connect alive while Nora is suspended and relaunches it when the ring comes
    /// back in range (TN3115) — so for a known ring we never give up.
    func connect(timeout: TimeInterval? = 30) async throws -> Connected {
        try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: Connected.self) { group in
                group.addTask {
                    try await withCheckedThrowingContinuation { cont in
                        self.queue.async {
                            guard !self.closed else {
                                cont.resume(throwing: CancellationError())
                                return
                            }
                            self.lock.withLock { self.connectCont = cont }
                            RingTrace.record("BLE central init preferredRing=\(self.preferredID != nil) restoration=\(self.restorable)")
                            if self.restorable {
                                // One shared manager per restore identifier (see RingCentral).
                                self.central = RingCentral.shared.adopt(self)
                            } else {
                                self.central = CBCentralManager(
                                    delegate: self, queue: self.queue,
                                    options: [CBCentralManagerOptionShowPowerAlertKey: true])
                            }
                        }
                    }
                }
                if let timeout {
                    group.addTask {
                        try await Task.sleep(for: .seconds(timeout))
                        let stage = self.lock.withLock { self.connectStage }
                        RingTrace.record("BLE timeout stage=\(stage)")
                        Self.logger.notice("Connection timed out while \(stage, privacy: .public)")
                        throw RingLinkError.timedOut(stage)
                    }
                }
                defer { group.cancelAll() }
                do {
                    return try await group.next()!
                } catch {
                    queue.async { self.close(error) }
                    throw error
                }
            }
        } onCancel: {
            queue.async { self.close(CancellationError()) }
        }
    }

    func disconnect() { queue.async { self.close(RingLinkError.disconnected) } }

    func setForegroundRecoveryEnabled(_ enabled: Bool) {
        queue.async {
            guard !self.closed, self.foregroundRecoveryEnabled != enabled else { return }
            self.foregroundRecoveryEnabled = enabled
            if enabled {
                self.scheduleForegroundRecovery()
            } else {
                self.stopForegroundScan()
                self.foregroundScanStarted = false
            }
        }
    }

    // MARK: Write

    private struct PendingWrite {
        let data: Data
        let cont: CheckedContinuation<Void, Error>
    }

    /// Queues `data` and returns once the ring acknowledged it (write with
    /// response). Writes go out strictly one at a time, in call order; every
    /// pending write fails when the link closes.
    func write(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            queue.async {
                guard !self.closed, self.peripheral != nil, self.writeChar != nil else {
                    cont.resume(throwing: RingLinkError.disconnected)
                    return
                }
                self.writeQueue.append(PendingWrite(data: data, cont: cont))
                if self.writeQueue.count > 1 {
                    // Callers chain through one LinkWriter, so this means two writers
                    // overlapped (previously the cause of a lost write continuation).
                    RingTrace.record("BLE write overlap: queued behind an in-flight write depth=\(self.writeQueue.count)")
                } else {
                    self.sendHeadWrite()
                }
            }
        }
    }

    /// On `queue`: sends the head of the write queue, if any.
    private func sendHeadWrite() {
        guard !closed, let head = writeQueue.first else { return }
        guard let p = peripheral, let c = writeChar else {
            close(RingLinkError.disconnected)
            return
        }
        writeSequence &+= 1
        let sequence = writeSequence
        RingTrace.frame("tx", head.data)
        p.writeValue(head.data, for: c, type: .withResponse)
        queue.asyncAfter(deadline: .now() + Self.writeTimeout) { [weak self] in
            guard let self, !self.closed, self.writeSequence == sequence, !self.writeQueue.isEmpty else { return }
            RingTrace.record("BLE write not acknowledged in \(Int(Self.writeTimeout))s")
            self.close(RingLinkError.timedOut("writing to the ring"))
        }
    }

    // MARK: Signal strength

    /// Current RSSI of the connected link (dBm), for the ring finder.
    func readRSSI() async -> Double? {
        await withCheckedContinuation { (cont: CheckedContinuation<Double?, Never>) in
            queue.async {
                guard !self.closed, let p = self.peripheral, p.state == .connected else {
                    cont.resume(returning: nil); return
                }
                self.lock.withLock { self.rssiConts.append(cont) }
                p.readRSSI()
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        let value: Double? = error == nil ? RSSI.doubleValue : nil
        let waiting = lock.withLock { () -> [CheckedContinuation<Double?, Never>] in
            defer { rssiConts.removeAll() }
            return rssiConts
        }
        waiting.forEach { $0.resume(returning: value) }
    }

    // MARK: Central delegate

    /// iOS hands back the ring connection it kept alive while Nora was not running.
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        RingTrace.record("BLE restoration callback")
        if let restored = (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral])?.first {
            peripheral = restored
            restored.delegate = self
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard !closed else { return }
        RingTrace.record("BLE manager state=\(central.state) authorization=\(CBCentralManager.authorization.rawValue)")
        Self.logger.notice("Bluetooth state: \(central.state.rawValue, privacy: .public)")
        if central.state != .resetting, central.state != .unsupported, central.state != .unknown {
            unusableStateTimer?.cancel()
            unusableStateTimer = nil
        }
        switch central.state {
        case .poweredOn:
            if let restored = peripheral {
                // Restored link: re-discover so notifications are re-subscribed.
                if restored.state == .connected { discoverRingServices(restored) }
                else { attach(restored) }
                return
            }
            if preferFreshAdvertisement {
                guard cachedRingFallback == nil else { return }
                lock.withLock { connectStage = "looking for your ring" }
                RingTrace.record("BLE scanning for a fresh advertisement from the approved ring")
                central.scanForPeripherals(withServices: nil)
                let fallback = DispatchWorkItem { [weak self] in
                    guard let self, !self.closed, self.peripheral == nil, self.central?.state == .poweredOn else { return }
                    self.cachedRingFallback = nil
                    _ = self.connectToKnownRing()
                }
                cachedRingFallback = fallback
                queue.asyncAfter(deadline: .now() + 17, execute: fallback)
            } else if !connectToKnownRing() {
                lock.withLock { connectStage = "looking for your ring" }
                RingTrace.record("BLE cache and system connection list missed; starting Oura service scan")
                Self.logger.notice("Starting ring scan, service filter: true")
                central.scanForPeripherals(withServices: [RingGATT.service])
            }
        case .poweredOff:
            stopForegroundScan()
            foregroundScanStarted = false
            cachedRingFallback?.cancel()
            cachedRingFallback = nil
            queue.asyncAfter(deadline: .now() + 3) { [weak self] in
                guard let self, !self.closed, self.central?.state == .poweredOff else { return }
                self.failConnect(.bluetoothUnavailable("off"))
            }
        case .unauthorized: failConnect(.bluetoothUnavailable("not allowed for Nora"))
        case .resetting, .unsupported, .unknown:
            // Often transient (a Bluetooth reset, or a manager that is still settling):
            // wait for the next update instead of failing at once. Only a state that
            // stays unusable fails, and a restorable link then drops the shared
            // manager so the retry starts from a fresh one.
            guard unusableStateTimer == nil else { return }
            RingTrace.record("BLE manager unusable state=\(central.state); waiting up to \(Int(Self.unusableStateTimeout))s for the next update")
            let state = central.state
            let timer = DispatchWorkItem { [weak self] in
                guard let self, !self.closed else { return }
                self.unusableStateTimer = nil
                guard let current = self.central?.state,
                      current == .resetting || current == .unsupported || current == .unknown else { return }
                RingTrace.record("BLE manager still unusable state=\(current)")
                if self.restorable { RingCentral.shared.discardManager() }
                self.failConnect(.bluetoothUnavailable(state == .unsupported ? "not supported on this device" : "unavailable"))
            }
            unusableStateTimer = timer
            queue.asyncAfter(deadline: .now() + Self.unusableStateTimeout, execute: timer)
        @unknown default: break
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard !closed else { return }
        let approved = preferredID == nil || peripheral.identifier == preferredID
        let hasRingService = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID])?.contains(RingGATT.service) == true
        let connectable = advertisementData[CBAdvertisementDataIsConnectable] as? Bool
        guard approved else {
            if hasRingService {
                RingTrace.record("BLE saw Oura service with a different Bluetooth identifier")
                Self.logger.notice("Saw a ring advertisement with a different Bluetooth identifier")
            }
            return
        }
        if foregroundScanActive, let cached = self.peripheral {
            guard peripheral.identifier == preferredID, connectable == true, cached.state == .connecting else { return }
            stopForegroundScan()
            freshRecoveryTarget = peripheral
            RingTrace.record("BLE restarting a stalled connection after seeing the approved ring")
            central.cancelPeripheralConnection(cached)
            let deadline = DispatchWorkItem { [weak self] in
                guard let self, self.freshRecoveryTarget != nil else { return }
                self.close(RingLinkError.disconnected)
            }
            freshRecoveryDeadline = deadline
            queue.asyncAfter(deadline: .now() + 3, execute: deadline)
            return
        }
        guard self.peripheral == nil else { return }
        RingTrace.record("BLE approved ring advertisement connectable=\(connectable != false) RSSI=\(RSSI.intValue)")
        guard !preferFreshAdvertisement || connectable != false else { return }
        Self.logger.notice("Discovered the selected ring")
        attach(peripheral)
    }

    private func connectToKnownRing() -> Bool {
        guard let central else { return false }
        if let id = preferredID, let known = central.retrievePeripherals(withIdentifiers: [id]).first {
            RingTrace.record("BLE matched approved ring in cache state=\(known.state)")
            Self.logger.notice("Retrieved the selected ring from the Bluetooth cache")
            attach(known)
            return true
        }
        if let connected = central.retrieveConnectedPeripherals(withServices: [RingGATT.service])
            .first(where: { preferredID == nil || $0.identifier == preferredID }) {
            RingTrace.record("BLE matched approved ring in system connection list state=\(connected.state)")
            Self.logger.notice("Found the selected ring among system connections")
            attach(connected)
            return true
        }
        return false
    }

    private func attach(_ p: CBPeripheral, allowSystemAutoReconnect: Bool = true) {
        cachedRingFallback?.cancel()
        cachedRingFallback = nil
        guard let central else { return }
        if central.isScanning { central.stopScan() }
        lock.withLock { connectStage = "opening the Bluetooth connection" }
        peripheral = p
        p.delegate = self
        // Ask iOS to transparently reconnect if the ring drops (range, charger),
        // so the link comes back without Nora having to scan again.
        RingTrace.record("BLE connect requested peripheralState=\(p.state)")
        requestedSystemAutoReconnect = restorable && allowSystemAutoReconnect
        central.connect(p, options: requestedSystemAutoReconnect ? [CBConnectPeripheralOptionEnableAutoReconnect: true] : nil)
        scheduleForegroundRecovery()
        #if NORA_RING_TRACE
        let peripheralID = p.identifier
        for delay in [3, 12, 24] {
            queue.asyncAfter(deadline: .now() + .seconds(delay)) { [weak self] in
                guard let self, !self.closed, let peripheral = self.peripheral,
                      peripheral.identifier == peripheralID,
                      self.lock.withLock({ self.connectCont != nil }) else { return }
                RingTrace.record("BLE after \(delay)s peripheralState=\(peripheral.state) managerState=\(self.central.map { "\($0.state)" } ?? "none") services=\(peripheral.services?.count ?? 0)")
            }
        }
        #endif
    }

    private func scheduleForegroundRecovery() {
        guard restorable, preferredID != nil, foregroundRecoveryEnabled, !closed,
              central?.state == .poweredOn, peripheral != nil, freshRecoveryTarget == nil,
              !foregroundScanStarted, foregroundRecoveryTimer == nil else { return }
        let start = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.foregroundRecoveryTimer = nil
            guard !self.closed, self.foregroundRecoveryEnabled, self.central?.state == .poweredOn,
                  self.peripheral?.state == .connecting else { return }
            self.foregroundScanStarted = true
            self.foregroundScanActive = true
            RingTrace.record("BLE checking a stalled foreground connection for a fresh ring advertisement")
            self.central?.scanForPeripherals(withServices: nil, options: nil)
            let stop = DispatchWorkItem { [weak self] in self?.stopForegroundScan() }
            self.foregroundRecoveryTimer = stop
            self.queue.asyncAfter(deadline: .now() + 6, execute: stop)
        }
        foregroundRecoveryTimer = start
        queue.asyncAfter(deadline: .now() + 6, execute: start)
    }

    private func stopForegroundScan() {
        foregroundRecoveryTimer?.cancel()
        foregroundRecoveryTimer = nil
        if foregroundScanActive { central?.stopScan() }
        foregroundScanActive = false
    }

    private func resumeFreshRecovery() -> Bool {
        guard let fresh = freshRecoveryTarget else { return false }
        freshRecoveryDeadline?.cancel()
        freshRecoveryDeadline = nil
        freshRecoveryTarget = nil
        attach(fresh, allowSystemAutoReconnect: false)
        return true
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard !closed, self.peripheral === peripheral, freshRecoveryTarget == nil else { return }
        stopForegroundScan()
        RingTrace.record("BLE didConnect")
        Self.logger.notice("Opened a local connection to the ring")
        discoverRingServices(peripheral)
    }

    private func discoverRingServices(_ peripheral: CBPeripheral) {
        lock.withLock { connectStage = "discovering ring services" }
        peripheral.discoverServices([RingGATT.service])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard !closed, self.peripheral === peripheral else { return }
        RingTrace.record("BLE didFailToConnect error=\(RingTrace.error(error))")
        if resumeFreshRecovery() { return }
        let code = (error as NSError?)?.code ?? 0
        Self.logger.notice("Bluetooth connection failed, error code: \(code, privacy: .public)")
        if requestedSystemAutoReconnect, (error as? CBError)?.code == .invalidParameters {
            requestedSystemAutoReconnect = false
            RingTrace.record("BLE retrying without the system auto-reconnect option")
            central.connect(peripheral, options: nil)
            return
        }
        close(error ?? RingLinkError.disconnected)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard !closed, self.peripheral === peripheral else { return }
        RingTrace.record("BLE didDisconnect error=\(RingTrace.error(error))")
        if resumeFreshRecovery() { return }
        close(error ?? RingLinkError.disconnected)
    }

    // MARK: Peripheral delegate

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        RingTrace.record("GATT didDiscoverServices count=\(peripheral.services?.count ?? 0) error=\(RingTrace.error(error))")
        guard let s = peripheral.services?.first(where: { $0.uuid == RingGATT.service }) else {
            return failConnect(.missingCharacteristics)
        }
        peripheral.discoverCharacteristics(nil, for: s)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let chars = service.characteristics ?? []
        writeChar = chars.first { $0.uuid == RingGATT.write }
        let notifying = chars.filter { RingGATT.notify.contains($0.uuid) }
        RingTrace.record("GATT characteristics write=\(writeChar != nil) notificationCount=\(notifying.count) error=\(RingTrace.error(error))")
        guard writeChar != nil, !notifying.isEmpty else { return failConnect(.missingCharacteristics) }
        lock.withLock { connectStage = "enabling ring notifications" }
        pendingNotify = Set(notifying.map(\.uuid))
        notifying.forEach { peripheral.setNotifyValue(true, for: $0) }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard !closed, self.peripheral === peripheral else { return }
        if let error {
            RingTrace.record("GATT notification failed error=\(RingTrace.error(error))")
            close(error)
            return
        }
        RingTrace.record("GATT notification state enabled=\(characteristic.isNotifying)")
        pendingNotify.remove(characteristic.uuid)
        guard pendingNotify.isEmpty else { return }
        let info = Connected(id: peripheral.identifier, name: peripheral.name ?? "Ring")
        lock.withLock {
            connectCont?.resume(returning: info)
            connectCont = nil
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard !closed, error == nil, let value = characteristic.value else { return }
        #if NORA_RING_TRACE
        liveTraceLock.withLock { liveNotificationCounts.record(value) }
        #endif
        if Self.isHistoryPayload(value) {
            #if NORA_RING_TRACE
            if historyBuffer.isEmpty { RingTrace.frame("rx history start", value) }
            #endif
            historyBuffer.append(value)
            if historyBuffer.count >= Self.historyFlushBytes {
                flushHistory()
            } else if !historyFlushQueued {
                historyFlushQueued = true
                queue.asyncAfter(deadline: .now() + Self.historyFlushDelay) { [weak self] in
                    guard let self else { return }
                    self.historyFlushQueued = false
                    if !self.closed { self.flushHistory() }
                }
            }
            return
        }
        // Anything else (a response, a batch summary) ends a burst: keep byte order.
        flushHistory()
        RingTrace.frame("rx", value)
        frameCont?.yield(value)
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard !closed, self.peripheral === peripheral, characteristic.uuid == RingGATT.write,
              !writeQueue.isEmpty else { return }
        let done = writeQueue.removeFirst()
        // Invalidate the head's timeout before anything else is sent.
        writeSequence &+= 1
        if let error { done.cont.resume(throwing: error) } else { done.cont.resume() }
        sendHeadWrite()
    }

    #if NORA_RING_TRACE
    func resetLiveNotificationTrace() {
        liveTraceLock.withLock { liveNotificationCounts = LiveNotificationCounts() }
    }

    func logLiveNotificationTrace(reason: String) {
        let counts = liveTraceLock.withLock { liveNotificationCounts }
        RingTrace.record("Live receive counts reason=\(reason) notifications=\(counts.notifications) daytimeHR=\(counts.daytimePackets) valid=\(counts.validPackets) plausible=\(counts.plausiblePackets)")
    }
    #endif

    // MARK: Helpers

    /// True when every length-prefixed packet in the notification is history data
    /// (legacy event tags ≥ 0x41, or extended `2f … 43`). One notification can hold
    /// several packets; any control packet means deliver now.
    static func isHistoryPayload(_ data: Data) -> Bool {
        let bytes = [UInt8](data)
        var offset = 0
        while offset < bytes.count {
            guard offset + 2 <= bytes.count else { return false }
            let tag = bytes[offset], length = Int(bytes[offset + 1])
            let end = offset + 2 + length
            guard end <= bytes.count else { return false }
            let history = tag >= 0x41 || (tag == 0x2F && length >= 1 && bytes[offset + 2] == 0x43)
            guard history else { return false }
            offset = end
        }
        return offset > 0
    }

    private func flushHistory() {
        guard !historyBuffer.isEmpty else { return }
        #if NORA_RING_TRACE
        if RingTrace.tracesFrames { RingTrace.record("BLE rx history bytes=\(historyBuffer.count)") }
        #endif
        frameCont?.yield(historyBuffer)
        historyBuffer.removeAll(keepingCapacity: true)
    }

    private func failConnect(_ error: RingLinkError) {
        lock.withLock {
            connectCont?.resume(throwing: error)
            connectCont = nil
        }
        close(error)
    }

    private func close(_ error: Error) {
        guard !closed else { return }
        closed = true
        stopForegroundScan()
        freshRecoveryDeadline?.cancel()
        freshRecoveryDeadline = nil
        freshRecoveryTarget = nil
        cachedRingFallback?.cancel()
        cachedRingFallback = nil
        unusableStateTimer?.cancel()
        unusableStateTimer = nil
        flushHistory()
        central?.stopScan()
        // Only a connected / connecting ring answers the cancel with a disconnect.
        let cancelled = peripheral.flatMap { $0.state == .disconnected ? nil : $0 }
        if let p = peripheral { central?.cancelPeripheralConnection(p) }
        // Let go of the manager: a private one is released with its delegate; the
        // shared one stops forwarding to this link (and ignores the late disconnect
        // callback for the cancel above).
        if restorable {
            RingCentral.shared.release(self, cancelled: cancelled)
        } else {
            central?.delegate = nil
        }
        central = nil
        if peripheral?.delegate === self { peripheral?.delegate = nil }
        let pendingWrites = writeQueue
        writeQueue.removeAll()
        writeSequence &+= 1
        pendingWrites.forEach { $0.cont.resume(throwing: error) }
        let rssiWaiting = lock.withLock { () -> [CheckedContinuation<Double?, Never>] in
            connectCont?.resume(throwing: error); connectCont = nil
            defer { rssiConts.removeAll() }
            return rssiConts
        }
        rssiWaiting.forEach { $0.resume(returning: nil) }
        frameCont?.finish()
        let pendingHead = pendingWrites.first.map { " pending=" + $0.data.prefix(16).map { String(format: "%02x", $0) }.joined() } ?? ""
        RingTrace.record("BLE link closed error=\(RingTrace.error(error)) pendingWrites=\(pendingWrites.count)\(pendingHead)")
    }
}

/// Bridges Rust's synchronous `BleWriter.write` onto the link's async write,
/// chaining writes FIFO: CoreBluetooth rejects a write-with-response while another
/// is in flight. Create ONE per link and share it with every session on that link,
/// so their writes can never overlap. Holds the link weakly: a write still queued
/// after the link is gone is dropped instead of keeping the link (and its manager)
/// alive.
nonisolated final class LinkWriter: BleWriter, @unchecked Sendable {
    private weak var link: RingLink?
    private let lock = NSLock()
    private var tail: Task<Void, Never> = Task {}

    init(_ link: RingLink) { self.link = link }

    func write(data: Data) {
        lock.withLock {
            let previous = tail
            let link = link
            tail = Task { [weak link] in
                await previous.value
                guard let link else { return }
                do { try await link.write(data) } catch { link.disconnect() }
            }
        }
    }

    /// Returns once every write queued so far has been acknowledged (or failed).
    func idle() async {
        let last = lock.withLock { tail }
        await last.value
    }
}
