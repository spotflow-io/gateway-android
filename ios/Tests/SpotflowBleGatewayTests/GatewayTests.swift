import Foundation
import Testing
@testable import SpotflowBleGateway

/// The gateway end to end, over fake links and uplinks.
@Suite struct GatewayTests {
    let platform = FakePlatform()
    let clock = ManualClock()
    let directory = temporaryDirectory()

    private func gateway(
        ota: Bool = false,
        flash: Int64 = 1 << 20,
        deviceKeys: Bool = false
    ) -> SpotflowGateway {
        var options = GatewayOptions()
        options.storageDirectory = directory
        options.otaEnabled = ota
        options.flashBufferBytes = flash
        let queueID: @Sendable (String, String) throws -> String = { deviceID, key in "device:\(deviceID)-\(key)" }
        let queueIDs = deviceKeys ? queueID : nil
        return SpotflowGateway(options: options, platform: platform, clock: clock, deviceKeyQueueID: queueIDs)
    }

    private func ready(_ attachment: SpotflowBleGateway.Attachment) async throws {
        try await eventually("the attachment is ready") {
            if case .ready = attachment.state { return true }
            return false
        }
    }

    private func ended(_ attachment: SpotflowBleGateway.Attachment) async throws -> AttachmentEnd {
        var end: AttachmentEnd?
        try await eventually("the attachment ends") {
            if case let .ended(result) = attachment.state { end = result }
            return end != nil
        }
        return end!
    }

    @Test func aDeviceIsRelayedAfterItsSetupReads() async throws {
        let gateway = gateway()
        defer { gateway.shutdown() }
        let link = FakeLink()
        let attachment = try gateway.attach(link)
        try await ready(attachment)
        #expect(attachment.state == .ready(deviceID: "device-1"))
        #expect(link.calls == ["read Capabilities", "read Device ID", "read Session Metadata", "enable"])
        // The app holds a connection: the platform may watch Bluetooth now.
        #expect(platform.bluetoothInUseCount == 1)

        let uplink = platform.uplink("device-1")
        try link.send(.telemetry, Data([1, 2, 3]))
        try await eventually("the telemetry is published") { uplink.published.count == 2 }
        // Session metadata goes first, on the ingest topic.
        #expect(uplink.published.map(\.topic) == [SpotflowTopics.ingest, SpotflowTopics.ingest])
        #expect(uplink.published.map(\.payload) == [Data([0xA1, 0x01, 0x02]), Data([1, 2, 3])])
        try await eventually("diagnostics count it") { gateway.diagnosticsSnapshot().devices.first?.forwarded == 2 }
        let report = try #require(gateway.diagnosticsSnapshot().devices.first)
        #expect(report.deviceID == "device-1")
        #expect(report.peripheralID == link.peripheralID)
        #expect(report.cloudConnected)
    }

    @Test func reportedConfigurationGoesToItsOwnTopic() async throws {
        let gateway = gateway()
        defer { gateway.shutdown() }
        let link = FakeLink()
        try await ready(try gateway.attach(link))
        try link.send(.reportedConfiguration, Data([9]))
        let uplink = platform.uplink("device-1")
        try await eventually("published") { uplink.published.contains { $0.topic == SpotflowTopics.reportedConfiguration } }
    }

    @Test func offlineMessagesAreBufferedAndSentOnceOnline() async throws {
        platform.online.value = false
        let gateway = gateway()
        defer { gateway.shutdown() }
        let link = FakeLink()
        try await ready(try gateway.attach(link))
        for index in 0..<5 { try link.send(.telemetry, Data([UInt8(index)]), seq: index) }
        try await eventually("buffered") { gateway.diagnosticsSnapshot().devices.first?.pendingMessages == 6 }
        #expect(!platform.hasUplink("device-1") || platform.uplink("device-1").published.isEmpty)

        platform.online.value = true
        let uplink = platform.uplink("device-1")
        try await eventually("all published") { uplink.published.count == 6 }
        #expect(uplink.published.dropFirst().map { $0.payload[0] } == [0, 1, 2, 3, 4])
        try await eventually("nothing pending") { gateway.diagnosticsSnapshot().devices.first?.pendingMessages == 0 }
    }

