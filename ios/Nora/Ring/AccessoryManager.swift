import AccessorySetupKit
import CoreBluetooth
import Observation
import OSLog
import SwiftUI

/// Registers the ring with AccessorySetupKit.
///
/// Why: on iOS 26+, an app whose accessory was set up through AccessorySetupKit is
/// relaunched by CoreBluetooth for that accessory's events *even after the user
/// force-quits it* — the only sanctioned exception to the force-quit rule (Apple DTS,
/// developer forums threads 806013 / 837516; TN3115). Combined with state
/// restoration and a pending connect/notify, the ring link comes back on its own.
///
/// New rings go through the system accessory picker; a ring that's already bonded
/// (e.g. paired before this existed) is migrated with `ASMigrationDisplayItem`.
@Observable
final class AccessoryManager {
    private(set) var isRegistered = false
    private(set) var lastError: String?
    /// Called once after activation when a paired ring isn't registered yet, so the
    /// app can offer the one-tap migration sheet without the user hunting for it.
    var onNeedsRegistration: (() -> Void)?
    var onActivated: (() -> Void)?

    private static let logger = Logger(subsystem: "com.plyght.nora", category: "AccessorySetup")
    @ObservationIgnored private lazy var session = ASAccessorySession()
    private var activated = false
    private var ready = false
    private var pending: (peripheral: UUID?, name: String, continuation: CheckedContinuation<UUID, Error>)?
    private var pickedPeripheral: UUID?
    private var pickerHandoff: Task<Void, Never>?

    func activate() {
        guard !activated else { return }
        activated = true
        RingTrace.record("ASK activate")
        session.activate(on: .main) { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
        }
    }

    /// Shows the system picker (or the one-tap migration sheet for an already-bonded
    /// ring) and returns the ring's CoreBluetooth identifier.
    func register(knownPeripheral: UUID?, name: String) async throws -> UUID {
        guard pending == nil else { throw RingService.ServiceError.busy }
        return try await withCheckedThrowingContinuation { continuation in
            RingTrace.record("ASK register ready=\(ready) hasMigrationIdentifier=\(knownPeripheral != nil)")
            pending = (knownPeripheral, name, continuation)
            if ready { showPendingPicker() }
            else { activate() }
        }
    }

    private var authorizedPeripherals: [UUID] {
        session.accessories.filter { $0.state == .authorized }.compactMap(\.bluetoothIdentifier)
    }

    private func showPendingPicker() {
        guard let pending else { return }
        let authorized = authorizedPeripherals
        RingTrace.record("ASK lookup authorizedCount=\(authorized.count)")
        let existing = pending.peripheral ?? (authorized.count == 1 ? authorized.first : nil)
        if let existing, authorized.contains(existing) {
            finishRegistration(.success(existing))
            return
        }

        let descriptor = ASDiscoveryDescriptor()
        descriptor.bluetoothServiceUUID = RingGATT.service
        descriptor.bluetoothNameSubstring = "Oura"
        let image = Self.productImage()

        let item: ASPickerDisplayItem
        if let known = pending.peripheral {
            let migration = ASMigrationDisplayItem(name: pending.name, productImage: image, descriptor: descriptor)
            migration.peripheralIdentifier = known
            item = migration
        } else {
            item = ASPickerDisplayItem(name: pending.name, productImage: image, descriptor: descriptor)
        }

        RingTrace.record("ASK showPicker migration=\(item is ASMigrationDisplayItem)")
        session.showPicker(for: [item]) { [weak self] error in
            RingTrace.record("ASK showPicker completion error=\(RingTrace.error(error))")
            guard let error else { return }
            MainActor.assumeIsolated {
                self?.lastError = error.localizedDescription
                self?.finishRegistration(.failure(error))
            }
        }
    }

    private func finishRegistration(_ result: Result<UUID, Error>) {
        let continuation = pending?.continuation
        pickerHandoff?.cancel()
        pickerHandoff = nil
        pending = nil
        pickedPeripheral = nil
        switch result {
        case .success(let id):
            RingTrace.record("ASK released iOS-approved ring to Nora")
            isRegistered = true
            RingService.peripheralID = id
        case .failure(let error):
            RingTrace.record("ASK registration failed error=\(RingTrace.error(error))")
        }
        continuation?.resume(with: result)
    }

    private func handle(_ event: ASAccessoryEvent) {
        let state = event.accessory?.state.rawValue ?? 0
        RingTrace.record("ASK event=\(event.eventType) authorization=\(state) identifierPresent=\(event.accessory?.bluetoothIdentifier != nil) authorizedCount=\(authorizedPeripherals.count) error=\(RingTrace.error(event.error))")
        Self.logger.notice("Accessory event: \(event.eventType.rawValue, privacy: .public), authorization: \(state, privacy: .public)")
        switch event.eventType {
        case .activated:
            ready = true
            isRegistered = !authorizedPeripherals.isEmpty
            if let id = authorizedPeripherals.first, RingService.peripheralID == nil {
                RingService.peripheralID = id
            }
            if pending != nil { showPendingPicker() }
            else if isRegistered { onActivated?() }
            else { onNeedsRegistration?() }
        case .invalidated:
            activated = false
            ready = false
            isRegistered = false
            session = ASAccessorySession()
            if pending != nil {
                finishRegistration(.failure(event.error ?? RingLinkError.bluetoothUnavailable("unavailable during accessory setup")))
            }
        case .accessoryAdded, .accessoryChanged:
            if let accessory = event.accessory, accessory.state == .authorized,
               let id = accessory.bluetoothIdentifier {
                isRegistered = true
                RingService.peripheralID = id
                if pending != nil {
                    pickedPeripheral = id
                    pickerHandoff?.cancel()
                    pickerHandoff = Task { [weak self] in
                        do { try await Task.sleep(for: .seconds(2)) }
                        catch { return }
                        guard let self, self.authorizedPeripherals.contains(id) else { return }
                        self.finishRegistration(.success(id))
                    }
                }
            }
        case .accessoryRemoved:
            isRegistered = !authorizedPeripherals.isEmpty
            if let id = event.accessory?.bluetoothIdentifier, RingService.peripheralID == id {
                RingService.peripheralID = nil
            }
        case .pickerDidDismiss:
            if pending != nil {
                if let id = pickedPeripheral {
                    finishRegistration(.success(id))
                } else {
                    finishRegistration(.failure(CancellationError()))
                }
            }
        default:
            break
        }
    }

    /// A small rendering of the ring for the system picker.
    private static func productImage() -> UIImage {
        let renderer = ImageRenderer(content:
            RingRender(finish: .silver, spin: 0.15).frame(width: 180, height: 180))
        renderer.scale = 3
        return renderer.uiImage ?? UIImage(systemName: "circle.circle") ?? UIImage()
    }
}
