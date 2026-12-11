import Foundation
import SQLite3

/// The flash tier of the store-and-forward buffer: one crash-safe SQLite database holding a FIFO of
/// pending MQTT publishes for every device, so buffered data survives the app being killed or the phone
/// rebooting during a network outage.
///
/// Rows are keyed by queue and an externally assigned, per-queue monotonic sequence number (supplied by
/// `StoreAndForwardBuffer`), so an item keeps its identity whether it lives in RAM or here. The total size
/// across all queues is bounded by `maxBytes`: when an append exceeds it, the oldest messages of the queue
/// holding the most bytes are evicted first. The last remaining message is never evicted, so a single
/// message larger than `maxBytes` is kept rather than dropped.
///
/// Sizes count each payload plus `rowOverheadBytes`, an estimate of what a row costs beyond its payload.
///
/// Writes and removals are batched into one transaction per call. Byte and row counts are tracked per
/// queue in memory. The database is opened on first use, never by the initializer. If it cannot be opened
/// (e.g. storage is full or failing, or the app was launched in the background before the phone's first
/// unlock), the store reports itself unavailable, holds nothing and refuses writes: the gateway then
/// buffers in RAM only. A later use tries to open it again, at most every `retryMinMilliseconds` at first
/// and backing off to `retryMaxMilliseconds`.
///
/// All operations are serialized by one recursive lock. Within a process the gateway shares one instance
/// per directory (`acquire`), so its counters always match the database.
final class MessageStore: @unchecked Sendable {
    /// A pending publish, identified within its queue by its sequence number.
    struct Entry: Sendable {
        let seq: Int64
        let topic: String
        let payload: Data
    }

    static let category = "SpotflowBuffer"
    static let databaseName = "spotflow_buffer.db"
    private static let schemaVersion: Int32 = 2
    private static let suppliedPrefix = "gateway:"
    private static let devicePrefix = "device:"
    private static let createQueue =
        "CREATE TABLE IF NOT EXISTS q (device TEXT NOT NULL, seq INTEGER NOT NULL, topic TEXT NOT NULL, "
            + "payload BLOB NOT NULL, len INTEGER NOT NULL, PRIMARY KEY (device, seq))"

    /// What a row is counted as beyond its payload: the row header, its topic, and the queue ID and
    /// sequence number stored twice (in the row and in the primary-key index).
    static let rowOverheadBytes: Int64 = 96

    /// How long after a failed open the database is tried again, doubling with every failure up to the max.
    static let retryMinMilliseconds: Int64 = 30_000
    static let retryMaxMilliseconds: Int64 = 5 * 60_000

    static func suppliedKeyQueue(_ deviceID: String) -> String { suppliedPrefix + deviceID }

    static func suppliedKeyDeviceID(_ queueID: String) -> String? {
        queueID.hasPrefix(suppliedPrefix) ? String(queueID.dropFirst(suppliedPrefix.count)) : nil
    }

    static func deviceKeyQueue(_ fingerprint: String) -> String { devicePrefix + fingerprint }

    private let directory: URL
    private let rowOverheadBytes: Int64
    private let clock: any GatewayClock
    private let lock = Lock(recursive: true)

    private var limit: Int64
    private var db: OpaquePointer?
    private var closed = false
    /// When the last attempt to open the database failed, if it did, and how long to wait from then.
    private var failedAt: Int64?
    private var retryDelay = MessageStore.retryMinMilliseconds

    /// False while the database is unusable; the gateway then buffers in RAM only.
    let available = StateCell(true)

    /// Counts the times data on flash was left for a running gateway to upload: handed over by a gateway
    /// that was shut down (see `handedOver`), or found once the database could be opened after failing to
    /// (left by an earlier run). A gateway that is still running watches it to pick that data up.
    let handoffs = StateCell(0)

    private var nextSeqByQueue: [String: Int64] = [:]
    private var bytesByQueue: [String: Int64] = [:]
    private var rowsByQueue: [String: Int64] = [:]
    private let totals = Locked<(bytes: Int64, rows: Int64)>((0, 0))

    init(
        directory: URL,
        maxBytes: Int64,
        rowOverheadBytes: Int64 = MessageStore.rowOverheadBytes,
        clock: any GatewayClock = SystemClock()
    ) {
        self.directory = directory
        limit = maxBytes
        self.rowOverheadBytes = rowOverheadBytes
        self.clock = clock
    }

    /// Max total bytes across all queues.
    var maxBytes: Int64 {
        get { lock.withLock { limit } }
        set { lock.withLock { limit = newValue } }
    }

