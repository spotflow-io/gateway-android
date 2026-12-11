import Foundation
import Testing
@testable import SpotflowBleGateway

/// `MqttUplink` over the real CocoaMQTT client against a scripted broker: pins the client's behavior the
/// gateway relies on (reason codes, acknowledgements, ordering, how a connection ends).
@Suite(.serialized) struct MqttUplinkBrokerTests {
    private func uplink(_ broker: ScriptedBroker, key: String = "ingest-key", clock: any GatewayClock = SystemClock()) -> MqttUplink {
        MqttUplink(
            deviceID: "device-1",
            credentials: StaticIngestKey(key),
            config: MqttConfig(host: "127.0.0.1", port: broker.port, useTls: false),
            clock: clock
        )
    }

    @Test func connectsAsTheDeviceWithTheIngestKeyAndSubscribes() async throws {
        let broker = try await ScriptedBroker.start()
        defer { broker.stop() }
        let uplink = uplink(broker)
        try await uplink.connect()
        #expect(uplink.isConnected)
        let connect = try #require(broker.receivedConnects.first)
        #expect(connect.clientID.isEmpty) // for the broker to assign
        #expect(connect.username == "device-1")
        #expect(connect.password == "ingest-key")
        #expect(connect.cleanStart)
        #expect(broker.receivedSubscriptions == [SpotflowTopics.desiredConfiguration])
        await uplink.disconnect()
        #expect(!uplink.isConnected)
    }

    /// The Spotflow broker assigns the client identifier itself, so the gateway leaves it to it.
    @Test func theBrokerAssignsTheClientIdentifier() async throws {
        let broker = try await ScriptedBroker.start()
        defer { broker.stop() }
        broker.assignClientIdentifier("device-1")
        let uplink = uplink(broker)
        try await uplink.connect()
        #expect(uplink.isConnected)
        try await uplink.publish(topic: SpotflowTopics.ingest, payload: Data([1]))
        await uplink.disconnect()
    }

    @Test func aBrokerThatAssignsNoClientIdentifierIsRefused() async throws {
        let broker = try await ScriptedBroker.start()
        defer { broker.stop() }
        broker.assignClientIdentifier(nil)
        let uplink = uplink(broker)
        await #expect(throws: MqttConnectError.self) { try await uplink.connect() }
        #expect(!uplink.isConnected)
    }

    @Test func aRejectedKeyIsAnAuthError() async throws {
        let broker = try await ScriptedBroker.start()
        defer { broker.stop() }
        broker.answerConnect(with: 0x86) // Bad User Name or Password
        await #expect(throws: MqttAuthError.self) { try await uplink(broker).connect() }
    }

    @Test func anotherRefusalIsRetryable() async throws {
        let broker = try await ScriptedBroker.start()
        defer { broker.stop() }
        broker.answerConnect(with: 0x88) // Server unavailable
        await #expect(throws: MqttConnectError.self) { try await uplink(broker).connect() }
    }

    @Test func aRefusedSubscriptionFailsTheConnect() async throws {
        let broker = try await ScriptedBroker.start()
        defer { broker.stop() }
        broker.answerSubscribes(with: 0x87)
        let uplink = uplink(broker)
        await #expect(throws: MqttConnectError.self) { try await uplink.connect() }
        #expect(!uplink.isConnected)
    }

    @Test func publishesAreAcknowledgedAndArriveInOrder() async throws {
        let broker = try await ScriptedBroker.start()
        defer { broker.stop() }
        let uplink = uplink(broker)
        try await uplink.connect()
        let started = (0..<20).map { uplink.startPublish(topic: SpotflowTopics.ingest, payload: Data([UInt8($0)])) }
        for publish in started { try await publish.value() }
        #expect(broker.receivedPublishes.map { $0.payload[0] } == Array(0..<20))
        #expect(broker.receivedPublishes.allSatisfy { $0.topic == SpotflowTopics.ingest })
        await uplink.disconnect()
    }

    @Test func aBrokerOverQuotaThrottles() async throws {
        let broker = try await ScriptedBroker.start()
        defer { broker.stop() }
        let uplink = uplink(broker)
        try await uplink.connect()
        broker.answerPublishes(with: .refuse(0x97))
        await #expect(throws: UplinkThrottledError.self) { try await uplink.publish(topic: SpotflowTopics.ingest, payload: Data([1])) }
        await uplink.disconnect()
    }

