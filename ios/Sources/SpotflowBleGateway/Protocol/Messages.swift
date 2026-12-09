import Foundation

/// Message types carried by the Spotflow BLE framed protocol (version 1.1), identified by the first byte
/// of a frame.
///
/// Direction is relative to the gateway:
///  - `telemetry` and `reportedConfiguration` arrive on the TX Stream (device -> gateway) and are relayed.
///  - `desiredConfiguration` is sent on the RX Stream (gateway -> device).
///  - `ack`/`nack` are unfragmented 3-byte control frames (`type, acknowledged type, acknowledged seq`)
///    with which the device answers a message sent with `FrameCodec.flagNeedsAck`: an `otaC2D`.
///  - `otaC2D` carries OTA commands to the device, `otaD2C` its update results back.
///  - `artifactRequest` (device) and `artifactResponse` (gateway) carry an OTA artifact's transfer; see
///    `ArtifactProtocol`.
enum MessageType: UInt8, Sendable, CaseIterable {
    case ack = 0x00
    case nack = 0x01
    case telemetry = 0x02
    case reportedConfiguration = 0x03
    case desiredConfiguration = 0x04
    case otaD2C = 0x05
    case otaC2D = 0x06
    case artifactRequest = 0x07
    case artifactResponse = 0x08

    /// Whether this is an unfragmented ACK/NACK control frame rather than a framed message.
    var isControl: Bool { self == .ack || self == .nack }

    /// Whether a device sends this type, on the TX Stream (control frames aside).
    var isFromDevice: Bool {
        self == .telemetry || self == .reportedConfiguration || self == .otaD2C || self == .artifactRequest
    }
}

/// A fully reassembled Spotflow BLE message. The payload is relayed opaquely (CBOR) to and from the
/// Spotflow cloud; this library does not parse it.
struct Message: Equatable, Sendable, CustomStringConvertible {
    let type: MessageType
    let payload: Data

    var description: String { "Message(type: \(type), payload: \(payload.count) bytes)" }
}

/// The value of the Capabilities characteristic:
///
/// ```
/// [0] protocol version major   [1] protocol version minor   [2] feature bits (bit 0: OTA supported)
/// ```
///
/// Devices of protocol 1.0 expose only the major version (or major and minor without the feature byte);
/// missing bytes read as 0. More bytes may follow in later versions and are ignored.
struct DeviceCapabilities: Equatable, Sendable, CustomStringConvertible {
    static let supportedMajor = 1
    static let featureOta = 0x01

    let major: Int
    let minor: Int
    let features: Int

    /// The device can take over-the-air updates through the gateway (protocol 1.1 and newer).
    var otaSupported: Bool { features & Self.featureOta != 0 }

    /// Whether this gateway speaks the device's protocol: same major version; minor versions only add.
    var isCompatible: Bool { major == Self.supportedMajor }

    var description: String { "\(major).\(minor)" + (otaSupported ? " (OTA)" : "") }

    /// Parses the characteristic's value. Throws if it is empty.
    static func parse(_ value: Data) throws -> DeviceCapabilities {
        let bytes = [UInt8](value)
        guard !bytes.isEmpty else { throw IllegalArgumentError("Capabilities characteristic is empty") }
        func byte(_ index: Int) -> Int { index < bytes.count ? Int(bytes[index]) : 0 }
        return DeviceCapabilities(major: byte(0), minor: byte(1), features: byte(2))
    }
}
