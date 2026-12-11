import CocoaMQTT
import Foundation

/// One MQTT-over-TLS connection to the Spotflow cloud for a single device, through CocoaMQTT.
///
/// Authentication follows the Spotflow ingest model: MQTT username = device ID, MQTT password = the
/// ingest key from the credentials provider. The client identifier is left empty: the broker assigns
/// one itself, whatever the client sends, and returns it in the CONNACK. The gateway keeps at most one
/// uplink per device ID.
///
/// Delivery is at-least-once (QoS 1): when a connection is lost, the publishes still waiting for their
/// acknowledgement may or may not have reached the broker, and the gateway sends them again.
///
/// Unlike the Android gateway, this one uses a clean session and lets the client acknowledge desired
/// configuration and OTA commands as they arrive: the cloud sends a device's desired configuration on
/// every new connection, and an unfinished OTA update on every subscription, which is what restores
/// anything lost with the app (see the design document, D1).
///
/// Every connection uses a fresh client. A client keeps publishes that were queued or in flight when its
/// connection dropped, and would send them again on its next connection, next to the drain loop's own
/// retry; a fresh client has nothing of the kind. No automatic reconnect: the drain loop owns it.
final class MqttUplink: Uplink, @unchecked Sendable {
    static let category = "SpotflowMqtt"

    /// How long a connection attempt (TCP, TLS and CONNACK) may take.
    private static let connectTimeoutSeconds: TimeInterval = 30

    /// How long the broker may take to answer a SUBSCRIBE or UNSUBSCRIBE.
    private static let answerTimeoutSeconds: TimeInterval = 30

    private let deviceID: String
    private let credentials: any CredentialsProvider
    private let config: MqttConfig
    private let clock: any GatewayClock
    private let lock = Lock()
    private var session: ClientSession?
    private var handlers = Handlers()
    private var otaMayBeHeld = false

    private struct Handlers {
        var desired: (@Sendable (Data, @escaping @Sendable () -> Void) -> Void)?
        var ota: (@Sendable (Data, @escaping @Sendable () -> Void) -> Void)?
        var lost: (@Sendable () -> Void)?
    }

    /// [clock] times how long the broker may take to answer; the client's own timeouts use the system clock.
    init(deviceID: String, credentials: any CredentialsProvider, config: MqttConfig, clock: any GatewayClock = SystemClock()) {
        self.deviceID = deviceID
        self.credentials = credentials
        self.config = config
        self.clock = clock
    }

    var desiredConfigurationHandler: (@Sendable (Data, @escaping @Sendable () -> Void) -> Void)? {
        get { lock.withLock { handlers.desired } }
        set { lock.withLock { handlers.desired = newValue } }
    }

    var otaCommandHandler: (@Sendable (Data, @escaping @Sendable () -> Void) -> Void)? {
        get { lock.withLock { handlers.ota } }
        set { lock.withLock { handlers.ota = newValue } }
    }

    var onConnectionLost: (@Sendable () -> Void)? {
        get { lock.withLock { handlers.lost } }
        set { lock.withLock { handlers.lost = newValue } }
    }

    private var current: ClientSession? { lock.withLock { session } }

    var isConnected: Bool { current?.isReady ?? false }

    var isOtaSubscribed: Bool { current.map { $0.isReady && $0.otaSubscribed } ?? false }

    var mayHoldOtaSubscription: Bool { lock.withLock { otaMayBeHeld } }

    func subscribeOta() async throws {
        let session = try readySession()
        // Before the SUBACK: the broker may hold the subscription even if the answer never arrives.
        lock.withLock { otaMayBeHeld = true }
        do {
            try await session.subscribe(SpotflowTopics.otaCommands, timeout: Self.answerTimeoutSeconds)
        } catch let error as UplinkNoAnswerError {
            await abandon(session)
            throw error
        }
        session.otaSubscribed = true
    }

    func unsubscribeOta() async throws {
        let session = try readySession()
        do {
            try await session.unsubscribe(SpotflowTopics.otaCommands, timeout: Self.answerTimeoutSeconds)
        } catch let error as UplinkNoAnswerError {
            await abandon(session)
            throw error
        }
        session.otaSubscribed = false
        lock.withLock { otaMayBeHeld = false }
    }

    /// Drops the connection of [session] if it is still the current one, like `disconnect()`. A broker that
    /// does not answer is taken for a half-open connection, as a stalled publish is: the drain loop then
    /// makes a new one, instead of keeping a connection that may carry nothing.
    private func abandon(_ session: ClientSession) async {
        guard isCurrent(session) else { return }
        Log.w(Self.category, "no answer from the broker for \(deviceID); dropping the connection")
        session.ready = false
        session.discard()
        await session.disconnected.join()
    }

