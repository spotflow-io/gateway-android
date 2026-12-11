import Foundation
import Testing
@testable import SpotflowBleGateway

@Suite struct LinkConnectionTests {
    private func prepared(_ link: FakeLink = FakeLink(), clock: ManualClock = ManualClock()) async -> (LinkConnection, FakeLink, ManualClock) {
        let connection = LinkConnection(link: link, clock: clock)
        await connection.prepare()
        return (connection, link, clock)
    }

    @Test func readsThenStreamsThenTurnsTheStreamOffOnClose() async throws {
        let (connection, link, _) = await prepared()
        #expect(try await connection.readCapabilities() == DeviceCapabilities(major: 1, minor: 1, features: 0))
        #expect(try await connection.readDeviceID() == "device-1")
        try await connection.startStreaming()
        #expect(connection.state.value == .streaming)
        await connection.close()
        #expect(link.calls == ["read Capabilities", "read Device ID", "enable", "disable"])
        #expect(connection.state.value == .idle)
    }

    @Test func notificationsAreReassembledIntoMessages() async throws {
        let (connection, link, _) = await prepared()
        try await connection.startStreaming()
        let payload = randomBytes(100, seed: 3)
        try link.send(.telemetry, payload)
        var iterator = connection.incoming.makeAsyncIterator()
        #expect(await iterator.next() == Message(type: .telemetry, payload: payload))
    }

    @Test func messagesAreFramedAtTheLinksFrameSize() async throws {
        let link = FakeLink()
        link.maxWritePayloadBytes = 50
        let (connection, _, _) = await prepared(link)
        try await connection.sendDesiredConfiguration(randomBytes(200, seed: 1))
        #expect(link.writes.count == 1)
        #expect(link.writes[0].allSatisfy { $0.count <= 50 })
        #expect(link.writtenMessages() == [Message(type: .desiredConfiguration, payload: randomBytes(200, seed: 1))])
    }

    @Test func anOtaCommandReturnsOnceTheDeviceAcknowledgesIt() async throws {
        let (connection, link, _) = await prepared()
        try await connection.startStreaming()
        let sent = Task { try await connection.sendOtaCommand(Data([1, 2, 3])) }
        try await eventually("the command is written") { link.writes.count == 1 }
        let seq = link.writes[0][0][2]
        #expect(link.writes[0][0][1] & FrameCodec.flagNeedsAck != 0)
        link.notify(Data([MessageType.ack.rawValue, MessageType.otaC2D.rawValue, seq]))
        try await sent.value
    }

    @Test func aNackRetransmitsTheSameMessageAfterABackoff() async throws {
        let (connection, link, clock) = await prepared()
        try await connection.startStreaming()
        let sent = Task { try await connection.sendOtaCommand(Data([1, 2, 3])) }
        try await eventually("the command is written") { link.writes.count == 1 }
        let seq = link.writes[0][0][2]
        link.notify(Data([MessageType.nack.rawValue, MessageType.otaC2D.rawValue, seq]))
        await settle()
        #expect(link.writes.count == 1)
        await clock.advance(by: 1_000)
        try await eventually("the command is written again") { link.writes.count == 2 }
        #expect(link.writes[1] == link.writes[0])
        link.notify(Data([MessageType.ack.rawValue, MessageType.otaC2D.rawValue, seq]))
        try await sent.value
    }

    @Test func silenceRetransmitsAfterTheAckTimeout() async throws {
        let (connection, link, clock) = await prepared()
        try await connection.startStreaming()
        let sent = Task { try await connection.sendOtaCommand(Data([4])) }
        try await eventually("the command is written") { link.writes.count == 1 }
        await clock.advance(by: LinkConnection.ackTimeoutMilliseconds + 1_000)
        try await eventually("the command is written again") { link.writes.count == 2 }
        sent.cancel()
    }

    @Test func aCallThatTimesOutFailsTheConnection() async throws {
        let link = FakeLink()
        link.hangReads(of: GattProfile.deviceID)
        defer { link.releaseHungCalls() }
        let (connection, _, clock) = await prepared(link)
        let read = Task { try await connection.readDeviceID() }
        try await eventually("the read is issued and timed") {
            link.calls.contains("read Device ID") && clock.sleepersUntil(LinkConnection.opTimeoutMilliseconds) == 1
        }
        await clock.advance(by: LinkConnection.opTimeoutMilliseconds)
        await #expect(throws: IOError.self) { try await read.value }
        #expect(connection.state.value == .failed)
        #expect(connection.failure is IOError)
    }

    @Test func aLinkThatDropsEndsThePendingCallAndTheConnection() async throws {
        let link = FakeLink()
        link.hangReads(of: GattProfile.deviceID)
        defer { link.releaseHungCalls() }
        let (connection, _, _) = await prepared(link)
        let read = Task { try await connection.readDeviceID() }
        try await eventually("the read is issued") { link.calls.contains("read Device ID") }
        link.drop()
        await #expect(throws: IllegalStateError.self) { try await read.value }
        try await eventually("the connection is idle") { connection.state.value == .idle && connection.linkLost }
    }

