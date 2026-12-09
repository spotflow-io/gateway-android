import Foundation

enum ConnectionState: Sendable {
    case idle, preparing, streaming, failed
}

/// A transport to one Spotflow device that exposes the framed message streams, over a connection the
/// host app owns: a `LinkConnection` over a `BleLink`. Only one call to the device is ever waited for at
/// a time.
protocol BleConnection: AnyObject, Sendable {
    var peripheralID: UUID { get }

    /// Observable connection state.
    var state: StateCell<ConnectionState> { get }

    /// True if physical link loss was reported, not just if the relay stopped.
    var linkLost: Bool { get }

    /// Why the connection failed, once `state` is `.failed`.
    var failure: (any Error)? { get }

    /// Reassembled messages arriving on the TX Stream (device -> gateway). Single consumer; finishes on
    /// `close()`.
    var incoming: AsyncStream<Message> { get }

    /// Starts using the link. Messages only start flowing after `startStreaming()`.
    func prepare() async

    /// Reads the Capabilities characteristic: protocol version and feature bits.
    func readCapabilities() async throws -> DeviceCapabilities

    /// Enables TX Stream notifications; `state` then reaches `.streaming`.
    func startStreaming() async throws

    /// Reads the device ID (MQTT username) from the Device ID characteristic.
    func readDeviceID() async throws -> String

    /// Reads the complete raw Ingest Key characteristic. Only used in device-key mode.
    func readIngestKey() async throws -> Data

    /// Reads the CBOR session-metadata characteristic.
    func readSessionMetadata() async throws -> Data

    /// Fragments and writes a DESIRED_CONFIGURATION payload to the RX Stream.
    func sendDesiredConfiguration(_ payload: Data) async throws

    /// Writes an OTA command (OTA_C2D) and returns once the device acknowledges it, retransmitting on a
    /// NACK or silence. Throws if the link goes down first.
    func sendOtaCommand(_ payload: Data) async throws

    /// Fragments and writes an ARTIFACT_RESPONSE payload to the RX Stream.
    func sendArtifactResponse(_ payload: Data) async throws

    /// Releases the transport: turns the device's TX stream off and stops using the link, leaving the
    /// host to own disconnection. Call from a non-cancellable context.
    func close() async
}