    private func readySession() throws -> ClientSession {
        guard let session = current, session.isReady else {
            throw UplinkDisconnectedError(description: "MQTT is not connected", rejectedByBroker: false)
        }
        return session
    }

    /// Connects and subscribes to the desired-configuration topic. Throws `MqttAuthError` if the broker
    /// rejects the credentials, or `MqttConnectError` for other connect failures.
    func connect() async throws {
        let ingestKey = try await credentials.ingestKey(deviceID: deviceID)
        let fresh = ClientSession(uplink: self, deviceID: deviceID, config: config, clock: clock)
        let previous = lock.withLock { () -> ClientSession? in
            defer { session = fresh }
            // With a clean session, a subscription ends with its connection.
            otaMayBeHeld = false
            return session
        }
        previous?.discard()
        do {
            try await fresh.connect(ingestKey: ingestKey, timeout: Self.connectTimeoutSeconds)
        } catch {
            // Never leave a half-established connection (e.g. connected but not subscribed).
            fresh.discard()
            if error is CancellationError || error is MqttAuthError || error is MqttConnectError { throw error }
            throw MqttConnectError(description: "MQTT connection failed (\(describe(error)))")
        }
    }

    func startPublish(topic: String, payload: Data) -> Deferred<Void> {
        guard let session = current, session.isReady else {
            let failed = Deferred<Void>()
            failed.fail(UplinkDisconnectedError(description: "MQTT is not connected", rejectedByBroker: false))
            return failed
        }
        return session.publish(topic: topic, payload: payload)
    }

    func disconnect() async {
        guard let session = current else { return }
        session.ready = false // a deliberate disconnect is not a lost connection
        session.discard()
        await session.disconnected.join()
    }

    // MARK: - Callbacks from the client session

    fileprivate func isCurrent(_ session: ClientSession) -> Bool {
        lock.withLock { self.session === session }
    }

    fileprivate func sessionLost(_ session: ClientSession) {
        guard isCurrent(session) else { return }
        onConnectionLost?()
    }

    /// The broker accepts a subscription to `config-cbor-c2d` but publishes desired configuration on a
    /// per-device topic below it (seen: `config-cbor-c2d/<workspace>/<device>`), which that filter doesn't
    /// match under MQTT rules. Like the Device SDK, anything under the topic is desired configuration.
    fileprivate func received(_ session: ClientSession, topic: String, payload: Data) {
        guard isCurrent(session) else { return }
        let kind: String
        let handler: (@Sendable (Data, @escaping @Sendable () -> Void) -> Void)?
        if SpotflowTopics.isTopicOrBelow(SpotflowTopics.desiredConfiguration, topic) {
            kind = "desired configuration"
            handler = desiredConfigurationHandler
        } else if SpotflowTopics.isTopicOrBelow(SpotflowTopics.otaCommands, topic) {
            kind = "OTA command"
            handler = otaCommandHandler
        } else {
            Log.w(Self.category, "ignoring message for \(deviceID) on unexpected topic '\(topic)'")
            return
        }
        Log.d(Self.category, "\(kind) for \(deviceID) on '\(topic)' (\(payload.count) bytes)")
        // The client has acknowledged it already; the cloud sends it again on the next connection.
        handler?(payload) {}
    }
}

/// An MQTT 5 reason code, for logs and errors.
private func reasonName(_ code: UInt8) -> String {
    "reason code 0x" + String(code, radix: 16, uppercase: true)
}

/// One CocoaMQTT client, used for a single connection, and what is known about that connection.
private final class ClientSession: @unchecked Sendable {
    private let client: CocoaMQTT5
    private let queue: DispatchQueue
    private weak var uplink: MqttUplink?
    private let deviceID: String
    private let clock: any GatewayClock
    private let lock = Lock()

    private var readyFlag = false
    /// Set once the client has started connecting: from then on it reports a disconnect in the end.
    private var started = false
    /// Set once the gateway gave up on this client: whatever ends its connection then is not the broker's
    /// objection to a message.
    private var discarded = false
    /// Set once the connection has ended: nothing registered after that would ever be answered.
    private var lostFlag = false
    private var otaSubscribedFlag = false
    private var publishes: [UInt16: Deferred<Void>] = [:]
    private var subscriptions: [String: Deferred<Void>] = [:]
    private var unsubscriptions: [String: Deferred<Void>] = [:]
    /// The reason of the broker's DISCONNECT, if it sent one.
    private var brokerReason: CocoaMQTTDISCONNECTReasonCode?