    @Test func aRefusedMessageIsRefused() async throws {
        let broker = try await ScriptedBroker.start()
        defer { broker.stop() }
        let uplink = uplink(broker)
        try await uplink.connect()
        broker.answerPublishes(with: .refuse(0x87))
        await #expect(throws: UplinkRefusedError.self) { try await uplink.publish(topic: SpotflowTopics.ingest, payload: Data([1])) }
        await uplink.disconnect()
    }

    /// The client itself refuses a message over the broker's Maximum Packet Size. That is about the
    /// message, which the drain loop then drops after a few tries; a lost connection would never be.
    @Test func aMessageOverTheBrokersLimitIsRefused() async throws {
        let broker = try await ScriptedBroker.start()
        defer { broker.stop() }
        broker.announceMaximumPacketSize(1024)
        let uplink = uplink(broker)
        try await uplink.connect()
        await #expect(throws: UplinkRefusedError.self) {
            try await uplink.publish(topic: SpotflowTopics.ingest, payload: Data(count: 2048))
        }
        #expect(uplink.isConnected)
        try await uplink.publish(topic: SpotflowTopics.ingest, payload: Data([1]))
        #expect(broker.receivedPublishes.map(\.payload) == [Data([1])])
        await uplink.disconnect()
    }

    @Test func aBrokerThatObjectsByDisconnectingRejectsThePublish() async throws {
        let broker = try await ScriptedBroker.start()
        defer { broker.stop() }
        let uplink = uplink(broker)
        try await uplink.connect()
        broker.answerPublishes(with: .disconnect(0x81)) // Malformed packet
        do {
            try await uplink.publish(topic: SpotflowTopics.ingest, payload: Data([1]))
            Issue.record("the publish succeeded")
        } catch let error as UplinkDisconnectedError {
            #expect(error.rejectedByBroker)
        }
        #expect(!uplink.isConnected)
    }

    @Test func aBrokerShuttingDownDoesNotBlameTheMessage() async throws {
        let broker = try await ScriptedBroker.start()
        defer { broker.stop() }
        let uplink = uplink(broker)
        try await uplink.connect()
        broker.answerPublishes(with: .disconnect(0x8B)) // Server shutting down
        do {
            try await uplink.publish(topic: SpotflowTopics.ingest, payload: Data([1]))
            Issue.record("the publish succeeded")
        } catch let error as UplinkDisconnectedError {
            #expect(!error.rejectedByBroker)
        }
    }

    /// Like the Android gateway, a broker that hangs up on a message without a word is taken to object to
    /// it, so a message it always hangs up on is dropped in the end instead of blocking the buffer.
    @Test func aBrokerThatHangsUpWithoutAWordRejectsThePublish() async throws {
        let broker = try await ScriptedBroker.start()
        defer { broker.stop() }
        let uplink = uplink(broker)
        let lost = Deferred<Void>()
        uplink.onConnectionLost = { lost.complete(()) }
        try await uplink.connect()
        broker.answerPublishes(with: .close)
        do {
            try await uplink.publish(topic: SpotflowTopics.ingest, payload: Data([1]))
            Issue.record("the publish succeeded")
        } catch let error as UplinkDisconnectedError {
            #expect(error.rejectedByBroker)
        }
        try await eventually("the loss is reported") { lost.isCompleted }
    }

    @Test func aDeliberateDisconnectDoesNotBlameThePendingPublish() async throws {
        let broker = try await ScriptedBroker.start()
        defer { broker.stop() }
        let uplink = uplink(broker)
        try await uplink.connect()
        broker.answerPublishes(with: .ignore)
        let publish = uplink.startPublish(topic: SpotflowTopics.ingest, payload: Data([1]))
        try await eventually("published") { broker.receivedPublishes.count == 1 }
        await uplink.disconnect() // the broker closes the connection on the DISCONNECT
        do {
            try await publish.value()
            Issue.record("the publish succeeded")
        } catch let error as UplinkDisconnectedError {
            #expect(!error.rejectedByBroker)
        }
    }

    @Test func aDeliberateDisconnectIsNotReportedAsLost() async throws {
        let broker = try await ScriptedBroker.start()
        defer { broker.stop() }
        let uplink = uplink(broker)
        let lost = Deferred<Void>()
        uplink.onConnectionLost = { lost.complete(()) }
        try await uplink.connect()
        await uplink.disconnect()
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(!lost.isCompleted)
    }

    @Test func desiredConfigurationBelowTheSubscribedTopicIsDelivered() async throws {
        let broker = try await ScriptedBroker.start()
        defer { broker.stop() }
        let uplink = uplink(broker)
        let received = Locked<[Data]>([])
        uplink.desiredConfigurationHandler = { payload, ack in
            received.withLock { $0.append(payload) }
            ack()
        }
        try await uplink.connect()
        broker.publish(topic: "config-cbor-c2d/workspace/device-1", payload: Data([0xA0]))
        try await eventually("delivered") { received.current == [Data([0xA0])] }
        // Acknowledged by the client on arrival (design decision D1).
        try await eventually("acknowledged") { broker.clientAcknowledgements.count == 1 }
        await uplink.disconnect()
    }

    @Test func otaCommandsAreSubscribedOnDemand() async throws {
        let broker = try await ScriptedBroker.start()
        defer { broker.stop() }
        let uplink = uplink(broker)
        let received = Locked<[Data]>([])
        uplink.otaCommandHandler = { payload, _ in received.withLock { $0.append(payload) } }
        try await uplink.connect()
        #expect(!uplink.isOtaSubscribed)
        try await uplink.subscribeOta()
        #expect(uplink.isOtaSubscribed)
        #expect(broker.receivedSubscriptions.last == SpotflowTopics.otaCommands)
        broker.publish(topic: "ota-cbor-c2d/workspace/device-1", payload: Data([0x0A]))
        try await eventually("delivered") { received.current == [Data([0x0A])] }
        try await uplink.unsubscribeOta()
        #expect(!uplink.isOtaSubscribed)
        await uplink.disconnect()
    }

    /// No answer is not a refusal: the connection is likely half-open, so it is dropped for the drain loop
    /// to make a new one and subscribe again there.
    @Test func anUnansweredSubscriptionDropsTheConnection() async throws {
        let broker = try await ScriptedBroker.start()
        defer { broker.stop() }
        let clock = ManualClock()
        let uplink = uplink(broker, clock: clock)
        let lost = Deferred<Void>()
        uplink.onConnectionLost = { lost.complete(()) }
        try await uplink.connect()
        broker.answerSubscribes(with: nil)
        let subscribing = Task { try await uplink.subscribeOta() }
        try await eventually("subscribing") { broker.receivedSubscriptions.last == SpotflowTopics.otaCommands }
        try await eventually("waiting for the answer") { clock.sleeperCount == 1 }
        await clock.advance(by: 30_000)
        await #expect(throws: UplinkNoAnswerError.self) { try await subscribing.value }
        #expect(!uplink.isConnected)
        #expect(!lost.isCompleted) // dropped deliberately, like a stalled publish

        broker.answerSubscribes(with: 1)
        try await uplink.connect()
        try await uplink.subscribeOta()
        #expect(uplink.isOtaSubscribed)
        await uplink.disconnect()
    }

    @Test func publishingWhileDisconnectedFailsAtOnce() async throws {
        let broker = try await ScriptedBroker.start()
        defer { broker.stop() }
        await #expect(throws: UplinkDisconnectedError.self) {
            try await uplink(broker).publish(topic: SpotflowTopics.ingest, payload: Data([1]))
        }
    }

    /// Against Spotflow's production broker, over TLS: a made-up key must get the broker's answer (bad
    /// credentials), which proves TLS (with SNI) and MQTT work end to end. Needs the network, so it runs
    /// only with SPOTFLOW_BROKER_TESTS=1.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SPOTFLOW_BROKER_TESTS"] == "1"))
    func theProductionBrokerAnswersOverTls() async throws {
        let uplink = MqttUplink(
            deviceID: "ios-gateway-test",
            credentials: StaticIngestKey("not-a-real-key"),
            config: MqttConfig(endpoint: .production)
        )
        await #expect(throws: MqttAuthError.self) { try await uplink.connect() }
    }

    @Test func anUnreachableBrokerFailsToConnect() async throws {
        let broker = try await ScriptedBroker.start()
        let port = broker.port
        broker.stop()
        let uplink = MqttUplink(deviceID: "device-1", credentials: StaticIngestKey("k"), config: MqttConfig(host: "127.0.0.1", port: port, useTls: false))
        await #expect(throws: MqttConnectError.self) { try await uplink.connect() }
    }
}