    /// What storing a payload of [payloadSize] bytes counts as against `maxBytes`.
    func costOf(_ payloadSize: Int) -> Int64 { Int64(payloadSize) + rowOverheadBytes }

    /// Bytes stored for all queues, as far as known: this never opens the database (it backs a status
    /// display that may be read on the main thread).
    var bytes: Int64 { totals.current.bytes }

    /// Opens the database if it isn't yet. Does disk I/O: call from a background thread.
    func open() {
        lock.withLock { _ = database() }
    }

    /// Bytes stored for [queueID].
    func bytes(_ queueID: String) -> Int64 {
        lock.withLock {
            _ = database()
            return bytesByQueue[queueID] ?? 0
        }
    }

    /// Messages stored for [queueID].
    func count(_ queueID: String) -> Int64 {
        lock.withLock {
            _ = database()
            return rowsByQueue[queueID] ?? 0
        }
    }

    /// Queues with data stored, e.g. left behind when the app was killed during an outage.
    func storedQueueIDs() -> [String] {
        lock.withLock {
            _ = database()
            return rowsByQueue.filter { $0.value > 0 }.map(\.key)
        }
    }

    /// Hands out the next sequence number for a message of [queueID], after anything stored or handed
    /// out before. Allocating here, in the one store the process shares, keeps numbers unique even while
    /// a restarted gateway runs next to the previous one still flushing its RAM to flash.
    func nextSeq(_ queueID: String) -> Int64 {
        lock.withLock {
            let next = nextSeqByQueue[queueID] ?? (maxSeq(queueID) + 1)
            nextSeqByQueue[queueID] = next + 1
            return next
        }
    }

    /// The highest sequence number stored for [queueID] (0 if none).
    func maxSeq(_ queueID: String) -> Int64 {
        lock.withLock {
            guard let db = database() else { return 0 }
            return (try? queryInt(db, "SELECT COALESCE(MAX(seq), 0) FROM q WHERE device = ?", [.text(queueID)])) ?? 0
        }
    }

    /// Appends [entries] for [queueID] in one transaction, then evicts as needed to stay within `maxBytes`.
    /// Returns the queues that lost messages to eviction (possibly including [queueID]), or nil, with none
    /// of the entries stored, if the write failed (e.g. storage is full).
    func enqueueAll(_ queueID: String, _ entries: [Entry]) -> Set<String>? {
        lock.withLock {
            if entries.isEmpty { return [] }
            guard let db = database() else { return nil }
            var addedBytes: Int64 = 0
            var addedRows: Int64 = 0
            do {
                try transaction(db) {
                    // IGNORE: a duplicate (already stored) is not an error and must not be counted.
                    for entry in entries {
                        guard try insert(db, queueID, entry) else { continue }
                        addedBytes += costOf(entry.payload.count)
                        addedRows += 1
                    }
                }
            } catch {
                Log.w(Self.category, "failed to persist \(entries.count) message(s) for \(queueID): \(describe(error))")
                return nil
            }
            adjust(queueID, bytes: addedBytes, rows: addedRows)
            return evictOverflow(db)
        }
    }

    /// The oldest messages stored for [queueID], in order, without removing them: up to [maxRows],
    /// stopping early once their payloads exceed [maxPayloadBytes] (but always at least one, if any).
    func peekBatch(_ queueID: String, maxRows: Int, maxPayloadBytes: Int64) -> [Entry] {
        lock.withLock {
            guard let db = database() else { return [] }
            var batch: [Entry] = []
            var payloadBytes: Int64 = 0
            do {
                try query(db, "SELECT seq, topic, payload FROM q WHERE device = ? ORDER BY seq ASC LIMIT ?",
                          [.text(queueID), .int(Int64(maxRows))]) { row in
                    let entry = Entry(seq: row.int(0), topic: row.text(1), payload: row.blob(2))
                    if !batch.isEmpty && payloadBytes + Int64(entry.payload.count) > maxPayloadBytes { return false }
                    batch.append(entry)
                    payloadBytes += Int64(entry.payload.count)
                    return true
                }
            } catch {
                Log.w(Self.category, "failed to read messages of \(queueID): \(describe(error))")
                return []
            }
            // Self-heal: the table is the source of truth, so no rows means empty counters.
            if batch.isEmpty { resetCount(queueID) }
            return batch
        }
    }

    /// Removes one message of [queueID] by sequence number (no-op if it is not stored).
    func remove(_ queueID: String, seq: Int64) {
        removeAll(queueID, seqs: [seq])
    }

