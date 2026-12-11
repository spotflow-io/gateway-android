import Foundation

/// The gateway-wide store-and-forward budget: every device's `StoreAndForwardBuffer` draws on one RAM
/// budget and one flash budget (the store's limit), so the gateway's footprint is bounded no matter how
/// many devices it relays.
///
/// While the uplinks keep up, messages flow through RAM only and are never written to flash. Only once RAM
/// across all devices exceeds `ramMaxBytes` (the network has been unavailable long enough to build a
/// backlog) does the pool spill the oldest messages of the device holding the most RAM to flash, down to
/// half of `ramMaxBytes` in one transaction. When flash is full too, the store evicts the oldest messages
/// of the device holding the most flash. Whoever holds the most gives up its oldest data first.
///
/// With no flash budget the pool is RAM-only: when RAM is full the oldest message of the device holding
/// the most RAM is dropped. The store is still read, so data left on flash by an earlier run is delivered.
/// The same happens, whatever the budget, while the store is unusable.
///
/// All buffers share this pool's `lock`. `release` runs once, after `shutdown()`, when the last buffer
/// has closed.
final class BufferPool: @unchecked Sendable {
    /// What a message in RAM is counted as beyond its payload: an estimate that keeps the limit honest for
    /// tiny messages.
    static let itemOverheadBytes: Int64 = 64

    let lock = Lock(recursive: true)
    let itemOverheadBytes: Int64
    let spillToFlash: Bool

    private let store: MessageStore
    private let ramMaxBytes: Int64
    private let flashMaxBytes: Int64
    private let release: @Sendable () -> Void
    private var buffers: [ObjectIdentifier: StoreAndForwardBuffer] = [:]
    private var bufferOrder: [ObjectIdentifier] = []
    private let ramUsed = Locked<Int64>(0)
    private var shutDown = false
    private var released = false

    init(
        store: MessageStore,
        ramMaxBytes: Int64,
        flashMaxBytes: Int64,
        itemOverheadBytes: Int64 = BufferPool.itemOverheadBytes,
        release: @escaping @Sendable () -> Void = {}
    ) {
        self.store = store
        self.ramMaxBytes = ramMaxBytes
        self.flashMaxBytes = flashMaxBytes
        self.itemOverheadBytes = itemOverheadBytes
        self.release = release
        spillToFlash = flashMaxBytes > 0
    }

    /// Bytes held in RAM across all devices.
    var ramBytes: Int64 { ramUsed.current }

    /// Reads in-memory counters without taking the locks held during database work. Never opens the store,
    /// nor tries again to open one that failed: `flashAvailable` turns true on the next use that does.
    func usageSnapshot() -> BufferUsage {
        BufferUsage(
            ramBytes: ramUsed.current,
            ramMaxBytes: ramMaxBytes,
            flashBytes: store.bytes,
            flashMaxBytes: flashMaxBytes,
            flashAvailable: store.available.value
        )
    }

    /// See `MessageStore.handoffs`.
    var handoffs: StateCell<Int> { store.handoffs }

    /// Queues with data in flash, e.g. left behind when the app was killed during an outage. Opens the
    /// store if it isn't yet, so call it from a background task.
    func storedQueueIDs() -> [String] { store.storedQueueIDs() }

    /// Opens a buffer for [queueID]; it first delivers anything the queue already has stored.
    func open(_ queueID: String) throws -> StoreAndForwardBuffer {
        try lock.withLock {
            guard !released else { throw IllegalStateError("buffer pool is closed") }
            let buffer = StoreAndForwardBuffer(pool: self, store: store, queueID: queueID)
            let id = ObjectIdentifier(buffer)
            buffers[id] = buffer
            bufferOrder.append(id)
            return buffer
        }
    }

    /// No new buffers will be opened; `release` runs once the open ones have closed.
    func shutdown() {
        lock.withLock {
            shutDown = true
            releaseIfIdle()
        }
    }

    /// Must hold `lock`.
    func ramChanged(_ delta: Int64) {
        ramUsed.withLock { $0 += delta }
    }

