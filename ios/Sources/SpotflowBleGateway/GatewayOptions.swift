import Foundation

/// How a ``SpotflowGateway`` runs: where it uploads, how much it may buffer, and what it may do for the
/// devices. Every option has a default that suits production (``default``).
public struct GatewayOptions: Equatable, Sendable {
    /// The broker the gateway uploads to. Spotflow's production broker by default.
    public var endpoint: CloudEndpoint = .production

    /// Size of the RAM tier of the store-and-forward buffer, shared by all devices. Online, data flows
    /// through RAM only and flash is not written; the oldest messages of the device holding the most RAM
    /// spill to flash only once RAM fills up. Data still in RAM is lost if the process is killed (the
    /// gateway writes it to flash when the app moves to the background). 1 MiB by default.
    public var ramBufferBytes: Int64 = 1 << 20

    /// Size of the flash tier of the buffer, shared by all devices; 0 for a RAM-only buffer that never
    /// writes to flash. When the buffer is full, the device holding the most data loses its oldest
    /// messages first. 49 MiB by default.
    public var flashBufferBytes: Int64 = 49 << 20

    /// Whether to relay over-the-air updates (Spotflow BLE protocol 1.1) to devices whose Capabilities
    /// advertise them: the gateway forwards their OTA commands and results, and downloads their firmware
    /// over HTTPS on their behalf. On by default.
    public var otaEnabled = true

    /// Largest OTA artifact the gateway downloads; a device asking for a larger one is told it is too
    /// large. 32 MiB by default.
    public var otaMaxArtifactBytes: Int64 = 32 << 20

    /// Where the flash buffer is kept. Application Support/io.spotflow.ble by default. Only one process
    /// may use a directory: the buffer can't be shared with an app extension. Avoid App Group containers:
    /// the buffer's database stays open, and iOS terminates a suspended app that holds a lock on a file in
    /// a shared container.
    public var storageDirectory: URL?

    /// The defaults: Spotflow's production broker, a 1 MiB RAM and 49 MiB flash buffer, OTA on.
    public static let `default` = GatewayOptions()

    public init() {}

    func validate() throws {
        guard ramBufferBytes >= 0 else { throw GatewayError.invalidOptions("ramBufferBytes must not be negative") }
        guard flashBufferBytes >= 0 else { throw GatewayError.invalidOptions("flashBufferBytes must not be negative") }
        guard otaMaxArtifactBytes > 0 else { throw GatewayError.invalidOptions("otaMaxArtifactBytes must be positive") }
        guard !endpoint.host.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw GatewayError.invalidOptions("the endpoint's host is blank")
        }
        guard (1...65535).contains(endpoint.port) else {
            throw GatewayError.invalidOptions("port \(endpoint.port) is out of range")
        }
    }
}

/// The Spotflow MQTT broker a gateway uploads to. The connection is always TLS, validated by the system
/// trust store.
public struct CloudEndpoint: Hashable, Sendable, CustomStringConvertible {
    public static let defaultPort = 8883

    /// Spotflow's production broker.
    public static let production = CloudEndpoint(host: "mqtt.spotflow.io")

    public let host: String
    public let port: Int

    public init(host: String, port: Int = CloudEndpoint.defaultPort) {
        self.host = host
        self.port = port
    }

    public var description: String { "\(host):\(port)" }
}

/// Supplies the Spotflow ingest key used as the MQTT password for a given device.
///
/// The key is resolved per device ID, and again on every connection attempt, so hosts can rotate keys or
/// provision a distinct key per device. For one workspace key that covers every device, use
/// ``StaticIngestKey``.
public protocol CredentialsProvider: Sendable {
    /// The ingest key (MQTT password) to use for [deviceID].
    func ingestKey(deviceID: String) async throws -> String
}

/// A ``CredentialsProvider`` that returns the same workspace ingest key for every device.
public struct StaticIngestKey: CredentialsProvider {
    private let key: String

    public init(_ key: String) {
        self.key = key
    }

    public func ingestKey(deviceID: String) async throws -> String { key }
}
