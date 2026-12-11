import Foundation

/// One connected, service-discovered BLE link to a Spotflow device, owned by the host app. Hand it to
/// ``SpotflowGateway/attach(_:)`` to relay the device over it.
///
/// The host owns permissions, discovery, connection, MTU negotiation, reconnection and the GATT
/// operation queue. The gateway keeps the Spotflow BLE protocol (framing, reassembly, ACK/NACK, OTA and
/// artifact transfer) and the cloud side; through this protocol it only issues raw GATT operations.
///
/// ## Contract
/// - **Call order.** The gateway waits for at most one call per link at a time (not counting
///   ``awaitDisconnect()``), but it does not wait for every call to settle before issuing the next: a
///   call it stopped waiting for (it timed out, or its session ended) may still be running when the next
///   one arrives. Calls for the same connection can also come from several links: a replacement
///   attachment's, or the host's own ``GattProfile/readDeviceID(_:)``. So the adapter queues GATT
///   operations per live connection, together with the host's own: they run one at a time, in the order
///   they were issued, and every one settles.
/// - **Failures** are reported as ``BleLinkError``, with the ATT status where there is one.
/// - **Ready when attached.** Attach a link once its connection is up and the Spotflow service is
///   discovered: the gateway only uses the operations exposed here.
/// - **Disconnects.** When the link drops, ``awaitDisconnect()`` returns and the adapter fails every call
///   still pending. That includes Bluetooth turning off, for which CoreBluetooth usually reports no
///   disconnect of each peripheral. Attach a fresh link once the host has reconnected.
///
/// For a `CBPeripheral` the app holds itself, ``PeripheralBridge`` provides the link.
public protocol BleLink: AnyObject, Sendable {
    /// The peripheral's CoreBluetooth identifier. It is the key the gateway uses to identify the
    /// peripheral.
    var peripheralID: UUID { get }

    /// The largest value one write without response carries: for CoreBluetooth,
    /// `maximumWriteValueLength(for: .withoutResponse)`. Read before each message is framed.
    var maxWritePayloadBytes: Int { get }

    /// Returns once the link has dropped. Signal the disconnect before failing pending operations.
    func awaitDisconnect() async

    /// Reads the complete characteristic value. Never log values: they may carry ingest keys.
    func read(_ ref: GattRef) async throws -> Data

    /// Writes each of [frames] as one write without response, in order and without splitting any, and
    /// returns once the last one has been handed to the stack, not merely queued. A value the stack
    /// rejects may be dropped without an error (the RX Stream is best effort); it is not retried.
    func writeWithoutResponse(_ ref: GattRef, frames: [Data]) async throws

    /// Enables notifications and returns once the CCCD write has completed. Register [listener] before
    /// issuing it; values are delivered serially and in arrival order, also those that arrive before the
    /// write completes. A failed CCCD write fails the call, with its ATT status.
    func enableNotifications(_ ref: GattRef, listener: any NotificationListener) async throws

    /// Disables notifications and returns once the CCCD write has completed. Leaves the host's
    /// subscriptions on other characteristics alone.
    func disableNotifications(_ ref: GattRef) async throws
}

/// Receives the notifications of one characteristic; see ``BleLink/enableNotifications(_:listener:)``.
public protocol NotificationListener: Sendable {
    /// A notified value. Must not block.
    func onValue(_ value: Data)

    /// The subscription failed; the attachment ends.
    func onError(_ error: BleLinkError)
}

/// A characteristic, by its service and its own UUID.
public struct GattRef: Hashable, Sendable, CustomStringConvertible {
    public let service: UUID
    public let characteristic: UUID

    public init(service: UUID, characteristic: UUID) {
        self.service = service
        self.characteristic = characteristic
    }

    public var description: String { GattProfile.name(characteristic) }
}

/// A ``BleLink`` operation failed.
public struct BleLinkError: Error, Sendable, CustomStringConvertible {
    public var message: String

    /// The ATT error code the device answered with (`CBATTError.Code`), e.g. 5, 12 or 15 when it requires
    /// an encrypted link. Never a `CBError` code: those overlap with ATT codes but mean other things.
    public var attStatus: Int?

    /// The device no longer accepts this phone's pairing (`CBError.peerRemovedPairingInformation`): it
    /// was reset or cleared its pairings.
    public var pairingLost: Bool

    public init(message: String, attStatus: Int? = nil, pairingLost: Bool = false) {
        self.message = message
        self.attStatus = attStatus
        self.pairingLost = pairingLost
    }

    /// Classifies an error CoreBluetooth reported, by its domain: `CBATTErrorDomain` codes become
    /// ``attStatus``, `CBErrorDomain` code 14 becomes ``pairingLost``.
    public init(_ error: any Error, operation: String? = nil) {
        if let linkError = error as? BleLinkError {
            self = linkError
            return
        }
        let nsError = error as NSError
        let prefix = operation.map { "\($0) failed: " } ?? ""
        switch nsError.domain {
        case "CBATTErrorDomain":
            self.init(message: "\(prefix)ATT error \(nsError.code)", attStatus: nsError.code)
        case "CBErrorDomain" where nsError.code == 14:
            self.init(message: "\(prefix)the device removed its pairing information", pairingLost: true)
        case "CBErrorDomain":
            self.init(message: "\(prefix)CoreBluetooth error \(nsError.code)")
        default:
            self.init(message: "\(prefix)\(nsError.localizedDescription)")
        }
    }

    public var description: String { message }
}