    @Test func aBrokerThatDropsTheConnectionGetsTheMessagesAgain() async throws {
        let gateway = gateway()
        defer { gateway.shutdown() }
        let link = FakeLink()
        try await ready(try gateway.attach(link))
        let uplink = platform.uplink("device-1")
        try await eventually("metadata published") { uplink.published.count == 1 }
        uplink.holdAcks(true)
        try link.send(.telemetry, Data([1]))
        try await eventually("sent once") { uplink.published.count == 2 }
        uplink.dropConnection()
        uplink.holdAcks(false)
        await clock.advance(by: CloudLink.initialBackoffMilliseconds)
        // Reconnected: the session metadata in effect first, then the message again.
        try await eventually("sent again") { uplink.published.count == 4 }
        #expect(uplink.connects == 2)
        #expect(uplink.published.suffix(2).map(\.payload) == [Data([0xA1, 0x01, 0x02]), Data([1])])
    }

    @Test func detachingEndsTheAttachmentAndTurnsTheStreamOff() async throws {
        let gateway = gateway()
        defer { gateway.shutdown() }
        let link = FakeLink()
        let attachment = try gateway.attach(link)
        try await ready(attachment)
        attachment.detach()
        #expect(try await ended(attachment) == AttachmentEnd(.detached))
        #expect(link.calls.last == "disable")
        #expect(gateway.diagnosticsSnapshot().devices.isEmpty)
    }

    @Test func aLinkThatDropsEndsTheAttachmentDisconnected() async throws {
        let gateway = gateway()
        defer { gateway.shutdown() }
        let link = FakeLink()
        let attachment = try gateway.attach(link)
        try await ready(attachment)
        link.drop()
        #expect(try await ended(attachment) == AttachmentEnd(.disconnected))
        #expect(gateway.diagnosticsSnapshot().devices.count == 1) // kept, with how it ended
    }

    @Test func attachingTheSamePeripheralAgainReplacesTheAttachment() async throws {
        let gateway = gateway()
        defer { gateway.shutdown() }
        let id = UUID()
        let first = try gateway.attach(FakeLink(peripheralID: id))
        try await ready(first)
        let second = try gateway.attach(FakeLink(peripheralID: id))
        #expect(try await ended(first) == AttachmentEnd(.replaced))
        try await ready(second)
        #expect(gateway.diagnosticsSnapshot().devices.count == 1)
    }

    @Test func aSecondPeripheralWithTheSameDeviceIDIsRefused() async throws {
        let gateway = gateway()
        defer { gateway.shutdown() }
        let first = try gateway.attach(FakeLink())
        try await ready(first)
        let second = try gateway.attach(FakeLink())
        let end = try await ended(second)
        #expect(end.reason == .failed)
        #expect(end.error?.kind == .duplicateDevice)
        if case .ready = first.state {} else { Issue.record("the first attachment was affected") }
    }

    @Test func aRejectedKeyEndsTheAttachment() async throws {
        platform.configureUplink = { $0.failConnects(with: MqttAuthError(description: "Broker rejected the ingest key (BAD_USER_NAME_OR_PASSWORD)")) }
        let gateway = gateway()
        defer { gateway.shutdown() }
        let attachment = try gateway.attach(FakeLink())
        let end = try await ended(attachment)
        #expect(end.reason == .failed)
        #expect(end.error?.kind == .authRejected)
    }