    /// Removes messages of [queueID] by sequence number, in one transaction (those not stored are skipped).
    func removeAll(_ queueID: String, seqs: [Int64]) {
        lock.withLock {
            if seqs.isEmpty { return }
            guard let db = database() else { return }
            do {
                try transaction(db) {
                    for seq in seqs { _ = try delete(db, queueID, seq) }
                }
            } catch {
                Log.w(Self.category, "failed to remove \(seqs.count) message(s) of \(queueID): \(describe(error))")
                resync(db) // the counters were adjusted for deletes that have been rolled back
            }
        }
    }

    /// Called when a gateway that has been shut down finished handing a device's data over to this
    /// store. Nothing of that gateway will upload it any more; see `handoffs`.
    func handedOver() {
        handoffs.update { $0 += 1 }
    }

    func close() {
        lock.withLock {
            if let db { sqlite3_close_v2(db) }
            db = nil
            closed = true // for good: behaves like an unavailable store from here on
        }
    }

    // MARK: - Database

    /// The database, opened on first use. Must hold the lock. Returns nil if it cannot be used: the store
    /// then behaves as empty and refuses writes, and a call after the retry delay tries to open it again.
    /// Never called by what reads only the counters (`bytes`), which may run where disk I/O is not allowed.
    private func database() -> OpaquePointer? {
        if db != nil || closed { return db }
        let now = clock.nowMilliseconds
        if let failedAt, now - failedAt < retryDelay { return nil }
        var opened: OpaquePointer?
        do {
            try prepareDirectory()
            let path = directory.appendingPathComponent(Self.databaseName).path
            let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
            guard sqlite3_open_v2(path, &opened, flags, nil) == SQLITE_OK, let handle = opened else {
                throw SQLiteError(opened.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open the database")
            }
            // One sequential append per commit instead of a rollback journal's extra writes and syncs.
            try exec(handle, "PRAGMA journal_mode=WAL")
            try exec(handle, Self.createQueue)
            let version = try queryInt(handle, "PRAGMA user_version", [])
            if version < Int64(Self.schemaVersion) { try exec(handle, "PRAGMA user_version = \(Self.schemaVersion)") }
            // Every queue numbered so far was numbered without the database, as if it were empty: from 1.
            if !nextSeqByQueue.isEmpty { try renumber(handle, below: 1, Array(nextSeqByQueue.keys)) }
            resync(handle)
            db = handle
        } catch {
            retryDelay = failedAt == nil ? Self.retryMinMilliseconds : min(retryDelay * 2, Self.retryMaxMilliseconds)
            failedAt = now
            Log.w(Self.category, "flash buffer unavailable, buffering in RAM only; trying again in \(retryDelay / 1000) s: \(describe(error))")
            if let opened { sqlite3_close_v2(opened) }
            bytesByQueue.removeAll()
            rowsByQueue.removeAll()
            totals.set((0, 0))
            available.value = false
            return nil
        }
        if failedAt != nil {
            Log.i(Self.category, "flash buffer available again")
            failedAt = nil
            available.value = true
            // What an earlier run left here was not found when the gateway started: have it picked up now.
            handoffs.update { $0 += 1 }
        }
        return db
    }

    /// Moves the messages stored for [queueIDs] below [first], keeping their order, unless they are below
    /// it already. For queues numbered from [first] on while the database could not be opened: what an
    /// earlier run left of them is older, so it has to stay ahead, and no number may be used twice.
    private func renumber(_ db: OpaquePointer, below first: Int64, _ queueIDs: [String]) throws {
        try transaction(db) {
            for queueID in queueIDs {
                var lowest: Int64 = 0
                var highest: Int64 = 0
                var rows: Int64 = 0
                try query(db, "SELECT MIN(seq), MAX(seq), COUNT(*) FROM q WHERE device = ?", [.text(queueID)]) { row in
                    lowest = row.int(0)
                    highest = row.int(1)
                    rows = row.int(2)
                    return false
                }
                guard rows > 0, highest >= first else { continue }
                // Below the lowest stored too, so that no row takes a number another one still has.
                let shift = highest - min(first, lowest) + 1
                try execute(db, "UPDATE q SET seq = seq - ? WHERE device = ?", [.int(shift), .text(queueID)])
                Log.i(Self.category, "renumbered \(rows) stored message(s) of \(queueID) ahead of newer ones")
            }
        }
    }

    /// Creates the directory, kept out of backups and readable while the phone is locked (after its first
    /// unlock), so a gateway running in the background can still write to it.
    private func prepareDirectory() throws {
        var attributes: [FileAttributeKey: Any] = [:]
        #if os(iOS)
        attributes[.protectionKey] = FileProtectionType.completeUntilFirstUserAuthentication
        #endif
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: attributes)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var url = directory
        try? url.setResourceValues(values)
    }

