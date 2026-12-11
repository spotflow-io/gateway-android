import Foundation

/// A GATT operation the core asks the JS driver to perform.
enum LinkOp: String, Sendable {
    case read = "read"
    case write = "writeWithoutResponse"
    case enableNotifications = "enableNotifications"
    case disableNotifications = "disableNotifications"
}

/// One request sent to JS. [frames] is empty except for ``LinkOp/write``.
struct LinkRequest: Sendable {
    let linkID: Int
    let requestID: Int
    let op: LinkOp
    let ref: GattRef
    let frames: [Data]
}

/// Runs jobs one at a time, in the order they were enqueued. Enqueueing doesn't wait, so callers keep
/// their order without suspending first.
final class JobQueue: @unchecked Sendable {
    private let lock = Lock()
    private var jobs: [@Sendable () async -> Void] = []
    private var running = false

    func enqueue(_ job: @escaping @Sendable () async -> Void) {
        let start = lock.withLock { () -> Bool in
            jobs.append(job)
            if running { return false }
            running = true
            return true
        }
        if start { Task { await self.drain() } }
    }

    private func drain() async {
        while true {
            let job = lock.withLock { () -> (@Sendable () async -> Void)? in
                if jobs.isEmpty {
                    running = false
                    return nil
                }
                return jobs.removeFirst()
            }
            guard let job else { return }
            await job()
        }
    }
}

/// The ``BleLink``s whose GATT operations a JS driver performs. One hub serves one React context; when the
/// context goes away, ``invalidate()`` drops every link.
///
/// Calls for the same peripheral — from any link, including the links of a replaced attachment — go to
/// JS one at a time, in the order the core issues them. A call stays at the head of the queue until JS
/// settles it or the link drops, also after the core has stopped waiting for it, so an abandoned
/// operation is never overtaken. Each link and request has its own ID, so a late result cannot settle
/// anything else.
final class JsLinkHub: @unchecked Sendable {
    /// The queue of each peripheral. Shared by every hub of the process, so two React contexts cannot
    /// interleave their operations on one peripheral.
    private static let queues = Locked<[String: JobQueue]>([:])

    /// Hands a request to JS. Must not block.
    private let send: @Sendable (LinkRequest) -> Void
    private let links = Locked<[Int: JsLink]>([:])
    private let nextLinkID = Locked(0)

    init(send: @escaping @Sendable (LinkRequest) -> Void) {
        self.send = send
    }

    func open(peripheralID: String, maxWritePayloadBytes: Int) -> JsLink {
        let queue = Self.queues.withLock { queues in
            let key = peripheralID.uppercased()
            if let queue = queues[key] { return queue }
            let queue = JobQueue()
            queues[key] = queue
            return queue
        }
        let id = nextLinkID.withLock { id in
            id += 1
            return id
        }
        let link = JsLink(id: id, jsPeripheralID: peripheralID, maxWritePayloadBytes: maxWritePayloadBytes, queue: queue, send: send)
        links.withLock { $0[id] = link }
        return link
    }

    func link(_ linkID: Int) -> JsLink? {
        links.withLock { $0[linkID] }
    }

    func resolve(_ linkID: Int, _ requestID: Int, value: Data) {
        link(linkID)?.settle(requestID, .success(value))
    }

    func reject(_ linkID: Int, _ requestID: Int, message: String, gattStatus: Int?, pairingLost: Bool) {
        link(linkID)?.settle(requestID, .failure(BleLinkError(message: message, attStatus: gattStatus, pairingLost: pairingLost)))
    }

    func notification(_ linkID: Int, seq: Int, value: Data) {
        link(linkID)?.onNotification(seq: seq, value: value)
    }

    func notificationError(_ linkID: Int, message: String, gattStatus: Int?, pairingLost: Bool) {
        link(linkID)?.onNotificationError(BleLinkError(message: message, attStatus: gattStatus, pairingLost: pairingLost))
    }

    func setMaxWritePayloadBytes(_ linkID: Int, _ bytes: Int) {
        link(linkID)?.setMaxWritePayloadBytes(bytes)
    }

    /// The host's link dropped: the core is told first, then every pending call fails.
    func disconnected(_ linkID: Int) {
        links.withLock { $0.removeValue(forKey: linkID) }?.disconnect()
    }

    /// The React context is gone, and with it every JS driver: all links drop.
    func invalidate() {
        let all = links.withLock { links in
            defer { links.removeAll() }
            return Array(links.values)
        }
        for link in all { link.disconnect() }
    }
}