    @Test func anUnreachableCloudIsReportedAndRetried() async throws {
        platform.configureUplink = { $0.failConnects(with: MqttConnectError(description: "MQTT connection failed")) }
        let gateway = gateway()
        defer { gateway.shutdown() }
        let attachment = try gateway.attach(FakeLink())
        try await ready(attachment)
        try await eventually("the error is reported") { gateway.diagnosticsSnapshot().devices.first?.cloudError?.kind == .cloudUnreachable }
        let uplink = platform.uplink("device-1")
        uplink.failConnects(with: nil)
        await clock.advance(by: CloudLink.initialBackoffMilliseconds)
        try await eventually("connected") { gateway.diagnosticsSnapshot().devices.first?.cloudConnected == true }
        #expect(gateway.diagnosticsSnapshot().devices.first?.cloudError == nil)
    }

    @Test func aDeviceThatAsksForPairingFailsWithPairingRequired() async throws {
        let gateway = gateway()
        defer { gateway.shutdown() }
        let link = FakeLink()
        link.failReads(of: GattProfile.deviceID, with: BleLinkError(message: "ATT error 15", attStatus: 15))
        let end = try await ended(try gateway.attach(link))
        #expect(end.error?.kind == .pairingRequired)
        #expect(end.error?.attStatus == 15)
    }

    @Test func aDeviceThatLostItsPairingFailsWithPairingRequired() async throws {
        let gateway = gateway()
        defer { gateway.shutdown() }
        let link = FakeLink()
        link.failReads(of: GattProfile.deviceID, with: BleLinkError(message: "removed", pairingLost: true))
        let end = try await ended(try gateway.attach(link))
        #expect(end.error?.kind == .pairingRequired)
        #expect(end.error?.message.contains("Settings") == true)
    }

    @Test func aReadThatTimesOutFailsTheAttachment() async throws {
        let gateway = gateway()
        defer { gateway.shutdown() }
        let link = FakeLink()
        link.hangReads(of: GattProfile.deviceID)
        defer { link.releaseHungCalls() }
        let attachment = try gateway.attach(link)
        try await eventually("the read is issued and timed") {
            link.calls.contains("read Device ID") && clock.sleepersUntil(LinkConnection.opTimeoutMilliseconds) == 1
        }
        await clock.advance(by: LinkConnection.opTimeoutMilliseconds)
        let end = try await ended(attachment)
        #expect(end.reason == .failed)
        #expect(end.error?.kind == .bluetooth)
    }

    @Test func desiredConfigurationWaitsForTheDevicesReportedConfiguration() async throws {
        let gateway = gateway()
        defer { gateway.shutdown() }
        let link = FakeLink()
        try await ready(try gateway.attach(link))
        let uplink = platform.uplink("device-1")
        uplink.sendDesiredConfiguration(Data([7, 7]))
        await settle()
        #expect(link.writes.isEmpty)
        try await eventually("counted as received") { gateway.diagnosticsSnapshot().devices.first?.cloudMessagesReceived == 1 }

        try link.send(.reportedConfiguration, Data([1]))
        try await eventually("written to the device") { !link.writes.isEmpty }
        #expect(link.writtenMessages() == [Message(type: .desiredConfiguration, payload: Data([7, 7]))])
    }

    @Test func theLastDesiredConfigurationIsWrittenAgainInTheNextSession() async throws {
        let gateway = gateway()
        defer { gateway.shutdown() }
        let id = UUID()
        let first = FakeLink(peripheralID: id)
        try await ready(try gateway.attach(first))
        platform.uplink("device-1").sendDesiredConfiguration(Data([5]))
        try first.send(.reportedConfiguration, Data([1]))
        try await eventually("written") { !first.writes.isEmpty }
        first.drop()

        // The device rebooted: the next session replays it, the cloud link being the same.
        let second = FakeLink(peripheralID: id)
        try await ready(try gateway.attach(second))
        try second.send(.reportedConfiguration, Data([1]))
        try await eventually("written again") { !second.writes.isEmpty }
        #expect(second.writtenMessages() == [Message(type: .desiredConfiguration, payload: Data([5]))])
    }