    @Test func callsReachTheLinkInTheOrderTheyWereIssued() async throws {
        let link = FakeLink()
        link.hangReads(of: GattProfile.deviceID)
        defer { link.releaseHungCalls() }
        // The test's own line, to see who waits in it.
        let line = AsyncMutex()
        let connection = LinkConnection(link: link, clock: ManualClock(), calls: line)
        await connection.prepare()
        // A read nobody waits for any more keeps its place at the head of the line.
        let read = Task { try await connection.readDeviceID() }
        try await eventually("the read reaches the link") { link.calls == ["read Device ID"] }
        read.cancel()
        _ = await read.result
        // The stream is turned on and, at once, off again, as when a session ends just as it starts.
        let streaming = Task { try await connection.startStreaming() }
        try await eventually("the enable is issued") { line.waiterCount == 1 }
        streaming.cancel()
        let closing = Task { await connection.close() }
        try await eventually("the disable is issued") { line.waiterCount == 2 }
        link.releaseHungCalls()
        await closing.value
        #expect(link.calls == ["read Device ID", "enable", "disable"])
        #expect(!link.isNotifying)
    }

    @Test func anAttStatusAskingForPairingIsExplained() async throws {
        let link = FakeLink()
        link.failReads(of: GattProfile.deviceID, with: BleLinkError(message: "ATT error 15", attStatus: 15))
        let (connection, _, _) = await prepared(link)
        do {
            _ = try await connection.readDeviceID()
            Issue.record("the read succeeded")
        } catch let error as BleLinkError {
            #expect(error.attStatus == 15)
            #expect(error.message.contains("pair"))
        }
    }

    @Test func aLostPairingIsReportedAsSuch() async throws {
        let link = FakeLink()
        link.failReads(of: GattProfile.deviceID, with: BleLinkError(message: "removed", pairingLost: true))
        let (connection, _, _) = await prepared(link)
        await #expect(throws: PairingLostError.self) { try await connection.readDeviceID() }
    }
}

@Suite struct ConcurrencyTests {
    @Test func aDeferredWakesEveryWaiter() async throws {
        let deferred = Deferred<Int>()
        async let first = deferred.value()
        async let second = deferred.value()
        await settle()
        deferred.complete(7)
        #expect(try await first == 7)
        #expect(try await second == 7)
        #expect(!deferred.complete(8))
    }

    @Test func aCancelledWaiterLeavesTheDeferredAlone() async throws {
        let deferred = Deferred<Int>()
        let waiter = Task { try await deferred.value() }
        await settle()
        waiter.cancel()
        await #expect(throws: CancellationError.self) { try await waiter.value }
        deferred.complete(1)
        #expect(try await deferred.value() == 1)
    }

    @Test func withTimeoutReturnsNilWhenTimeRunsOut() async throws {
        let clock = ManualClock()
        let waiting = Task { try await withTimeout(milliseconds: 100, clock: clock) { try await awaitCancellation() } }
        await clock.advance(by: 100)
        #expect(try await waiting.value == nil)
    }

    @Test func aStateCellWakesThoseWaitingForAMatch() async throws {
        let cell = StateCell(0)
        let waiter = Task { try await cell.first { $0 >= 2 } }
        // Waiting before the values change, so that it is woken rather than finding a match at once.
        try await eventually("the waiter waits") { cell.waiterCount == 1 }
        cell.value = 1
        #expect(cell.waiterCount == 1)
        cell.value = 3
        #expect(try await waiter.value == 3)
    }

    @Test func theMutexGrantsInOrder() async throws {
        let mutex = AsyncMutex()
        let order = Locked<[Int]>([])
        try await mutex.acquire()
        // Each waiter queues before the next one starts: tasks themselves start in no particular order.
        var tasks: [Task<Void, any Error>] = []
        for index in 0..<3 {
            tasks.append(Task { try await mutex.withLock { order.withLock { $0.append(index) } } })
            try await eventually("waiter \(index) queues") { mutex.waiterCount == index + 1 }
        }
        mutex.release()
        for task in tasks { try await task.value }
        #expect(order.current == [0, 1, 2])
    }

    @Test func theMutexRunsJobsInTheOrderTheyWereEnqueued() async throws {
        let mutex = AsyncMutex()
        let order = Locked<[Int]>([])
        let done = Deferred<Void>()
        // Each takes its place when enqueued, before its task starts.
        for index in 0..<20 {
            mutex.enqueue {
                order.withLock { $0.append(index) }
                if index == 19 { done.complete(()) }
            }
        }
        try await done.value()
        #expect(order.current == Array(0..<20))
    }
}