/// A link a JS driver serves, for the peripheral JS identifies by its CoreBluetooth identifier.
final class JsLink: BleLink, @unchecked Sendable {
    let id: Int
    /// The link's `peripheralId` in JS: the identifier, upper case, as `UUID.uuidString` spells it.
    let jsPeripheralID: String
    /// The identifier [jsPeripheralID] spells, or nil if it spells none or spells it otherwise (e.g. in
    /// lower case): attaching such a link fails. Android likewise refuses a lower-case Bluetooth address,
    /// so a peripheral has one ID in JS, which diagnostics report as well.
    let validPeripheralID: UUID?
    var peripheralID: UUID { validPeripheralID ?? Self.noPeripheral }

    private static let noPeripheral = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!

    private let queue: JobQueue
    private let send: @Sendable (LinkRequest) -> Void
    private let down = Deferred<Void>()
    private let lock = Lock()
    private var maxWrite: Int
    private var pending: [Int: Deferred<Data>] = [:]
    private var nextRequestID = 0
    /// Receives TX Stream values between an enable and the matching disable.
    private var listener: (any NotificationListener)?
    /// JS numbers the values of a link from 0; a gap or reordering ends the attachment.
    private var expectedSeq = 0

    init(id: Int, jsPeripheralID: String, maxWritePayloadBytes: Int, queue: JobQueue, send: @escaping @Sendable (LinkRequest) -> Void) {
        self.id = id
        self.jsPeripheralID = jsPeripheralID
        let parsed = UUID(uuidString: jsPeripheralID)
        self.validPeripheralID = parsed?.uuidString == jsPeripheralID ? parsed : nil
        self.maxWrite = maxWritePayloadBytes
        self.queue = queue
        self.send = send
    }

    var maxWritePayloadBytes: Int { lock.withLock { maxWrite } }

    func setMaxWritePayloadBytes(_ bytes: Int) {
        lock.withLock { maxWrite = bytes }
    }

    func awaitDisconnect() async {
        await down.join()
    }

    func read(_ ref: GattRef) async throws -> Data {
        try await call(.read, ref)
    }

    func writeWithoutResponse(_ ref: GattRef, frames: [Data]) async throws {
        _ = try await call(.write, ref, frames: frames)
    }

    func enableNotifications(_ ref: GattRef, listener: any NotificationListener) async throws {
        _ = try await call(.enableNotifications, ref, listener: listener)
    }

    func disableNotifications(_ ref: GattRef) async throws {
        _ = try await call(.disableNotifications, ref)
    }

    private func call(_ op: LinkOp, _ ref: GattRef, frames: [Data] = [], listener: (any NotificationListener)? = nil) async throws -> Data {
        let result = Deferred<Data>()
        // Joins the peripheral's queue right here, so calls keep the order they were issued in. The job
        // keeps its place if the caller stops waiting.
        queue.enqueue { [self] in
            defer { result.fail(BleLinkError(message: "device disconnected")) }
            guard !down.isCompleted else { return }
            let requestID = lock.withLock { () -> Int in
                nextRequestID += 1
                pending[nextRequestID] = result
                // Registered before the CCCD write is issued, so no early value is missed.
                if op == .enableNotifications { self.listener = listener }
                return nextRequestID
            }
            send(LinkRequest(linkID: id, requestID: requestID, op: op, ref: ref, frames: frames))
            _ = try? await firstCompleted(result, down)
            // A failed call counts as cancelled.
            let succeeded = if case .success? = result.outcome { true } else { false }
            lock.withLock {
                pending[requestID] = nil
                if op == .disableNotifications || (op == .enableNotifications && !succeeded) { self.listener = nil }
            }
        }
        return try await result.value()
    }

    func settle(_ requestID: Int, _ outcome: Result<Data, any Error>) {
        lock.withLock { pending[requestID] }?.resolve(outcome)
    }

    func onNotification(seq: Int, value: Data) {
        let (gap, listener) = lock.withLock { () -> (Bool, (any NotificationListener)?) in
            let gap = seq != expectedSeq
            expectedSeq = seq + 1
            return (gap, self.listener)
        }
        guard let listener else { return }
        if gap {
            listener.onError(BleLinkError(message: "TX Stream notifications were lost or reordered on their way from JS"))
        } else {
            listener.onValue(value)
        }
    }

    func onNotificationError(_ error: BleLinkError) {
        lock.withLock { listener }?.onError(error)
    }

    func disconnect() {
        down.complete(())
        let waiting = lock.withLock { () -> [Deferred<Data>] in
            listener = nil
            defer { pending.removeAll() }
            return Array(pending.values)
        }
        for call in waiting { call.fail(BleLinkError(message: "device disconnected")) }
    }
}
