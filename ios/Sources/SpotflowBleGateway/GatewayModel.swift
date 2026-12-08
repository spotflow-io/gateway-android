import Foundation

/// Why a device is not (fully) relayed at the moment: how an attachment failed
/// (``AttachmentEnd/error``), or what keeps its cloud connection from working
/// (``DeviceReport/cloudError``).
public struct DeviceError: Error, Equatable, Sendable, CustomStringConvertible {
    public enum Kind: Sendable, CustomStringConvertible {
        /// The broker rejected the ingest key for this device. Ends an attachment; as a `cloudError`,
        /// uploads of buffered data are paused and retried with a backoff that grows to 15 minutes.
        case authRejected
        /// The cloud could not be reached, or refused the connection for another reason. Only a
        /// `cloudError`: retried, it never ends an attachment.
        case cloudUnreachable
        /// A Bluetooth operation on the link failed or timed out (reading the device, enabling its
        /// stream, writing to it). ``DeviceError/attStatus`` holds the ATT status where there was one.
        case bluetooth
        /// The device requires an encrypted link, and this phone has no pairing with it that the device
        /// accepts: the phone is not paired with it, pairing failed or was declined, or the device lost
        /// its pairing (it was reset or cleared its pairings).
        ///
        /// Don't attach the device again until the user has acted: each attempt can prompt them to pair.
        /// After a device reset, the user forgets the device in Settings › Bluetooth, then pairs again.
        case pairingRequired
        /// Another connected device reports the same device ID; only one of them is relayed.
        case duplicateDevice
        /// The gateway could not obtain a usable ingest key from the device.
        case deviceIngestKey

        public var description: String {
            switch self {
            case .authRejected: "AUTH_REJECTED"
            case .cloudUnreachable: "CLOUD_UNREACHABLE"
            case .bluetooth: "BLUETOOTH"
            case .pairingRequired: "PAIRING_REQUIRED"
            case .duplicateDevice: "DUPLICATE_DEVICE"
            case .deviceIngestKey: "DEVICE_INGEST_KEY"
            }
        }
    }

    public let kind: Kind
    /// A human-readable explanation, for logs and display. Not meant to be parsed.
    public let message: String
    /// The ATT status the device answered the failed operation with, if there was one.
    public let attStatus: Int?

    init(_ kind: Kind, _ message: String, attStatus: Int? = nil) {
        self.kind = kind
        self.message = message
        self.attStatus = attStatus
    }

    public var description: String {
        "DeviceError(\(kind), \(message)" + (attStatus.map { ", attStatus: \($0)" } ?? "") + ")"
    }
}

/// Errors of the public API itself.
public enum GatewayError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The gateway has been shut down.
    case shutDown
    /// An option is out of range.
    case invalidOptions(String)

    public var description: String {
        switch self {
        case .shutDown: "the gateway has been shut down"
        case let .invalidOptions(reason): "invalid options: \(reason)"
        }
    }
}

/// An argument that can never work (like Kotlin's `IllegalArgumentException`).
struct IllegalArgumentError: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}

/// An operation that is not possible in the current state (like Kotlin's `IllegalStateException`).
struct IllegalStateError: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}

/// An I/O operation failed or timed out.
struct IOError: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}

/// The device rejected the phone's pairing keys during setup (`CBError.peerRemovedPairingInformation`),
/// so the encrypted link it requires never came up.
struct PairingLostError: Error, CustomStringConvertible {
    let what: String
    let attStatus: Int?

    var description: String {
        "\(what) failed: the device no longer accepts this phone's pairing (it was probably reset or cleared "
            + "its pairings). Forget the device in Settings › Bluetooth, then pair again"
    }
}

/// The device's ingest key cannot be used; [attStatus] is that of a failed read.
struct DeviceIngestKeyError: Error, CustomStringConvertible {
    let description: String
    let attStatus: Int?

    init(_ description: String, attStatus: Int? = nil) {
        self.description = description
        self.attStatus = attStatus
    }
}

/// A second BLE session reports a device ID that already has a live session.
struct DuplicateDeviceError: Error, CustomStringConvertible {
    let deviceID: String

    var description: String {
        "device ID '\(deviceID)' is already connected via another peripheral"
    }
}

/// A short description of [error], for logs and diagnostics.
func describe(_ error: any Error) -> String {
    String(describing: error)
}