    /// Brings RAM back within budget after `ramMaxBytes` was exceeded. Must hold `lock`. Returns the
    /// buffers whose contents changed (spilled, dropped or evicted), so their owners can be told.
    func enforceRamBudget() -> [StoreAndForwardBuffer] {
        guard ramUsed.current > ramMaxBytes else { return [] }
        var changed: [ObjectIdentifier: StoreAndForwardBuffer] = [:]
        if spillToFlash {
            let target = ramMaxBytes / 2
            while ramUsed.current > target {
                guard let victim = largestInRam() else { break }
                changed[ObjectIdentifier(victim)] = victim
                guard let evicted = victim.spillOldest(ramUsed.current - target) else {
                    // Storage is failing (e.g. full): keep RAM bounded by dropping the oldest instead.
                    dropUntilWithin(ramMaxBytes, &changed)
                    break
                }
                for buffer in flashEvicted(evicted) { changed[ObjectIdentifier(buffer)] = buffer }
            }
        } else {
            dropUntilWithin(ramMaxBytes, &changed)
        }
        return Array(changed.values)
    }

    /// Must hold `lock`. Tells the buffers of [queueIDs] (queues that lost data to flash eviction) and
    /// returns them.
    @discardableResult
    func flashEvicted(_ queueIDs: Set<String>) -> [StoreAndForwardBuffer] {
        guard !queueIDs.isEmpty else { return [] }
        let affected = orderedBuffers.filter { queueIDs.contains($0.queueID) }
        for buffer in affected { buffer.onFlashEvicted() }
        return affected
    }

    /// Must hold `lock`.
    func closed(_ buffer: StoreAndForwardBuffer) {
        let id = ObjectIdentifier(buffer)
        buffers.removeValue(forKey: id)
        bufferOrder.removeAll { $0 == id }
        // After a shutdown nothing here uploads what this buffer just left on flash: let a gateway that is
        // running (a restarted one overlaps with this one) know there is data to pick up.
        if shutDown { store.handedOver() }
        releaseIfIdle()
    }

    private var orderedBuffers: [StoreAndForwardBuffer] {
        bufferOrder.compactMap { buffers[$0] }
    }

    private func dropUntilWithin(_ limit: Int64, _ changed: inout [ObjectIdentifier: StoreAndForwardBuffer]) {
        // Keep the newest message overall, so one larger than the whole budget is still delivered.
        while ramUsed.current > limit && orderedBuffers.reduce(0, { $0 + $1.ramCount }) > 1 {
            guard let victim = largestInRam() else { break }
            victim.dropOldestRam()
            changed[ObjectIdentifier(victim)] = victim
        }
    }

    private func largestInRam() -> StoreAndForwardBuffer? {
        orderedBuffers.filter { $0.ramCount > 0 }.max { $0.ramTierBytes < $1.ramTierBytes }
    }

    private func releaseIfIdle() {
        if shutDown && buffers.isEmpty && !released {
            released = true
            release()
        }
    }
}

/// One device's store-and-forward buffer: a RAM queue in front of the device's part of the shared flash
/// store, within the budgets of its pool (see `BufferPool`).
///
/// Every item gets a monotonic, per-queue sequence number (from the store) that follows it across tiers,
/// so FIFO order is preserved (the flash tier always holds strictly lower sequence numbers than RAM and is
/// drained first) and a published item can be removed exactly, even if it was spilled to flash
/// mid-publish. Data still in RAM is lost if the process is killed, unless it was flushed first.
///
/// Single producer (`enqueue`) and single consumer (`peek` then `remove`). `peek` does not take anything
/// out, so a failed publish needs no bookkeeping and there is neither reordering nor duplication.
///
/// Flash is read and cleared in batches: the oldest rows are staged (read into memory with one query) and
/// deleted in one transaction once all of them have been published.
final class StoreAndForwardBuffer: @unchecked Sendable {
    /// A buffered message and its sequence number.
    struct Item: Sendable {
        let seq: Int64
        let topic: String
        let payload: Data
    }

    static let category = "SpotflowBuffer"

    /// How much of flash is read ahead, and so deleted, at a time.
    private static let stageRows = 64
    private static let stagePayloadBytes: Int64 = 256 * 1024

