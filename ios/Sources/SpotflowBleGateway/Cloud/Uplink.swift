import Foundation

/// MQTT topic names on the Spotflow broker. Telemetry, reported configuration and OTA results are
/// published to fixed topics; desired configuration and OTA commands arrive on a per-device topic
/// *below* the one subscribed to (`config-cbor-c2d/<workspace>/<device>`), so those are matched by prefix.
enum SpotflowTopics {
    static let ingest = "ingest-cbor"
    static let reportedConfiguration = "config-cbor-d2c"
    static let desiredConfiguration = "config-cbor-c2d"
    /// OTA commands for the device (subscribed to only for devices that take OTA updates).
    static let otaCommands = "ota-cbor-c2d"
    /// The device's OTA update results.
    static let otaResults = "ota-cbor-d2c"

    /// Whether [topic] is [base] itself or any topic below it.
    static func isTopicOrBelow(_ base: String, _ topic: String) -> Bool {
        topic == base || topic.hasPrefix(base + "/")
    }
}

/// How `MqttUplink` reaches the broker. Messages are published with QoS 1: a message stays buffered
/// until the broker acknowledges it, and may be delivered twice.
struct MqttConfig: Sendable {
    var host = CloudEndpoint.production.host
    var port = CloudEndpoint.production.port
    /// Off only to test against a local broker: a `CloudEndpoint` is always TLS.
    var useTls = true
    /// MQTT keep-alive. Every device has its own connection, each pinging at this interval while idle,
    /// so a short one costs battery. A dead link is noticed sooner whenever there is data to send.
    var keepAliveSeconds: UInt16 = 60

    init(endpoint: CloudEndpoint) {
        host = endpoint.host
        port = endpoint.port
    }

    init(host: String, port: Int, useTls: Bool) {
        self.host = host
        self.port = port
        self.useTls = useTls
    }
}

/// The broker rejected the credentials (e.g. a bad ingest key). Retrying with the same key is pointless,
/// so the gateway only tries again after a long pause, asking the `CredentialsProvider` anew.
struct MqttAuthError: Error, CustomStringConvertible {
    let description: String
}

/// The broker refused or failed the connection for a reason that may be transient. Retryable.
struct MqttConnectError: Error, CustomStringConvertible {
    let description: String
}

/// The broker did not answer a subscription or unsubscription in time. Unlike a refusal, this says nothing
/// about the request: the connection is likely half-open, so the uplink has dropped it.
struct UplinkNoAnswerError: Error, CustomStringConvertible {
    let description: String
}

/// The broker refused a publish because the workspace is over its quota: a matter of how much is being
/// sent, not of this message. Retried later; never a reason to drop the message.
struct UplinkThrottledError: Error, CustomStringConvertible {
    let description: String
}

/// The broker answered a publish with an error reason code.
struct UplinkRefusedError: Error, CustomStringConvertible {
    let description: String
}

/// The connection ended while a publish was waiting for its acknowledgement, so it is unknown whether
/// the broker got the message. [rejectedByBroker]: the broker closed the connection itself, with no reason
/// or not for a reason of its own (such as shutting down or another client taking over), which suggests it
/// objects to what was just sent. A connection lost to the network, or ended by the gateway, never sets it.
struct UplinkDisconnectedError: Error, CustomStringConvertible {
    let description: String
    let rejectedByBroker: Bool
}

/// The cloud uplink used by a device's drain loop. Abstracted so `MqttUplink` can be swapped for a fake
/// in orchestration tests.
protocol Uplink: AnyObject, Sendable {
    /// Whether the uplink has a live connection that is ready for publishing (connected *and* subscribed).
    var isConnected: Bool { get }

    /// Invoked when desired configuration arrives from the cloud (to be written to the device). The
    /// handler calls `ack` once the payload has been handled. With automatic acknowledgement (iOS) the
    /// broker already has its acknowledgement, and `ack` does nothing.
    var desiredConfigurationHandler: (@Sendable (Data, @escaping @Sendable () -> Void) -> Void)? { get set }

    /// Invoked when an OTA command arrives, like `desiredConfigurationHandler`.
    var otaCommandHandler: (@Sendable (Data, @escaping @Sendable () -> Void) -> Void)? { get set }

    /// Invoked, on any thread, when an established connection is lost (not after `disconnect()`).
    var onConnectionLost: (@Sendable () -> Void)? { get set }

    /// Whether OTA commands are subscribed to on the current connection; false after every `connect()`.
    var isOtaSubscribed: Bool { get }

    /// Whether a subscription to OTA commands may still be held by the broker for this device. With a
    /// clean session (iOS) it never outlives its connection.
    var mayHoldOtaSubscription: Bool { get }

    /// Subscribes to OTA commands on the current connection; the cloud then sends an unfinished update
    /// again. Throws if the connection is lost meanwhile or the broker refuses. A broker that does not
    /// answer in time gets `UplinkNoAnswerError`, and the connection is dropped (not reported as lost).
    func subscribeOta() async throws

    /// Ends the subscription to OTA commands. Throws like `subscribeOta()`.
    func unsubscribeOta() async throws

    /// Connects and subscribes. Throws `MqttAuthError` for a rejected key, else a retryable error.
    /// Cancelling it leaves no connection behind.
    func connect() async throws

    /// Starts publishing one payload to [topic]; the returned deferred completes once the broker
    /// acknowledges it. Publishes reach the broker in the order they were started.
    ///
    /// The deferred fails with `UplinkDisconnectedError` as soon as the connection is lost,
    /// `UplinkThrottledError` if the broker is over quota, or `UplinkRefusedError` if the broker refused
    /// the message itself. A publish that did not complete is never retried by the uplink itself.
    func startPublish(topic: String, payload: Data) -> Deferred<Void>

    /// Disconnects and releases the connection.
    func disconnect() async
}

extension Uplink {
    /// Publishes one payload and waits for the broker's acknowledgement; see `startPublish`.
    func publish(topic: String, payload: Data) async throws {
        try await startPublish(topic: topic, payload: payload).value()
    }
}
