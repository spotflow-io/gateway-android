import CryptoKit
import Foundation
import Testing
@testable import SpotflowBleGateway

@Suite struct MessageStoreTests {
    private func entry(_ seq: Int64, _ size: Int = 10) -> MessageStore.Entry {
        MessageStore.Entry(seq: seq, topic: "ingest-cbor", payload: Data(repeating: UInt8(seq & 0xFF), count: size))
    }

    @Test func storesInOrderAndRemovesBySequenceNumber() {
        let store = MessageStore(directory: temporaryDirectory(), maxBytes: 1 << 20)
        #expect(store.enqueueAll("a", [entry(1), entry(2), entry(3)]) == [])
        #expect(store.peekBatch("a", maxRows: 10, maxPayloadBytes: .max).map(\.seq) == [1, 2, 3])
        #expect(store.count("a") == 3)
        #expect(store.bytes("a") == 3 * (10 + MessageStore.rowOverheadBytes))
        store.removeAll("a", seqs: [1, 3])
        #expect(store.peekBatch("a", maxRows: 10, maxPayloadBytes: .max).map(\.seq) == [2])
        #expect(store.count("a") == 1)
        store.close()
    }

    @Test func aBatchStopsAtItsPayloadLimitButHoldsAtLeastOne() {
        let store = MessageStore(directory: temporaryDirectory(), maxBytes: 1 << 20)
        _ = store.enqueueAll("a", [entry(1, 100), entry(2, 100), entry(3, 100)])
        #expect(store.peekBatch("a", maxRows: 10, maxPayloadBytes: 250).map(\.seq) == [1, 2])
        #expect(store.peekBatch("a", maxRows: 10, maxPayloadBytes: 10).map(\.seq) == [1])
        store.close()
    }

    @Test func duplicatesAreNotCountedTwice() {
        let store = MessageStore(directory: temporaryDirectory(), maxBytes: 1 << 20)
        _ = store.enqueueAll("a", [entry(1)])
        _ = store.enqueueAll("a", [entry(1)])
        #expect(store.count("a") == 1)
        store.close()
    }

    @Test func theQueueHoldingTheMostLosesItsOldestFirst() {
        let cost = 100 + MessageStore.rowOverheadBytes
        let store = MessageStore(directory: temporaryDirectory(), maxBytes: 5 * cost)
        _ = store.enqueueAll("quiet", [entry(1, 100)])
        _ = store.enqueueAll("flood", [entry(1, 100), entry(2, 100), entry(3, 100), entry(4, 100)])
        let evicted = store.enqueueAll("flood", [entry(5, 100)])
        #expect(evicted == ["flood"])
        #expect(store.peekBatch("flood", maxRows: 10, maxPayloadBytes: .max).map(\.seq) == [2, 3, 4, 5])
        #expect(store.count("quiet") == 1)
        store.close()
    }

    @Test func theLastMessageIsKeptEvenWhenLargerThanTheLimit() {
        let store = MessageStore(directory: temporaryDirectory(), maxBytes: 10)
        #expect(store.enqueueAll("a", [entry(1, 1000)]) == [])
        #expect(store.count("a") == 1)
        store.close()
    }

    @Test func dataSurvivesAReopen() {
        let directory = temporaryDirectory()
        let first = MessageStore(directory: directory, maxBytes: 1 << 20)
        _ = first.enqueueAll(MessageStore.suppliedKeyQueue("device-1"), [entry(7)])
        first.close()

        let second = MessageStore(directory: directory, maxBytes: 1 << 20)
        #expect(second.storedQueueIDs() == ["gateway:device-1"])
        #expect(second.nextSeq("gateway:device-1") == 8)
        #expect(MessageStore.suppliedKeyDeviceID(second.storedQueueIDs()[0]) == "device-1")
        second.close()
    }

    @Test func anUnusableDirectoryLeavesTheStoreUnavailable() throws {
        let file = temporaryDirectory().appendingPathComponent("not-a-directory")
        try Data([1]).write(to: file)
        let store = MessageStore(directory: file, maxBytes: 1 << 20)
        #expect(store.enqueueAll("a", [entry(1)]) == nil)
        #expect(!store.available.value)
        #expect(store.count("a") == 0)
    }

