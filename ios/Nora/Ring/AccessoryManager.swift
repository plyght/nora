import AccessorySetupKit
import CoreBluetooth
import Observation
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

    private let session = ASAccessorySession()
    private var activated = false
    private var pending: CheckedContinuation<UUID, Error>?

    func activate() {
        guard !activated else { return }
        activated = true
        session.activate(on: .main) { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
        }
    }

    /// Shows the system picker (or the one-tap migration sheet for an already-bonded
    /// ring) and returns the ring's CoreBluetooth identifier.
    func register(knownPeripheral: UUID?) async throws -> UUID {
        activate()
        let descriptor = ASDiscoveryDescriptor()
        descriptor.bluetoothServiceUUID = RingGATT.service
        let image = Self.productImage()

        let item: ASPickerDisplayItem
        if let known = knownPeripheral {
            let migration = ASMigrationDisplayItem(name: "Your ring", productImage: image, descriptor: descriptor)
            migration.peripheralIdentifier = known
            item = migration
        } else {
            item = ASPickerDisplayItem(name: "Smart ring", productImage: image, descriptor: descriptor)
        }

        return try await withCheckedThrowingContinuation { cont in
            pending = cont
            session.showPicker(for: [item]) { [weak self] error in
                guard let error else { return }
                MainActor.assumeIsolated {
                    self?.lastError = error.localizedDescription
                    self?.pending?.resume(throwing: error)
                    self?.pending = nil
                }
            }
        }
    }

    private func handle(_ event: ASAccessoryEvent) {
        switch event.eventType {
        case .activated:
            isRegistered = session.accessories.contains { $0.bluetoothIdentifier != nil }
            if let id = session.accessories.compactMap(\.bluetoothIdentifier).first, RingService.peripheralID == nil {
                RingService.peripheralID = id
            }
            if !isRegistered { onNeedsRegistration?() }
        case .accessoryAdded, .accessoryChanged:
            if let id = event.accessory?.bluetoothIdentifier {
                isRegistered = true
                RingService.peripheralID = id
                pending?.resume(returning: id)
                pending = nil
            }
        case .accessoryRemoved:
            isRegistered = session.accessories.contains { $0.bluetoothIdentifier != nil }
        case .pickerDidDismiss:
            if let pending {
                pending.resume(throwing: CancellationError())
                self.pending = nil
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