    /// Completes with the CONNACK.
    private let connected = Deferred<Void>()

    /// Completes once the client has disconnected, or never connected.
    let disconnected = Deferred<Void>()

    init(uplink: MqttUplink, deviceID: String, config: MqttConfig, clock: any GatewayClock) {
        self.uplink = uplink
        self.deviceID = deviceID
        self.clock = clock
        queue = DispatchQueue(label: "io.spotflow.ble.mqtt.\(deviceID)")
        // Empty, for the broker to assign (allowed with a clean session). CocoaMQTT refuses a CONNACK that
        // assigns an identifier when the client supplied one, which the Spotflow broker does.
        client = CocoaMQTT5(clientID: "", host: config.host, port: UInt16(config.port))
        client.username = deviceID
        client.keepAlive = config.keepAliveSeconds
        client.cleanSession = true
        client.autoReconnect = false
        client.enableSSL = config.useTls
        client.inflightWindowSize = 16
        client.messageQueueSize = 1024
        client.delegateQueue = queue
        // CocoaMQTT's own log stays at its default level, warnings: its debug output includes payloads and
        // the CONNECT packet with the ingest key. The level is process-wide, so the host app can change it.
        installCallbacks()
    }

    var isReady: Bool {
        lock.withLock { readyFlag } && client.connState == .connected
    }

    var ready: Bool {
        get { lock.withLock { readyFlag } }
        set { lock.withLock { readyFlag = newValue } }
    }

    var otaSubscribed: Bool {
        get { lock.withLock { otaSubscribedFlag } }
        set { lock.withLock { otaSubscribedFlag = newValue } }
    }

    func connect(ingestKey: String, timeout: TimeInterval) async throws {
        client.password = ingestKey
        let started = lock.withLock {
            self.started = client.connect(timeout: timeout)
            return self.started
        }
        guard started else {
            disconnected.complete(())
            throw MqttConnectError(description: "MQTT connection could not be started")
        }
        // The client's timeout covers the socket only: a broker that never answers is given up on here.
        try await within(timeout, MqttConnectError(description: "MQTT connection timed out")) { try await $0.connected.value() }
        try await subscribe(SpotflowTopics.desiredConfiguration, timeout: timeout)
        ready = true
    }

    /// Subscribes to [topic] at QoS 1. Throws if the connection is lost meanwhile or the broker refuses
    /// (`MqttConnectError`), or `UplinkNoAnswerError` if no answer comes within [timeout] seconds.
    func subscribe(_ topic: String, timeout: TimeInterval) async throws {
        let answer = Deferred<Void>()
        try register("subscribing") { subscriptions[topic] = answer }
        // The client sends nothing for a subscription it cannot make: the timeout covers that too.
        client.subscribe(topic, qos: .qos1)
        do {
            let noAnswer = UplinkNoAnswerError(description: "no answer to the subscription to '\(topic)'")
            try await within(timeout, noAnswer) { _ in try await answer.value() }
        } catch {
            // An answer that still comes must not complete a later subscription to the same topic.
            lock.withLock { if subscriptions[topic] === answer { subscriptions[topic] = nil } }
            throw error
        }
    }

    /// Ends the subscription to [topic]. Throws like `subscribe`.
    func unsubscribe(_ topic: String, timeout: TimeInterval) async throws {
        let answer = Deferred<Void>()
        try register("unsubscribing") { unsubscriptions[topic] = answer }
        client.unsubscribe(topic)
        do {
            let noAnswer = UplinkNoAnswerError(description: "no answer to the unsubscription from '\(topic)'")
            try await within(timeout, noAnswer) { _ in try await answer.value() }
        } catch {
            lock.withLock { if unsubscriptions[topic] === answer { unsubscriptions[topic] = nil } }
            throw error
        }
    }

    /// Runs [store] under the lock, unless the connection has ended: then nothing would answer.
    private func register(_ what: String, _ store: () -> Void) throws {
        try lock.withLock {
            guard !lostFlag else { throw MqttConnectError(description: "MQTT connection lost before \(what)") }
            store()
        }
    }