    private func insert(_ db: OpaquePointer, _ queueID: String, _ entry: Entry) throws -> Bool {
        try execute(db, "INSERT OR IGNORE INTO q (device, seq, topic, payload, len) VALUES (?, ?, ?, ?, ?)",
                    [.text(queueID), .int(entry.seq), .text(entry.topic), .blob(entry.payload), .int(Int64(entry.payload.count))])
        return sqlite3_changes(db) > 0
    }

    /// Deletes one row and updates the counters; returns whether it existed.
    private func delete(_ db: OpaquePointer, _ queueID: String, _ seq: Int64) throws -> Bool {
        var length: Int64?
        try query(db, "SELECT len FROM q WHERE device = ? AND seq = ?", [.text(queueID), .int(seq)]) { row in
            length = row.int(0)
            return false
        }
        guard let length else { return false }
        try execute(db, "DELETE FROM q WHERE device = ? AND seq = ?", [.text(queueID), .int(seq)])
        guard sqlite3_changes(db) > 0 else { return false }
        adjust(queueID, bytes: -(length + rowOverheadBytes), rows: -1)
        return true
    }

    /// Evicts the oldest messages of the largest queue until the total fits; returns who lost data.
    private func evictOverflow(_ db: OpaquePointer) -> Set<String> {
        guard totals.current.bytes > limit, totals.current.rows > 1 else { return [] }
        var evicted: [String: Int] = [:]
        do {
            try transaction(db) {
                while totals.current.bytes > limit && totals.current.rows > 1 {
                    guard let victim = bytesByQueue.max(by: { $0.value < $1.value })?.key else { break }
                    let oldest = try queryInt(db, "SELECT MIN(seq) FROM q WHERE device = ?", [.text(victim)])
                    if try !delete(db, victim, oldest) {
                        resetCount(victim) // the counters said it had data, the table says otherwise
                        continue
                    }
                    evicted[victim, default: 0] += 1
                }
            }
        } catch {
            Log.w(Self.category, "eviction failed: \(describe(error))")
            resync(db)
        }
        if !evicted.isEmpty {
            Log.w(Self.category, "buffer full (\(limit) bytes); evicted oldest messages: \(evicted)")
        }
        return Set(evicted.keys)
    }

    private func adjust(_ queueID: String, bytes: Int64, rows: Int64) {
        let newRows = (rowsByQueue[queueID] ?? 0) + rows
        if newRows <= 0 {
            resetCount(queueID)
            return
        }
        rowsByQueue[queueID] = newRows
        bytesByQueue[queueID] = max(0, (bytesByQueue[queueID] ?? 0) + bytes)
        totals.withLock { $0 = (max(0, $0.bytes + bytes), max(0, $0.rows + rows)) }
    }

    private func resetCount(_ queueID: String) {
        let bytes = bytesByQueue.removeValue(forKey: queueID) ?? 0
        let rows = rowsByQueue.removeValue(forKey: queueID) ?? 0
        totals.withLock { $0 = (max(0, $0.bytes - bytes), max(0, $0.rows - rows)) }
    }

    /// Recomputes the in-memory counters from the table (the source of truth). If the table cannot be
    /// read, the counters stay as they are: zeroed, they would hide data that is still on flash.
    private func resync(_ db: OpaquePointer) {
        var bytes: [String: Int64] = [:]
        var rows: [String: Int64] = [:]
        do {
            try query(db, "SELECT device, SUM(len), COUNT(*) FROM q GROUP BY device", []) { row in
                let count = row.int(2)
                bytes[row.text(0)] = row.int(1) + count * rowOverheadBytes
                rows[row.text(0)] = count
                return true
            }
        } catch {
            Log.w(Self.category, "cannot recount the flash buffer: \(describe(error))")
            return
        }
        bytesByQueue = bytes
        rowsByQueue = rows
        totals.set((bytes.values.reduce(0, +), rows.values.reduce(0, +)))
    }

    // MARK: - SQLite helpers

    private enum Value {
        case text(String)
        case int(Int64)
        case blob(Data)
    }

    private struct Row {
        let statement: OpaquePointer

        func int(_ column: Int32) -> Int64 { sqlite3_column_int64(statement, column) }