    @Test func turningBluetoothOffEndsEverySessionDisconnected() async throws {
        let gateway = gateway()
        defer { gateway.shutdown() }
        // As when the radio goes off and nothing says so: no link reports its disconnect, and every call in
        // flight or issued later hangs. One session is idle, the other is writing to its device.
        let idle = FakeLink()
        let writing = FakeLink(deviceID: "device-2")
        defer {
            idle.releaseHungCalls()
            writing.releaseHungCalls()
        }
        let first = try gateway.attach(idle)
        let second = try gateway.attach(writing)
        try await ready(first)
        try await ready(second)
        platform.uplink("device-2").sendDesiredConfiguration(Data([7]))
        writing.hangCalls()
        try writing.send(.reportedConfiguration, Data([1]))
        try await eventually("the write is in flight") { writing.calls.last == "write" }
        idle.hangCalls()

        platform.turnBluetoothOff()
        // Each session tries to turn its device's stream off, which never finishes: the cleanup gives up
        // after its timeout.
        try await eventually("both sessions wait for their stream to stop") {
            clock.sleepersUntil(LinkConnection.stopStreamingTimeoutMilliseconds) == 2
        }
        await clock.advance(by: LinkConnection.stopStreamingTimeoutMilliseconds)
        #expect(try await ended(first) == AttachmentEnd(.disconnected))
        #expect(try await ended(second) == AttachmentEnd(.disconnected))
        // The idle session's stop reached its link and hangs there; the other one's waits behind the write
        // rather than overtaking it.
        #expect(idle.calls.last == "disable")
        #expect(writing.calls.last == "write")
    }

    @Test func shuttingDownDetachesEverythingAndRefusesNewAttachments() async throws {
        let gateway = gateway()
        let attachment = try gateway.attach(FakeLink())
        try await ready(attachment)
        gateway.shutdown()
        #expect(try await ended(attachment) == AttachmentEnd(.detached))
        #expect(throws: GatewayError.shutDown) { try gateway.attach(FakeLink()) }
    }

    @Test func dataLeftOnFlashIsUploadedByTheNextGateway() async throws {
        platform.online.value = false
        let first = gateway()
        let link = FakeLink()
        let attachment = try first.attach(link)
        try await ready(attachment)
        try link.send(.telemetry, Data([42]))
        try await eventually("buffered") { first.diagnosticsSnapshot().devices.first?.pendingMessages == 2 }
        first.shutdown()
        _ = try await ended(attachment)
        try await eventually("written to flash") { first.diagnosticsSnapshot().bufferUsage.flashBytes > 0 }

        // A new gateway, online, with nothing attached.
        platform.online.value = true
        let second = gateway()
        defer { second.shutdown() }
        let uplink = platform.uplink("device-1")
        try await eventually("uploaded without the device") { uplink.published.map(\.payload).contains(Data([42])) }
    }

    @Test func goingToTheBackgroundWritesTheRamTierToFlash() async throws {
        platform.online.value = false
        let gateway = gateway()
        defer { gateway.shutdown() }
        let link = FakeLink()
        try await ready(try gateway.attach(link))
        try link.send(.telemetry, Data([1]))
        // The session metadata and the telemetry.
        try await eventually("buffered") { gateway.diagnosticsSnapshot().devices.first?.pendingMessages == 2 }
        platform.enterBackground()
        #expect(gateway.diagnosticsSnapshot().bufferUsage.ramBytes == 0)
        #expect(gateway.diagnosticsSnapshot().bufferUsage.flashBytes > 0)
    }

    @Test func deviceKeysAreReadAndUsedForTheDevicesUplink() async throws {
        let gateway = gateway(deviceKeys: true)
        defer { gateway.shutdown() }
        let link = FakeLink(ingestKey: "device-secret")
        try await ready(try gateway.attach(link))
        #expect(link.calls.contains("read Ingest Key"))
        try await eventually("published with the device's key") {
            platform.hasUplink("device-1", key: "device-secret") && !platform.uplink("device-1", key: "device-secret").published.isEmpty
        }
    }