    /// Waits for [operation] at most [timeout] seconds; throws [timedOut] then.
    private func within(_ timeout: TimeInterval, _ timedOut: any Error, _ operation: @escaping @Sendable (ClientSession) async throws -> Void) async throws {
        let answered: Void? = try await withTimeout(milliseconds: Int64(timeout * 1000), clock: clock) { [self] in
            try await operation(self)
        }
        guard answered != nil else { throw timedOut }
    }

    func publish(topic: String, payload: Data) -> Deferred<Void> {
        let acknowledged = Deferred<Void>()
        // Under the lock, so the acknowledgement (handled on the delegate queue, which takes it too)
        // cannot arrive before the publish is registered, and a lost connection cannot be missed.
        lock.withLock {
            guard !lostFlag else {
                acknowledged.fail(UplinkDisconnectedError(description: "MQTT connection lost", rejectedByBroker: false))
                return
            }
            let message = CocoaMQTT5Message(topic: topic, payload: [UInt8](payload), qos: .qos1)
            let id = client.publish(message, properties: MqttPublishProperties())
            if id > 0 {
                publishes[UInt16(id)] = acknowledged
            } else if readyFlag && client.connState == .connected {
                // Refused by the client itself, over a live connection: by the broker's limits (e.g. its
                // Maximum Packet Size), which a retry won't change. Counted against the message.
                acknowledged.fail(UplinkRefusedError(description: "MQTT client refused the publish (over the broker's limits)"))
            } else {
                acknowledged.fail(UplinkDisconnectedError(description: "MQTT client refused the publish", rejectedByBroker: false))
            }
        }
        return acknowledged
    }

    /// Stops using this client and makes sure it ends up disconnected.
    func discard() {
        let started = lock.withLock { () -> Bool in
            readyFlag = false
            discarded = true
            return self.started
        }
        // A client that has started connecting reports its disconnect in the end, also when its state does
        // not say "connecting" yet (the client updates it asynchronously).
        if started && !disconnected.isCompleted {
            client.disconnect()
        } else {
            disconnected.complete(())
        }
    }

    private func installCallbacks() {
        client.didConnectAck = { [weak self] _, reason, _ in
            self?.onConnAck(reason)
        }
        client.didPublishAck = { [weak self] _, id, ack in
            self?.onPubAck(id, ack?.reasonCode)
        }
        client.didSubscribeTopics = { [weak self] _, success, failed, ack in
            self?.onSubAck(success: success, failed: failed, ack: ack)
        }
        client.didUnsubscribeTopics = { [weak self] _, topics, _ in
            self?.onUnsubAck(topics)
        }
        client.didReceiveMessage = { [weak self] _, message, _, _ in
            guard let self else { return }
            self.uplink?.received(self, topic: message.topic, payload: Data(message.payload))
        }
        // The broker's DISCONNECT, which comes before the connection closes. Kept here: the client forgets
        // its reason when the socket then closes with an error, as it does after a broker's DISCONNECT.
        client.didDisconnectReasonCode = { [weak self] _, reason in
            guard let self else { return }
            self.lock.withLock { self.brokerReason = reason }
        }
        client.didDisconnect = { [weak self] _, error in
            self?.onDisconnected(error)
        }
    }

    private func onConnAck(_ reason: CocoaMQTTCONNACKReasonCode) {
        if reason == .success {
            Log.i(MqttUplink.category, "MQTT connected for \(deviceID)")
            connected.complete(())
            return
        }
        // Don't expose broker-provided text from an attempt that used a secret.
        switch reason {
        case .badUsernameOrPassword:
            connected.fail(MqttAuthError(description: "Broker rejected the ingest key (BAD_USER_NAME_OR_PASSWORD)"))
        case .notAuthorized:
            connected.fail(MqttAuthError(description: "Broker rejected the ingest key (NOT_AUTHORIZED)"))
        case .banned:
            connected.fail(MqttAuthError(description: "Broker rejected the ingest key (BANNED)"))
        default:
            connected.fail(MqttConnectError(description: "Broker refused the connection (\(reasonName(reason.rawValue)))"))
        }
    }

    private func onPubAck(_ id: UInt16, _ reason: CocoaMQTTPUBACKReasonCode?) {
        guard let acknowledged = lock.withLock({ publishes.removeValue(forKey: id) }) else { return }
        switch reason {
        case nil, .success?, .noMatchingSubscribers?:
            acknowledged.complete(())
        case .quotaExceeded?:
            acknowledged.fail(UplinkThrottledError(description: "Broker refused the message: quota exceeded"))
        case let reason?:
            acknowledged.fail(UplinkRefusedError(description: "Broker refused the message (\(reasonName(reason.rawValue)))"))
        }
    }