        func text(_ column: Int32) -> String {
            guard let text = sqlite3_column_text(statement, column) else { return "" }
            return String(cString: text)
        }

        func blob(_ column: Int32) -> Data {
            let count = Int(sqlite3_column_bytes(statement, column))
            guard count > 0, let bytes = sqlite3_column_blob(statement, column) else { return Data() }
            return Data(bytes: bytes, count: count)
        }
    }

    private struct SQLiteError: Error, CustomStringConvertible {
        let description: String

        init(_ description: String) {
            self.description = description
        }
    }

    /// SQLITE_TRANSIENT: SQLite copies bound values.
    private static var transient: sqlite3_destructor_type { unsafeBitCast(-1, to: sqlite3_destructor_type.self) }

    private func prepare(_ db: OpaquePointer, _ sql: String, _ values: [Value]) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw SQLiteError(String(cString: sqlite3_errmsg(db)))
        }
        for (index, value) in values.enumerated() {
            let position = Int32(index + 1)
            let result: Int32
            switch value {
            case let .text(text):
                result = sqlite3_bind_text(statement, position, text, -1, Self.transient)
            case let .int(int):
                result = sqlite3_bind_int64(statement, position, int)
            case let .blob(data) where data.isEmpty:
                // An empty blob, not NULL: the column is NOT NULL.
                result = sqlite3_bind_zeroblob(statement, position, 0)
            case let .blob(data):
                result = data.withUnsafeBytes { buffer in
                    sqlite3_bind_blob(statement, position, buffer.baseAddress, Int32(buffer.count), Self.transient)
                }
            }
            guard result == SQLITE_OK else {
                sqlite3_finalize(statement)
                throw SQLiteError(String(cString: sqlite3_errmsg(db)))
            }
        }
        return statement
    }

    private func execute(_ db: OpaquePointer, _ sql: String, _ values: [Value]) throws {
        let statement = try prepare(db, sql, values)
        defer { sqlite3_finalize(statement) }
        let result = sqlite3_step(statement)
        guard result == SQLITE_DONE || result == SQLITE_ROW else { throw SQLiteError(String(cString: sqlite3_errmsg(db))) }
    }

    /// Runs [sql] and calls [row] for each result row until it returns false.
    private func query(_ db: OpaquePointer, _ sql: String, _ values: [Value], _ row: (Row) throws -> Bool) throws {
        let statement = try prepare(db, sql, values)
        defer { sqlite3_finalize(statement) }
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return }
            guard result == SQLITE_ROW else { throw SQLiteError(String(cString: sqlite3_errmsg(db))) }
            if try !row(Row(statement: statement)) { return }
        }
    }

    private func queryInt(_ db: OpaquePointer, _ sql: String, _ values: [Value]) throws -> Int64 {
        var value: Int64 = 0
        try query(db, sql, values) { row in
            value = row.int(0)
            return false
        }
        return value
    }

    private func exec(_ db: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw SQLiteError(String(cString: sqlite3_errmsg(db))) }
    }

    private func transaction(_ db: OpaquePointer, _ body: () throws -> Void) throws {
        try exec(db, "BEGIN IMMEDIATE")
        do {
            try body()
            try exec(db, "COMMIT")
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    // MARK: - Sharing

    private static let shared = Locked<[URL: (store: MessageStore, users: Int)]>([:])

    /// The process-wide store for [directory], kept while any gateway uses it: a restarted gateway can
    /// overlap with the previous one still flushing its buffers. [maxBytes] replaces the limit of earlier
    /// users, unless it is 0 (a gateway with no flash tier never writes here, and must not make a previous
    /// one evict everything). Does no disk I/O. Balance with `release`.
    static func acquire(directory: URL, maxBytes: Int64) -> MessageStore {
        shared.withLock { stores in
            let key = directory.standardizedFileURL
            let entry = stores[key] ?? (MessageStore(directory: directory, maxBytes: maxBytes), 0)
            if maxBytes > 0 { entry.store.maxBytes = maxBytes }
            stores[key] = (entry.store, entry.users + 1)
            return entry.store
        }
    }

    static func release(_ store: MessageStore) {
        let last = shared.withLock { stores -> Bool in
            let key = store.directory.standardizedFileURL
            guard let entry = stores[key], entry.store === store else { return false }
            if entry.users > 1 {
                stores[key] = (store, entry.users - 1)
                return false
            }
            stores.removeValue(forKey: key)
            return true
        }
        if last { store.close() }
    }
}