    @Test func aMissingDeviceKeyFailsTheAttachment() async throws {
        let gateway = gateway(deviceKeys: true)
        defer { gateway.shutdown() }
        let end = try await ended(try gateway.attach(FakeLink()))
        #expect(end.error?.kind == .deviceIngestKey)
    }

    @Test func aMalformedDeviceKeyFailsTheAttachment() async throws {
        let gateway = gateway(deviceKeys: true)
        defer { gateway.shutdown() }
        let end = try await ended(try gateway.attach(FakeLink(ingestKey: "has a space")))
        #expect(end.error?.kind == .deviceIngestKey)
        #expect(end.error?.message.contains("malformed") == true)
    }

    @Test func otaCommandsAndArtifactsAreRelayedForDevicesThatTakeThem() async throws {
        let downloader = FakeDownloader()
        let artifact = randomBytes(300, seed: 11)
        downloader.serve("https://example.com/fw.bin", artifact)
        let platform = FakePlatform(downloader: downloader)
        var options = GatewayOptions()
        options.storageDirectory = directory
        let gateway = SpotflowGateway(options: options, platform: platform, clock: clock, deviceKeyQueueID: nil)
        defer { gateway.shutdown() }

        let link = FakeLink(capabilities: [1, 1, 1])
        try await ready(try gateway.attach(link))
        #expect(gateway.diagnosticsSnapshot().devices.first?.otaEnabled == true)
        let uplink = platform.uplink("device-1")
        try await eventually("subscribed to OTA commands") { uplink.otaSubscribeCount == 1 }

        // A command is written with NEEDS_ACK, and acknowledged to the uplink once the device acknowledges it.
        uplink.sendOtaCommand(Data([0xC0, 0x01]))
        try await eventually("the command is written") { !link.writes.isEmpty }
        let command = link.writes[0][0]
        #expect(command[0] == MessageType.otaC2D.rawValue)
        await settle()
        #expect(uplink.otaCommandAcknowledgements == 0)
        link.notify(Data([MessageType.ack.rawValue, MessageType.otaC2D.rawValue, command[2]]))
        try await eventually("the command is acknowledged") { uplink.otaCommandAcknowledgements == 1 }

        // The device opens the artifact and reads a block.
        let url = Array("https://example.com/fw.bin".utf8)
        let secret = Array("s3cr3t".utf8)
        let open = Data([ArtifactProtocol.opOpen, 1, 0, 0, 0, 1, 0, 0, 0, UInt8(url.count), 0, UInt8(secret.count)] + url + secret)
        try link.send(.artifactRequest, open, seq: 0)
        try await eventually("the OPEN is answered") {
            link.writtenMessages().contains { $0.type == .artifactResponse && $0.payload.first == 0x81 }
        }
        let opened = try #require(link.writtenMessages().last { $0.payload.first == 0x81 })
        #expect(opened.payload[9] == ArtifactProtocol.Status.ok.rawValue)
        #expect(Array(opened.payload[10..<14]) == [44, 1, 0, 0]) // 300 bytes

        let read = Data([ArtifactProtocol.opRead, 1, 0, 0, 0, 2, 0, 0, 0, 100, 0, 0, 0, 50, 0])
        try link.send(.artifactRequest, read, seq: 1)
        try await eventually("the READ is answered") {
            link.writtenMessages().contains { $0.type == .artifactResponse && $0.payload.first == 0x82 }
        }
        let block = try #require(link.writtenMessages().last { $0.payload.first == 0x82 })
        #expect(block.payload.suffix(50) == artifact[100..<150])
        #expect(gateway.diagnosticsSnapshot().devices.first?.activeFirmwareTransfer == FirmwareTransfer(sizeBytes: 300, lastReadEndOffsetBytes: 150))

        // Results go to their topic.
        try link.send(.otaD2C, Data([0xD0]), seq: 0)
        try await eventually("the result is published") { uplink.published.contains { $0.topic == SpotflowTopics.otaResults } }
    }
}