    /// E.g. an app launched in the background before the phone's first unlock: flash becomes usable later.
    @Test func anUnusableDirectoryIsTriedAgainLater() async throws {
        let directory = temporaryDirectory().appendingPathComponent("buffer")
        try Data([1]).write(to: directory)
        let clock = ManualClock()
        let store = MessageStore(directory: directory, maxBytes: 1 << 20, clock: clock)
        #expect(store.enqueueAll("a", [entry(1)]) == nil)
        #expect(!store.available.value)
        try FileManager.default.removeItem(at: directory)
        #expect(store.enqueueAll("a", [entry(1)]) == nil) // not before the retry delay
        await clock.advance(by: MessageStore.retryMinMilliseconds)
        #expect(store.enqueueAll("a", [entry(1)]) == [])
        #expect(store.available.value)
        #expect(store.count("a") == 1)
        store.close()
    }

    @Test func theRetryDelayGrowsWhileTheDirectoryStaysUnusable() async throws {
        let directory = temporaryDirectory().appendingPathComponent("buffer")
        try Data([1]).write(to: directory)
        let clock = ManualClock()
        let store = MessageStore(directory: directory, maxBytes: 1 << 20, clock: clock)
        #expect(store.count("a") == 0) // fails
        await clock.advance(by: MessageStore.retryMinMilliseconds)
        #expect(store.count("a") == 0) // fails again: the next try waits twice as long
        try FileManager.default.removeItem(at: directory)
        await clock.advance(by: MessageStore.retryMinMilliseconds)
        #expect(store.enqueueAll("a", [entry(1)]) == nil)
        await clock.advance(by: MessageStore.retryMinMilliseconds)
        #expect(store.enqueueAll("a", [entry(1)]) == [])
        store.close()
    }

    /// Messages numbered while the database could not be opened start from 1, as for an empty queue. What
    /// an earlier run stored for the queue is older: it stays ahead, and keeps its own numbers apart.
    @Test func whatAnEarlierRunStoredStaysAheadOfWhatWasNumberedWithoutTheDatabase() async throws {
        let parent = temporaryDirectory()
        let directory = parent.appendingPathComponent("buffer")
        let earlier = MessageStore(directory: directory, maxBytes: 1 << 20)
        #expect(earlier.enqueueAll("a", [entry(1), entry(2)]) == [])
        earlier.close()
        let away = parent.appendingPathComponent("away")
        try FileManager.default.moveItem(at: directory, to: away)
        try Data([1]).write(to: directory)

        let clock = ManualClock()
        let store = MessageStore(directory: directory, maxBytes: 1 << 20, clock: clock)
        #expect(store.storedQueueIDs() == [])
        let seq = store.nextSeq("a")
        #expect(seq == 1)
        try FileManager.default.removeItem(at: directory)
        try FileManager.default.moveItem(at: away, to: directory)
        await clock.advance(by: MessageStore.retryMinMilliseconds)

        #expect(store.enqueueAll("a", [MessageStore.Entry(seq: seq, topic: "ingest-cbor", payload: Data([9]))]) == [])
        #expect(store.available.value)
        #expect(store.handoffs.value == 1) // for a running gateway to pick up what the earlier run left
        let stored = store.peekBatch("a", maxRows: 10, maxPayloadBytes: .max)
        #expect(stored.map(\.payload) == [Data(repeating: 1, count: 10), Data(repeating: 2, count: 10), Data([9])])
        #expect(stored.last?.seq == seq)
        #expect(store.nextSeq("a") == seq + 1)
        store.close()
    }
}

@Suite struct StoreAndForwardBufferTests {
    private func pool(ram: Int64, flash: Int64, directory: URL = temporaryDirectory()) -> (BufferPool, MessageStore) {
        let store = MessageStore(directory: directory, maxBytes: flash)
        return (BufferPool(store: store, ramMaxBytes: ram, flashMaxBytes: flash), store)
    }

    @Test func messagesFlowThroughRamWithoutTouchingFlash() throws {
        let (pool, store) = pool(ram: 1 << 20, flash: 1 << 20)
        let buffer = try pool.open("a")
        for index in 0..<5 { buffer.enqueue(topic: "t", payload: Data([UInt8(index)])) }
        let items = buffer.peek(maxItems: 10)
        #expect(items.map { $0.payload[0] } == [0, 1, 2, 3, 4])
        for item in items { buffer.remove(item) }
        #expect(buffer.isEmpty)
        #expect(store.count("a") == 0)
        #expect(pool.ramBytes == 0)
    }