    /// How far into RAM `remove` looks for an item; far more than is ever handed out at once.
    private static let ramSearchDepth = 256

    let queueID: String

    private let pool: BufferPool
    private let store: MessageStore
    private var ram: [Item] = []
    /// The oldest flash rows not yet published, read ahead in one query.
    private var staged: [Item] = []
    /// Staged rows that have been published; deleted together once the staged batch is through.
    private var published: [Int64] = []
    private var publishedBytes: Int64 = 0
    private var isClosed = false
    private var externalChange: (@Sendable () -> Void)?

    /// Must hold the pool lock.
    private(set) var ramTierBytes: Int64 = 0

    init(pool: BufferPool, store: MessageStore, queueID: String) {
        self.pool = pool
        self.store = store
        self.queueID = queueID
    }

    /// Called (outside the pool lock) when the pool changed this buffer's contents on behalf of another
    /// device (spilled to flash or evicted), so its owner can refresh what it reports.
    var onExternalChange: (@Sendable () -> Void)? {
        get { pool.lock.withLock { externalChange } }
        set { pool.lock.withLock { externalChange = newValue } }
    }

    /// Must hold the pool lock.
    var ramCount: Int { ram.count }

    /// Bytes of this queue held in RAM.
    var ramBytes: Int64 { pool.lock.withLock { ramTierBytes } }

    /// Bytes of this queue held in flash.
    var diskBytes: Int64 { pool.lock.withLock { flashBytes() } }

    /// Messages of this queue waiting to be uploaded, across both tiers.
    var count: Int64 { pool.lock.withLock { Int64(ram.count) + flashRows() } }

    /// Whether nothing of this queue is buffered.
    var isEmpty: Bool { pool.lock.withLock { ram.isEmpty && flashRows() == 0 } }

    /// Appends a message to RAM; the pool then spills or drops as needed to stay within its budget.
    /// Returns the message's sequence number, or nil if the buffer is closed (the message is dropped).
    @discardableResult
    func enqueue(topic: String, payload: Data) -> Int64? {
        let result = pool.lock.withLock { () -> (Int64, [StoreAndForwardBuffer])? in
            if isClosed {
                // Its owner is gone (the cloud link was closed): nothing would ever upload this.
                Log.w(Self.category, "dropping a message for \(queueID) that arrived after its buffer was closed")
                return nil
            }
            let item = Item(seq: store.nextSeq(queueID), topic: topic, payload: payload)
            ram.append(item)
            ramTierBytes += cost(item)
            pool.ramChanged(cost(item))
            return (item.seq, pool.enforceRamBudget())
        }
        guard let result else { return nil }
        notify(result.1)
        return result.0
    }

    /// The oldest items to publish, in order, without taking them out: up to [maxItems], stopping early
    /// once their payloads exceed [maxPayloadBytes] (but always at least one, if any). Finalize each with
    /// `remove` once it is published; a failed publish needs no action.
    ///
    /// Flash comes first, for FIFO: RAM only follows once nothing is left in flash beyond what is
    /// returned. The flash check uses in-memory counters, so the common empty-flash path never queries
    /// SQLite.
    func peek(maxItems: Int = 1, maxPayloadBytes: Int64 = .max) -> [Item] {
        pool.lock.withLock {
            if staged.isEmpty && flashRows() > 0 { stageFromFlash() }
            var items: [Item] = []
            var payloadBytes: Int64 = 0
            func take(_ item: Item) -> Bool {
                if items.count >= maxItems { return false }
                if !items.isEmpty && payloadBytes + Int64(item.payload.count) > maxPayloadBytes { return false }
                items.append(item)
                payloadBytes += Int64(item.payload.count)
                return true
            }
            for item in staged where !take(item) { return items }
            // Older messages are still in flash, unstaged.
            if flashRows() > Int64(staged.count) { return items }
            for item in ram where !take(item) { return items }
            return items
        }
    }

