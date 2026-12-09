import Foundation

/// UUIDs of the Spotflow Observability GATT service and its characteristics.
///
/// See https://docs.spotflow.io/fundamentals/bluetooth-low-energy
public enum GattProfile {
    /// The Spotflow Observability Service advertised by a device running the Device SDK.
    public static let service = uuid("26530001-81E5-4861-82AE-2C92E6887922")

    /// Read-only. Protocol version (major, minor) and, from protocol 1.1, a feature byte (bit 0: the
    /// device takes OTA updates through the gateway). Never requires an encrypted link.
    public static let capabilities = uuid("26530002-81E5-4861-82AE-2C92E6887922")

    /// Read-only. The device ID; used verbatim as the MQTT username towards the Spotflow cloud.
    public static let deviceID = uuid("26530003-81E5-4861-82AE-2C92E6887922")

    /// Read-only. CBOR-encoded session metadata, published to `ingest-cbor` when a session opens.
    public static let sessionMetadata = uuid("26530004-81E5-4861-82AE-2C92E6887922")

    /// Notify. Device -> gateway stream (telemetry, reported configuration; OTA messages in 1.1).
    public static let txStream = uuid("26530005-81E5-4861-82AE-2C92E6887922")

    /// Write without response. Gateway -> device stream (desired configuration; OTA messages in 1.1).
    public static let rxStream = uuid("26530006-81E5-4861-82AE-2C92E6887922")

    /// Read-only and optional. MQTT password for gateways configured to use a device's ingest key.
    public static let ingestKey = uuid("26530007-81E5-4861-82AE-2C92E6887922")

    /// Every characteristic of the service, for characteristic discovery.
    public static let characteristics = [capabilities, deviceID, sessionMetadata, txStream, rxStream, ingestKey]

    /// Reads the self-reported Spotflow ID from a connected, service-discovered [link], without starting a
    /// relay or changing notifications. Call before attaching to select by device ID. The read uses the
    /// link's operation queue. The ID is not proof of identity; ``SpotflowGateway/attach(_:)`` reads it
    /// again during setup. Throws ``BleLinkError`` if the read fails, times out or returns an empty ID.
    public static func readDeviceID(_ link: any BleLink) async throws -> String {
        let read: String?
        do {
            read = try await withTimeout(milliseconds: readTimeoutMilliseconds, clock: SystemClock()) {
                try decodeDeviceID(try await link.read(deviceIDRef))
            }
        } catch let error as BleLinkError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw BleLinkError(message: "could not read Device ID: \(describe(error))")
        }
        guard let read else { throw BleLinkError(message: "Device ID read timed out") }
        return read
    }

    /// A readable name for [uuid], for logs and error messages.
    public static func name(_ uuid: UUID) -> String {
        switch uuid {
        case service: "Spotflow service"
        case capabilities: "Capabilities"
        case deviceID: "Device ID"
        case sessionMetadata: "Session Metadata"
        case txStream: "TX Stream"
        case rxStream: "RX Stream"
        case ingestKey: "Ingest Key"
        default: uuid.uuidString
        }
    }

    static let readTimeoutMilliseconds: Int64 = 10_000

    static func decodeDeviceID(_ value: Data) throws -> String {
        let id = String(decoding: value, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { throw BleLinkError(message: "device reported an empty device ID") }
        return id
    }

    static let capabilitiesRef = GattRef(service: service, characteristic: capabilities)
    static let deviceIDRef = GattRef(service: service, characteristic: deviceID)
    static let sessionMetadataRef = GattRef(service: service, characteristic: sessionMetadata)
    static let txStreamRef = GattRef(service: service, characteristic: txStream)
    static let rxStreamRef = GattRef(service: service, characteristic: rxStream)
    static let ingestKeyRef = GattRef(service: service, characteristic: ingestKey)

    private static func uuid(_ string: String) -> UUID {
        guard let uuid = UUID(uuidString: string) else { preconditionFailure("invalid UUID \(string)") }
        return uuid
    }
}