    @Test func overTheRamBudgetTheOldestSpillToFlashAndStayInOrder() throws {
        let (pool, store) = pool(ram: 1000, flash: 1 << 20)
        let buffer = try pool.open("a")
        for index in 0..<20 { buffer.enqueue(topic: "t", payload: Data(repeating: UInt8(index), count: 100)) }
        #expect(store.count("a") > 0)
        #expect(pool.ramBytes <= 1000)
        var order: [UInt8] = []
        while let item = buffer.peek().first {
            order.append(item.payload[0])
            buffer.remove(item)
        }
        #expect(order == Array(0..<20))
    }

    @Test func ramOnlyDropsTheOldestOfTheLargest() throws {
        let (pool, _) = pool(ram: 500, flash: 0)
        let quiet = try pool.open("quiet")
        let flood = try pool.open("flood")
        quiet.enqueue(topic: "t", payload: Data(count: 50))
        for _ in 0..<10 { flood.enqueue(topic: "t", payload: Data(count: 100)) }
        #expect(quiet.count == 1)
        #expect(pool.ramBytes <= 500)
    }

    @Test func flushedDataIsDeliveredByTheNextPool() throws {
        let directory = temporaryDirectory()
        let (first, firstStore) = pool(ram: 1 << 20, flash: 1 << 20, directory: directory)
        let buffer = try first.open("a")
        buffer.enqueue(topic: "t", payload: Data([1]))
        buffer.enqueue(topic: "t", payload: Data([2]))
        buffer.flushToDisk()
        buffer.close()
        firstStore.close()

        let (second, _) = pool(ram: 1 << 20, flash: 1 << 20, directory: directory)
        let reopened = try second.open("a")
        #expect(reopened.peek(maxItems: 10).map { $0.payload[0] } == [1, 2])
    }

    @Test func closingAfterShutdownHandsTheDataOver() throws {
        let (pool, store) = pool(ram: 1 << 20, flash: 1 << 20)
        let buffer = try pool.open("a")
        pool.shutdown()
        buffer.close()
        #expect(store.handoffs.value == 1)
        #expect(throws: IllegalStateError.self) { try pool.open("b") }
    }
}

@Suite struct DeviceKeyQueueIdsTests {
    private func ids(_ endpoint: CloudEndpoint = CloudEndpoint(host: "mqtt.example.com"), installation: UInt8 = 1) -> DeviceKeyQueueIds {
        DeviceKeyQueueIds(endpoint: endpoint) { SymmetricKey(data: Data(repeating: installation, count: 32)) }
    }

    @Test func theQueueBindsEndpointDeviceKeyAndInstallation() throws {
        let key = "example-key-not-for-storage"
        let original = try ids().queueID(deviceID: "device", ingestKey: key)
        #expect(original == (try ids().queueID(deviceID: "device", ingestKey: key)))
        #expect(!original.contains(key))
        #expect(MessageStore.suppliedKeyDeviceID(original) == nil)
        let alternatives = try [
            ids(CloudEndpoint(host: "mqtt.example.net")).queueID(deviceID: "device", ingestKey: key),
            ids(CloudEndpoint(host: "mqtt.example.com", port: 443)).queueID(deviceID: "device", ingestKey: key),
            ids().queueID(deviceID: "other-device", ingestKey: key),
            ids().queueID(deviceID: "device", ingestKey: "rotated-key"),
            ids(installation: 2).queueID(deviceID: "device", ingestKey: key),
        ]
        #expect(Set(alternatives + [original]).count == 6)
    }

    /// The same MAC input as the Android gateway: four length-prefixed (u32 big-endian) UTF-8 fields.
    @Test func theMacInputMatchesTheAndroidGateway() throws {
        var expected = HMAC<SHA256>(key: SymmetricKey(data: Data(repeating: 1, count: 32)))
        for part in ["mqtt.example.com", "8883", "device", "key"] {
            expected.update(data: [0, 0, 0, UInt8(part.utf8.count)] + Array(part.utf8))
        }
        let hex = expected.finalize().map { String(format: "%02x", $0) }.joined()
        #expect(try ids().queueID(deviceID: "device", ingestKey: "key") == "device:" + hex)
    }
}