    /// Removes a published (or intentionally dropped) item, from whichever tier holds it.
    func remove(_ item: Item) {
        pool.lock.withLock {
            if let index = staged.firstIndex(where: { $0.seq == item.seq }) {
                staged.remove(at: index)
                published.append(item.seq)
                publishedBytes += store.costOf(item.payload.count)
                if staged.isEmpty { commitPublished() }
            } else if let index = ram.prefix(Self.ramSearchDepth).firstIndex(where: { $0.seq == item.seq }) {
                // Only the head of RAM is ever handed out, so the item is near the front if there at all.
                let removed = ram.remove(at: index)
                ramTierBytes -= cost(removed)
                pool.ramChanged(-cost(removed))
            } else {
                store.remove(queueID, seq: item.seq) // the item was spilled (possibly mid-publish) or evicted
            }
        }
    }

    /// Moves all in-memory items to flash, so unsent data survives a process restart. Only writes when
    /// RAM is not empty; a no-op when the pool is RAM-only.
    func flushToDisk() {
        let changed = pool.lock.withLock { () -> [StoreAndForwardBuffer] in
            commitPublished()
            guard !ram.isEmpty, pool.spillToFlash, let evicted = spillOldest(.max) else { return [] }
            return pool.flashEvicted(evicted).filter { $0 !== self }
        }
        notify(changed)
    }

    /// Leaves the pool. Anything still in RAM is discarded, so call `flushToDisk()` first to keep it.
    func close() {
        pool.lock.withLock {
            if isClosed { return }
            isClosed = true
            commitPublished()
            staged.removeAll()
            pool.ramChanged(-ramTierBytes)
            ram.removeAll()
            ramTierBytes = 0
            externalChange = nil
            pool.closed(self)
        }
    }

    /// Moves the oldest RAM items, at least [bytes] worth (or all), to flash in one transaction. Must hold
    /// the pool lock. Returns the queues that lost data to flash eviction, or nil if the write failed.
    func spillOldest(_ bytes: Int64) -> Set<String>? {
        var batch: [Item] = []
        var batchBytes: Int64 = 0
        for item in ram {
            if batchBytes >= bytes && !batch.isEmpty { break }
            batch.append(item)
            batchBytes += cost(item)
        }
        let entries = batch.map { MessageStore.Entry(seq: $0.seq, topic: $0.topic, payload: $0.payload) }
        guard let evicted = store.enqueueAll(queueID, entries) else { return nil }
        ram.removeFirst(batch.count)
        ramTierBytes -= batchBytes
        pool.ramChanged(-batchBytes)
        return evicted
    }

    /// Must hold the pool lock.
    func dropOldestRam() {
        let dropped = ram.removeFirst()
        ramTierBytes -= cost(dropped)
        pool.ramChanged(-cost(dropped))
        Log.w(Self.category, "buffer full; dropped the oldest message of \(queueID) (\(dropped.payload.count) bytes)")
    }

    /// Must hold the pool lock. The store evicted some of this queue's oldest rows, which are the staged
    /// ones. Forget the read-ahead so the next `peek` starts from what flash holds now; an evicted item
    /// that is being published at this moment still completes (`remove` finds nothing left to delete).
    func onFlashEvicted() {
        commitPublished()
        staged.removeAll()
    }

    private func stageFromFlash() {
        staged.append(contentsOf: store.peekBatch(queueID, maxRows: Self.stageRows, maxPayloadBytes: Self.stagePayloadBytes)
            .map { Item(seq: $0.seq, topic: $0.topic, payload: $0.payload) })
    }

    /// Deletes the published part of the staged batch from flash, in one transaction.
    private func commitPublished() {
        guard !published.isEmpty else { return }
        store.removeAll(queueID, seqs: published)
        published.removeAll()
        publishedBytes = 0
    }

    /// Rows of this queue in flash that still have to be published.
    private func flashRows() -> Int64 { max(0, store.count(queueID) - Int64(published.count)) }

    private func flashBytes() -> Int64 { max(0, store.bytes(queueID) - publishedBytes) }

    private func cost(_ item: Item) -> Int64 { Int64(item.payload.count) + pool.itemOverheadBytes }

    private func notify(_ changed: [StoreAndForwardBuffer]) {
        for buffer in changed where buffer !== self { buffer.onExternalChange?() }
    }
}