    private func onSubAck(success: NSDictionary, failed: [String], ack: MqttDecodeSubAck?) {
        let reasonCodes = ack?.reasonCodes ?? []
        let refused = reasonCodes.contains(where: { $0.rawValue >= 0x80 })
        let answers = lock.withLock { () -> [(String, Deferred<Void>)] in
            let topics = (success.allKeys.compactMap { $0 as? String }) + failed
            return topics.compactMap { topic in subscriptions.removeValue(forKey: topic).map { (topic, $0) } }
        }
        for (topic, answer) in answers {
            if refused || failed.contains(topic) {
                let codes = reasonCodes.map { reasonName($0.rawValue) }
                answer.fail(MqttConnectError(description: "Broker refused the subscription to '\(topic)' (\(codes))"))
            } else {
                Log.d(MqttUplink.category, "subscribed \(deviceID) to '\(topic)'")
                answer.complete(())
            }
        }
    }

    private func onUnsubAck(_ topics: [String]) {
        let answers = lock.withLock { topics.compactMap { unsubscriptions.removeValue(forKey: $0) } }
        for answer in answers { answer.complete(()) }
    }

    private func onDisconnected(_ error: (any Error)?) {
        let (wasReady, wasDiscarded, pending, reason) = lock.withLock { () -> (Bool, Bool, [Deferred<Void>], CocoaMQTTDISCONNECTReasonCode?) in
            let wasReady = readyFlag
            readyFlag = false
            lostFlag = true
            let pending = Array(publishes.values) + Array(subscriptions.values) + Array(unsubscriptions.values)
            publishes.removeAll()
            subscriptions.removeAll()
            unsubscriptions.removeAll()
            return (wasReady, discarded, pending, brokerReason)
        }
        let rejected = !wasDiscarded && Self.isBrokersObjection(reason, error)
        let name = reason.map { reasonName($0.rawValue) } ?? error.map(describe) ?? "connection closed"
        connected.fail(MqttConnectError(description: "MQTT connection failed (\(name))"))
        for answer in pending {
            answer.fail(UplinkDisconnectedError(description: "MQTT connection lost (\(name))", rejectedByBroker: rejected))
        }
        disconnected.complete(())
        if wasReady {
            Log.w(MqttUplink.category, "MQTT disconnected for \(deviceID) (\(name))")
            uplink?.sessionLost(self)
        }
    }

    /// Whether the broker ended the connection, given its DISCONNECT's [reason] if it sent one and the
    /// [error] the socket closed with, in a way that suggests it objects to what the client sent: with a
    /// reason that is not one of its own, or by closing the socket without a word, as the Android gateway
    /// takes it too. A connection lost to the network (reset, timed out) or ended by the client is not.
    private static func isBrokersObjection(_ reason: CocoaMQTTDISCONNECTReasonCode?, _ error: (any Error)?) -> Bool {
        if let reason { return !isBrokersOwnReason(reason) }
        return isClosedByPeer(error)
    }

    /// Whether the socket closed because the broker closed it: the socket reports
    /// `MGCDAsyncSocketClosedError` for an orderly close by the peer (end of stream, or TLS close_notify),
    /// and an error of its own for a reset or timeout. Over TLS, a peer that closes the TCP connection
    /// without close_notify cannot be told apart from a reset: such a close is not counted.
    private static func isClosedByPeer(_ error: (any Error)?) -> Bool {
        guard let error else { return false } // closed by the client (e.g. a missed PINGRESP)
        let nsError = error as NSError
        // MqttCocoaAsyncSocket's MGCDAsyncSocketErrorDomain and MGCDAsyncSocketClosedError; the module is
        // not imported, as this package does not depend on it directly.
        return nsError.domain == "MGCDAsyncSocketErrorDomain" && nsError.code == 7
    }

    /// Whether the broker ended the connection for a reason of its own, as opposed to objecting to what the
    /// client sent.
    private static func isBrokersOwnReason(_ reason: CocoaMQTTDISCONNECTReasonCode) -> Bool {
        switch reason {
        case .normalDisconnection, .serverBusy, .serverShuttingDown, .keepAliveTimeout, .sessionTakenOver,
             .administrativeAction, .useAnotherServer, .serverMoved, .connectionRateExceeded, .maximumConnectTime,
             // Rate and quota limits are about how much is sent, not about any one message.
             .messageRateTooHigh, .quotaExceeded, .receiveMaximumExceeded:
            return true
        default:
            return false
        }
    }
}
