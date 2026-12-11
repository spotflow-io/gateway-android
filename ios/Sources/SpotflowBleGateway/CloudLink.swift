import Foundation

/// The cloud side of one device: its store-and-forward buffer, its uplink, and the drain loop that
/// publishes the buffer to MQTT while owning the connect/reconnect lifecycle.
///
/// It is deliberately separate from the BLE session: when the device disconnects, the link keeps
/// uploading whatever is still buffered (see `CloudLinkRegistry`), and when the device comes back the same
/// link, still connected, is handed to the new session. Buffered data therefore reaches the cloud
/// whenever the phone is online, not only while that particular device happens to be connected.
final class CloudLink: @unchecked Sendable {
    static let category = "SpotflowGateway"
    static let initialBackoffMilliseconds: Int64 = 1_000
    static let maxBackoffMilliseconds: Int64 = 30_000
    static let authRetryInitialMilliseconds: Int64 = 60_000
    static let authRetryMaxMilliseconds: Int64 = 15 * 60_000
    static let maxPublishAttempts = 5
    static let maxPublishAttemptsWithDisconnect = 10
    static let idlePollMilliseconds: Int64 = 15_000
    static let publishTimeoutMilliseconds: Int64 = 20_000
    static let maxDesiredAttempts = 3
    static let desiredRetryMilliseconds: Int64 = 2_000
    /// Most messages in flight at once, and the most payload they may add up to.
    static let maxWindow = 16
    static let maxWindowPayloadBytes: Int64 = 256 * 1024
    /// Session-metadata messages tracked in the buffer at most (one per BLE session in it).
    static let maxTrackedMetadata = 64

    let deviceID: String
    private let buffer: StoreAndForwardBuffer
    private let uplink: any Uplink
    /// Whether the phone has a network: without one, connecting waits for it instead of retrying.
    private let online: StateCell<Bool>
    private let clock: any GatewayClock

    private let lock = Lock()
    private var diagnosticsRow: DeviceDiagnostics?
    private var rejected = false
    /// The last desired configuration written to the device. The broker sends the current desired
    /// configuration only when an MQTT connection is established; this link outlives BLE sessions, so a
    /// rebooted device (which starts from its compiled defaults) would otherwise never get it back.
    private var lastWrittenDesired: Data?
    /// Whether the device takes OTA updates, as its last BLE session found: the link then subscribes to
    /// its OTA commands, on every connection.
    private var otaWanted = false
    /// Set by every BLE session of a device taking OTA updates: subscribe again even on a connection that
    /// is subscribed already. The cloud replays an unfinished update on a subscription only.
    private var otaResubscribe = false

    private let drainSignal = Signal()

    // Desired configuration and OTA commands wait here until a BLE session writes them to the device.
    private let desired = InboundQueue()
    private let otaCommands = InboundQueue()

    // Session metadata (build ID, run ID, ...) gives the cloud the context of the device's telemetry, but
    // only for the MQTT connection it was published on: after a reconnect it must be published again
    // before anything else. These track which one applies, in buffer order. Guarded by [metadataLock].
    private let metadataLock = Lock()
    /// Sequence numbers of session-metadata messages in the buffer (enqueued by this link), in order.
    private var metadataSeqs: [Int64] = []
    /// The session metadata published last, which applies to the messages buffered after it.
    private var currentMetadata: StoreAndForwardBuffer.Item?

    init(
        deviceID: String,
        buffer: StoreAndForwardBuffer,
        uplink: any Uplink,
        diagnostics: DeviceDiagnostics?,
        online: StateCell<Bool> = StateCell(true),
        clock: any GatewayClock = SystemClock()
    ) {
        self.deviceID = deviceID
        self.buffer = buffer
        self.uplink = uplink
        self.online = online
        self.clock = clock
        diagnosticsRow = diagnostics

        // Another device's data can push this device's out of RAM (to flash) or out of flash (evicted).
        buffer.onExternalChange = { [weak self] in self?.pushBuffer() }
        uplink.desiredConfigurationHandler = { [weak self] payload, ack in
            guard let self else { return }
            self.receive(self.desired, "desired configuration", payload, ack)
        }
        uplink.otaCommandHandler = { [weak self] payload, ack in
            guard let self else { return }
            self.receive(self.otaCommands, "OTA command", payload, ack)
        }
        // Report a lost connection as it happens and wake an idle drain loop to reconnect, rather than
        // leaving the status "connected" until the next message or poll.
        uplink.onConnectionLost = { [weak self] in
            self?.diagnostics?.update { $0.cloudConnected = false }
            self?.drainSignal.notify()
        }
    }

    /// Where diagnostics go: the current device row, or nil for a recovered link with no BLE session.
    /// Replacing it (a new session taking over this link) publishes the link's current state at once,
    /// since a link that is already connected won't report "connected" again on its own.
    var diagnostics: DeviceDiagnostics? {
        get { lock.withLock { diagnosticsRow } }
        set {
            lock.withLock { diagnosticsRow = newValue }
            refreshDiagnostics()
        }
    }

    /// Whether the most recent connect attempt was rejected. A detached link backs off before retrying.
    var authRejected: Bool { lock.withLock { rejected } }

    var isEmpty: Bool { buffer.isEmpty }

    var queueID: String { buffer.queueID }

    private func receive(_ queue: InboundQueue, _ kind: String, _ payload: Data, _ ack: @escaping @Sendable () -> Void) {
        guard let queued = queue.offer(payload, ack: ack) else { return }
        Log.d(Self.category, "\(kind) for \(deviceID) received (\(payload.count) bytes, \(queued) pending)")
        diagnostics?.update { $0.cloudMessagesReceived += 1 }
    }

    /// Sets whether the device takes OTA updates. The drain loop then subscribes to (or unsubscribes from)
    /// its OTA commands, after the device's session metadata is out: the order the Device SDK follows.
    func setOtaEnabled(_ enabled: Bool) {
        lock.withLock {
            otaWanted = enabled
            otaResubscribe = enabled
        }
        drainSignal.notify()
    }

    /// Buffers a message for upload (RAM first; never blocks on the network).
    func enqueue(topic: String, payload: Data) {
        buffer.enqueue(topic: topic, payload: payload)
        pushBuffer()
        drainSignal.notify()
    }

    /// Buffers a BLE session's session metadata like `enqueue`, and remembers it as such: once published,
    /// it is published again, ahead of the rest of the buffer, whenever the MQTT connection is re-established.
    func enqueueSessionMetadata(topic: String, payload: Data) {
        // Under the lock, so the drain loop can't publish it before it is known to be session metadata.
        metadataLock.withLock {
            guard let seq = buffer.enqueue(topic: topic, payload: payload) else { return }
            metadataSeqs.append(seq)
            // Only one that was evicted from a full buffer is ever left here; don't let those add up.
            if metadataSeqs.count > Self.maxTrackedMetadata { metadataSeqs.removeFirst() }
        }
        pushBuffer()
        drainSignal.notify()
    }

    /// Takes [item] out of the buffer, published or given up on.
    private func removeFromBuffer(_ item: StoreAndForwardBuffer.Item, published: Bool) {
        buffer.remove(item)
        metadataLock.withLock {
            if let index = metadataSeqs.firstIndex(of: item.seq) {
                metadataSeqs.remove(at: index)
                if published { currentMetadata = item }
            }
        }
    }

    /// What became of one publish.
    enum Outcome: Sendable {
        case delivered
        /// No acknowledgement in time although the connection looked alive.
        case stalled
        /// The connection was lost underneath it: the network's doing, not the message's.
        case connectionLost
        /// The broker closed the connection in response.
        case rejectedByDisconnect
        /// The broker is over quota: about how much is sent, not about this message.
        case throttled
        /// The broker answered and refused the message.
        case refused(any Error)

        var isDelivered: Bool {
            if case .delivered = self { return true }
            return false
        }

        var isStalled: Bool {
            if case .stalled = self { return true }
            return false
        }

        var isRejectedByDisconnect: Bool {
            if case .rejectedByDisconnect = self { return true }
            return false
        }
    }

    /// Publishes the buffer to MQTT, (re)connecting as needed. Runs until cancelled or, with
    /// [stopWhenEmpty], until the buffer is empty. If the key is rejected, an attached session fails; a
    /// background drain persists what it can and retries with a longer backoff.
    ///
    /// Up to a window of messages are in flight at once, sent in order, so throughput is not bound to one
    /// round trip per message. Any failure shrinks the window to a single message, where the outcome can
    /// be pinned on that message, and it grows back as publishes succeed.
    func drain(stopWhenEmpty: Bool) async throws {
        var backoff = Self.initialBackoffMilliseconds
        var authBackoff = Self.authRetryInitialMilliseconds
        if stopWhenEmpty && authRejected {
            persistBacklog()
            try await clock.sleep(milliseconds: authBackoff)
            authBackoff *= 2
        }
        var window = Self.maxWindow
        // nil rather than a made-up number: the store may renumber messages below 1 (see MessageStore).
        var failingSeq: Int64?
        var failures = 0
        // Set by every new connection: the session metadata in effect has to be published on it first.
        var restoreContext = false
        var restoreFailures = 0
        // Set when the broker refused the OTA subscription: not asked again on the same connection. One it
        // did not answer leaves the uplink disconnected instead, and is asked again on the next connection.
        var otaRefused = false

        func nextBackoff() {
            backoff = min(backoff * 2, Self.maxBackoffMilliseconds)
        }

        while true {
            try Task.checkCancellation()
            if stopWhenEmpty && isEmpty { return }
            if !uplink.isConnected {
                if !online.value {
                    // No network: there is nothing to retry against. Wait for one.
                    diagnostics?.update { $0.cloudConnected = false }
                    try await online.wait(for: true)
                    backoff = Self.initialBackoffMilliseconds
                }
                do {
                    // The broker may resend what is unacknowledged as soon as the connection is up, before
                    // connect() returns: match those against the queued messages from here on.
                    desired.expectRedelivery()
                    otaCommands.expectRedelivery()
                    try await uplink.connect()
                    lock.withLock { rejected = false }
                    authBackoff = Self.authRetryInitialMilliseconds
                    diagnostics?.update {
                        $0.cloudConnected = true
                        $0.cloudError = nil
                    }
                    backoff = Self.initialBackoffMilliseconds
                    restoreContext = true
                    otaRefused = false
                } catch is CancellationError {
                    throw CancellationError()
                } catch let auth as MqttAuthError {
                    lock.withLock { rejected = true }
                    diagnostics?.update {
                        $0.cloudConnected = false
                        $0.cloudError = DeviceError(.authRejected, auth.description)
                    }
                    if !stopWhenEmpty { throw auth } // reported in AttachmentEnd
                    persistBacklog()
                    Log.w(Self.category, "buffered uploads for \(deviceID) paused: credentials rejected; retrying in \(authBackoff / 1000) s")
                    try await clock.sleep(milliseconds: authBackoff)
                    authBackoff = min(authBackoff * 2, Self.authRetryMaxMilliseconds)
                    continue
                } catch {
                    diagnostics?.update {
                        $0.cloudConnected = false
                        $0.cloudError = DeviceError(.cloudUnreachable, describe(error))
                    }
                    try await awaitRetry(backoff)
                    nextBackoff()
                    continue
                }
            }

            if restoreContext {
                let retry: Bool
                switch try await restoreSessionMetadata() {
                case nil, .delivered?:
                    retry = false
                case let .refused(reason)?:
                    // Not retried: it would hold up the buffer, and the device's next session sends one.
                    Log.w(Self.category, "session metadata of \(deviceID) refused on reconnect: \(describe(reason))")
                    retry = false
                case let outcome? where outcome.isStalled || outcome.isRejectedByDisconnect:
                    if outcome.isStalled { await uplink.disconnect() }
                    // Like a poison message: give up after as many tries as one would get.
                    restoreFailures += 1
                    retry = restoreFailures < Self.maxPublishAttemptsWithDisconnect
                    if !retry { Log.w(Self.category, "giving up re-sending session metadata of \(deviceID)") }
                case .some:
                    retry = true // connection lost, or throttled
                }
                if retry {
                    if !uplink.isConnected { diagnostics?.update { $0.cloudConnected = false } }
                    try await awaitRetry(backoff)
                    nextBackoff()
                    continue
                }
                restoreContext = false
                restoreFailures = 0
            }

            if !otaRefused, !(try await syncOtaSubscription()) {
                if uplink.isConnected {
                    otaRefused = true
                } else {
                    diagnostics?.update { $0.cloudConnected = false }
                    try await awaitRetry(backoff)
                    nextBackoff()
                    continue
                }
            }

            let batch = buffer.peek(maxItems: window, maxPayloadBytes: Self.maxWindowPayloadBytes)
            if batch.isEmpty {
                if stopWhenEmpty { return }
                // Idle: wait for new data or a lost connection, and wake periodically all the same so a
                // connection that died silently is still re-established during a quiet period.
                let signal = drainSignal
                _ = try await withTimeout(milliseconds: Self.idlePollMilliseconds, clock: clock) {
                    try await signal.wait()
                }
                continue
            }

            let outcomes = try await publishWindow(batch)

            var delivered: Int64 = 0
            for (item, outcome) in zip(batch, outcomes) where outcome.isDelivered {
                removeFromBuffer(item, published: true)
                delivered += 1
            }
            if delivered > 0 {
                let count = delivered
                diagnostics?.update { $0.forwarded += count }
            }
            pushBuffer()
            if delivered == Int64(batch.count) {
                backoff = Self.initialBackoffMilliseconds
                window = min(window * 2, Self.maxWindow)
                continue
            }

            if batch.count > 1 {
                // Several messages were in flight, so the failure can't be pinned on one of them (a broker
                // that hangs up takes them all down). Go one at a time until one gets through.
                window = 1
            } else {
                let item = batch[0]
                if item.seq != failingSeq {
                    failingSeq = item.seq
                    failures = 0
                }
                // A message that keeps failing on its own is a poison message (e.g. too large or not
                // authorized). Drop it after a few refusals, or after more tries if the broker hangs up or
                // stops answering instead of refusing, so it cannot block the buffer forever. A connection
                // lost to the network, or a broker over its quota, says nothing about the message.
                let limit: Int?
                switch outcomes[0] {
                case let .refused(reason):
                    Log.w(Self.category, "publish for \(deviceID) refused: \(describe(reason))")
                    limit = Self.maxPublishAttempts
                case .rejectedByDisconnect, .stalled:
                    limit = Self.maxPublishAttemptsWithDisconnect
                default:
                    limit = nil
                }
                if let limit {
                    failures += 1
                    if failures >= limit {
                        Log.w(Self.category, "dropping a message of \(deviceID) after \(failures) failed attempts")
                        removeFromBuffer(item, published: false)
                        failures = 0
                        pushBuffer()
                    }
                }
            }
            if outcomes.contains(where: \.isStalled) {
                // A publish stalled although the client still reports connected: typically a half-open
                // connection on a flaky network. Force a reconnect so it can't hold up the buffer.
                Log.w(Self.category, "publish for \(deviceID) stalled >\(Self.publishTimeoutMilliseconds) ms; forcing reconnect")
                await uplink.disconnect()
            }
            if !uplink.isConnected { diagnostics?.update { $0.cloudConnected = false } }
            try await awaitRetry(backoff)
            nextBackoff()
        }
    }

    /// Brings the OTA subscription in line with what the device wants: subscribes on every connection and
    /// for every BLE session (so the cloud replays an unfinished update), and unsubscribes once if the
    /// device no longer takes OTA updates. Waits until the session metadata in the buffer is published.
    /// Returns false if that failed.
    private func syncOtaSubscription() async throws -> Bool {
        let (wanted, resubscribe) = lock.withLock { (otaWanted, otaResubscribe) }
        let inLine = wanted ? uplink.isOtaSubscribed && !resubscribe : !uplink.mayHoldOtaSubscription
        if inLine || metadataPending() { return true }
        do {
            if wanted {
                lock.withLock { otaResubscribe = false }
                try await uplink.subscribeOta()
            } else {
                try await uplink.unsubscribeOta()
            }
            Log.i(Self.category, "OTA commands for \(deviceID) \(wanted ? "subscribed" : "unsubscribed")")
            return true
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            Log.w(Self.category, "OTA subscription for \(deviceID) failed: \(describe(error))")
            return false
        }
    }

    /// Whether session metadata enqueued by this link is still waiting in the buffer.
    private func metadataPending() -> Bool {
        let head = buffer.peek().first?.seq
        return metadataLock.withLock {
            // Everything older than the head is gone from the buffer (published, or evicted).
            if let head { metadataSeqs.removeAll { $0 < head } } else { metadataSeqs.removeAll() }
            return !metadataSeqs.isEmpty
        }
    }

    /// Publishes the session metadata in effect, the one published last, on a new connection. Returns nil
    /// if there is none, or if the next buffered message is session metadata itself.
    private func restoreSessionMetadata() async throws -> Outcome? {
        guard let metadata = metadataLock.withLock({ currentMetadata }) else { return nil }
        if let next = buffer.peek().first, metadataLock.withLock({ metadataSeqs.contains(next.seq) }) { return nil }
        let uplink = self.uplink
        let result = try await withTimeout(milliseconds: Self.publishTimeoutMilliseconds, clock: clock) {
            await Self.outcome(of: uplink.startPublish(topic: metadata.topic, payload: metadata.payload))
        }
        try Task.checkCancellation()
        return (result ?? nil) ?? .stalled
    }

    /// Publishes [batch] together and returns what became of each message.
    ///
    /// A stall is judged on the window as a whole: as long as acknowledgements keep coming, a slow uplink
    /// working through a large window is healthy. Only when nothing at all is acknowledged for
    /// `publishTimeoutMilliseconds` are the publishes still pending given up as stalled.
    private func publishWindow(_ batch: [StoreAndForwardBuffer.Item]) async throws -> [Outcome] {
        // Started here, one after the other: that is what keeps them in order on the wire. Abandoning them
        // leaves every item in the buffer (peek only).
        let publishes = batch.map { uplink.startPublish(topic: $0.topic, payload: $0.payload) }
        let outcomes = Locked<[Outcome?]>(Array(repeating: nil, count: batch.count))
        let settled = StateCell(0)
        let clock = self.clock
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (index, publish) in publishes.enumerated() {
                group.addTask {
                    guard let outcome = await Self.outcome(of: publish) else { return }
                    outcomes.withLock { $0[index] = outcome }
                    settled.update { $0 += 1 }
                }
            }
            var seen = 0
            while seen < batch.count {
                let previous = seen
                let now = try await withTimeout(milliseconds: Self.publishTimeoutMilliseconds, clock: clock) {
                    try await settled.first { $0 > previous }
                }
                guard let now else { break }
                seen = now
            }
            group.cancelAll()
        }
        return outcomes.current.map { $0 ?? .stalled }
    }

    /// What became of one publish; nil if the wait was cancelled.
    private static func outcome(of publish: Deferred<Void>) async -> Outcome? {
        do {
            try await publish.value()
            return .delivered
        } catch is CancellationError {
            return nil
        } catch let lost as UplinkDisconnectedError {
            return lost.rejectedByBroker ? .rejectedByDisconnect : .connectionLost
        } catch is UplinkThrottledError {
            return .throttled
        } catch {
            return .refused(error)
        }
    }

    /// Waits out [backoff] before the next attempt, but if the network goes away and comes back in the
    /// meantime, the attempt is made right away rather than at the end of a long backoff.
    private func awaitRetry(_ backoff: Int64) async throws {
        let online = self.online
        _ = try await withTimeout(milliseconds: backoff, clock: clock) {
            try await online.wait(for: false)
            try await online.wait(for: true)
        }
    }

    /// Writes pending desired configuration to the device through [write], in arrival order. Runs until
    /// cancelled; whatever was not written stays pending for the next BLE session.
    ///
    /// A session starts by replaying the last configuration written to the device (unless newer ones are
    /// pending), since the device may have rebooted and lost it.
    ///
    /// A failed write is retried. It says nothing about the configuration, so it is never dropped for it:
    /// after `maxDesiredAttempts` failures in a row this session stops trying, and the configuration waits
    /// for the next one. Only a configuration that can never be written (too large to frame) is dropped.
    func deliverDesiredConfiguration(_ write: @Sendable (Data) async throws -> Void) async throws {
        if desired.isEmpty, let replay = lock.withLock({ lastWrittenDesired }) {
            do {
                try await write(replay)
                Log.d(Self.category, "desired configuration re-sent to \(deviceID) (\(replay.count) bytes)")
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                Log.w(Self.category, "desired configuration re-send failed: \(describe(error))")
            }
        }
        var failures = 0
        while true {
            let head = try await desired.next()
            var done: Bool
            do {
                try await write(head.payload)
                lock.withLock { lastWrittenDesired = head.payload }
                Log.d(Self.category, "desired configuration written to \(deviceID) (\(head.payload.count) bytes)")
                done = true
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as IllegalArgumentError {
                Log.w(Self.category, "desired configuration can never be delivered, dropping: \(error)")
                done = true
            } catch {
                Log.w(Self.category, "desired configuration write failed: \(describe(error))")
                failures += 1
                if failures >= Self.maxDesiredAttempts {
                    Log.w(Self.category, "desired configuration for \(deviceID) left pending for the next session after \(failures) failures")
                    try await awaitCancellation()
                }
                try await clock.sleep(milliseconds: Self.desiredRetryMilliseconds)
                done = false
            }
            if done {
                failures = 0
                desired.complete(head)
            }
        }
    }

    /// Writes pending OTA commands to the device through [write], in arrival order; [write] returns once
    /// the device has acknowledged one. Runs until cancelled; whatever was not delivered stays pending for
    /// the next BLE session. Nothing is dropped: the cloud expects every command to arrive, and the device
    /// tolerates duplicates.
    func deliverOtaCommands(_ write: @Sendable (Data) async throws -> Void) async throws {
        while true {
            let head = try await otaCommands.next()
            do {
                try await write(head.payload)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // The link is going down; the session ends and the command waits for the next one.
                Log.w(Self.category, "OTA command not delivered to \(deviceID): \(describe(error))")
                try await clock.sleep(milliseconds: Self.desiredRetryMilliseconds)
                continue
            }
            Log.i(Self.category, "OTA command delivered to \(deviceID) (\(head.payload.count) bytes)")
            otaCommands.complete(head)
        }
    }

    /// Writes what is in RAM to flash, so it survives the process.
    func persistBacklog() {
        buffer.flushToDisk()
        pushBuffer()
    }

    /// Persists anything still in RAM, disconnects, and closes the buffer. Flushing comes first so a
    /// process kill during the (network-bound) disconnect loses nothing. Call from a non-cancellable context.
    func close() async {
        persistBacklog()
        uplink.desiredConfigurationHandler = nil
        uplink.otaCommandHandler = nil
        uplink.onConnectionLost = nil
        buffer.onExternalChange = nil
        await uplink.disconnect()
        diagnostics?.update { $0.cloudConnected = false }
        buffer.close()
    }

    private func refreshDiagnostics() {
        let connected = uplink.isConnected
        diagnostics?.update {
            $0.cloudConnected = connected
            if connected { $0.cloudError = nil }
        }
        pushBuffer()
    }

    private func pushBuffer() {
        guard let report = diagnostics else { return }
        let pending = buffer.count
        let ram = buffer.ramBytes
        let disk = buffer.diskBytes
        report.update {
            $0.pendingMessages = pending
            $0.ramBytes = ram
            $0.flashBytes = disk
        }
    }
}

/// Messages from the cloud waiting, in arrival order, for a BLE session to write them to the device.
final class InboundQueue: @unchecked Sendable {
    final class Entry: @unchecked Sendable {
        let payload: Data
        /// One per delivery by the broker: it may send a message again on a reconnect.
        var acks: [@Sendable () -> Void]

        init(payload: Data, ack: @escaping @Sendable () -> Void) {
            self.payload = payload
            acks = [ack]
        }
    }

    private let lock = Lock()
    private var entries: [Entry] = []
    private let signal = Signal()

    /// Where the broker's redelivery has got to: the index of the queued message it resends next.
    private var redelivered = 0

    var isEmpty: Bool { lock.withLock { entries.isEmpty } }

    /// A new connection is being made: the broker may resend the queued messages, from the oldest.
    func expectRedelivery() {
        lock.withLock { redelivered = 0 }
    }

    /// Queues [payload], unless it is the broker resending a message that is queued already, which then
    /// joins it: the queued message next in line for redelivery, or (outside a redelivery) the last one
    /// waiting. Returns how many are waiting, or nil if it joined.
    func offer(_ payload: Data, ack: @escaping @Sendable () -> Void) -> Int? {
        let queued = lock.withLock { () -> Int? in
            let candidate = redelivered < entries.count ? entries[redelivered] : nil
            let resent = (candidate?.payload == payload ? candidate : nil) ?? (entries.last?.payload == payload ? entries.last : nil)
            if let resent {
                resent.acks.append(ack)
                redelivered = (entries.firstIndex { $0 === resent } ?? entries.count - 1) + 1
                return nil
            }
            entries.append(Entry(payload: payload, ack: ack))
            redelivered = entries.count // anything new ends the redelivery
            return entries.count
        }
        signal.notify()
        return queued
    }

    /// The oldest message, once there is one. It stays queued until `complete`.
    func next() async throws -> Entry {
        while true {
            if let head = lock.withLock({ entries.first }) { return head }
            try await signal.wait()
        }
    }

    /// Takes [entry] (the oldest) out and acknowledges every delivery of it.
    func complete(_ entry: Entry) {
        // Taken out under the lock, so no further delivery can join it after its acks are read.
        let acks = lock.withLock { () -> [@Sendable () -> Void] in
            guard entries.first === entry else { return [] }
            entries.removeFirst()
            if redelivered > 0 { redelivered -= 1 }
            return entry.acks
        }
        for ack in acks { ack() }
    }
}

/// Tracks the `CloudLink` of every device ID so there is at most one per device (one MQTT client ID, one
/// queue in the buffer). A link is either claimed by a live BLE session, or lingering: uploading what is
/// left after its session ended, then closing itself once the buffer is empty.
final class CloudLinkRegistry: @unchecked Sendable {
    static let lingerGraceMilliseconds: Int64 = 30_000

    typealias LinkFactory = @Sendable (_ deviceID: String, _ diagnostics: DeviceDiagnostics?, _ credential: DeviceIngestCredential?) throws -> CloudLink

    private final class Lingering: @unchecked Sendable {
        let link: CloudLink
        var task: Task<Void, Never>?
        var handedOver = false
        var closing = false

        init(link: CloudLink) {
            self.link = link
        }
    }

    private let scope: TaskBag
    private let clock: any GatewayClock
    private let createLink: LinkFactory
    private let lock = Lock(recursive: true)
    private var claimed: [String: CloudLink] = [:]
    /// Device IDs whose claim is under way (waiting for a lingering link to stop, or creating one).
    private var claiming: Set<String> = []
    private var lingering: [String: Lingering] = [:]

    init(scope: TaskBag, clock: any GatewayClock = SystemClock(), createLink: @escaping LinkFactory) {
        self.scope = scope
        self.clock = clock
        self.createLink = createLink
    }

    /// Claims the link for [deviceID] for a live session: reuses a lingering one (still connected, same
    /// buffer) or creates a new one. Throws `DuplicateDeviceError` if another session holds it, or is just
    /// claiming it: the ID is reserved before the hand-over starts, so two sessions can't both win.
    func claim(_ deviceID: String, diagnostics: DeviceDiagnostics?, credential: DeviceIngestCredential? = nil) async throws -> CloudLink {
        let handover: Lingering? = try lock.withLock {
            if claimed[deviceID] != nil || claiming.contains(deviceID) { throw DuplicateDeviceError(deviceID: deviceID) }
            claiming.insert(deviceID)
            guard let entry = lingering[deviceID] else { return nil }
            if !entry.closing {
                lingering.removeValue(forKey: deviceID)
                entry.handedOver = true
            }
            return entry
        }
        let stoppedLink = handover.flatMap { $0.handedOver ? $0.link : nil }
        var oldClosed = false
        do {
            if stoppedLink != nil { handover?.task?.cancel() }
            await handover?.task?.value
            try Task.checkCancellation()
            // A rotated key may belong to a different workspace. Disconnect the old uplink and park its
            // backlog before creating a client for this ID with the new credential.
            let reusable = stoppedLink.flatMap { link in credential == nil || link.queueID == credential?.queueID ? link : nil }
            if reusable == nil, let stoppedLink {
                await nonCancellable { await stoppedLink.close() }
                oldClosed = true
            }
            let link: CloudLink
            if let reusable {
                reusable.diagnostics = diagnostics
                link = reusable
            } else {
                link = try createLink(deviceID, diagnostics, credential)
            }
            lock.withLock {
                claiming.remove(deviceID)
                claimed[deviceID] = link
            }
            return link
        } catch {
            if let stoppedLink, !oldClosed {
                await nonCancellable { await stoppedLink.close() }
            }
            _ = lock.withLock { claiming.remove(deviceID) }
            throw error
        }
    }

    /// Ends a session's claim. The link lingers and keeps uploading until its buffer is empty, then closes.
    /// Call from a non-cancellable context, and only once nothing of the session uses the link any more
    /// (its drain loop in particular: a link has one consumer).
    func release(_ link: CloudLink) async {
        let lingers = lock.withLock { () -> Bool in
            if scope.isCancelled || (link.authRejected && link.isEmpty) { return false }
            claimed.removeValue(forKey: link.deviceID)
            return startLinger(link)
        }
        if !lingers {
            await link.close()
            _ = lock.withLock { claimed.removeValue(forKey: link.deviceID) }
        }
    }

    /// Starts draining a buffer left on disk by an earlier run, unless the device already has a link.
    func recover(_ deviceID: String) throws {
        try lock.withLock {
            if claimed[deviceID] != nil || claiming.contains(deviceID) || lingering[deviceID] != nil || scope.isCancelled { return }
            let link = try createLink(deviceID, nil, nil)
            if !startLinger(link) { Task { await link.close() } }
        }
    }

    /// Writes every link's RAM backlog to flash, e.g. before the app is suspended.
    func persistAll() {
        let links = lock.withLock { Array(claimed.values) + lingering.values.map(\.link) }
        for link in links { link.persistBacklog() }
    }

    /// Must hold `lock`. Returns false (and starts nothing) if the gateway is shutting down.
    private func startLinger(_ link: CloudLink) -> Bool {
        let entry = Lingering(link: link)
        let deviceID = link.deviceID
        let clock = self.clock
        let task = scope.spawn { [weak self] in
            do {
                if !link.isEmpty { try await link.drain(stopWhenEmpty: true) }
                // Stay connected briefly: a device that just blipped usually reconnects within seconds,
                // and can then take over this live link instead of paying for a new TLS/MQTT handshake.
                try await clock.sleep(milliseconds: Self.lingerGraceMilliseconds)
            } catch is CancellationError {
                // Handed over, or the gateway is shutting down.
            } catch {
                Log.w(CloudLink.category, "background upload for \(deviceID) stopped: \(describe(error))")
            }
            guard let self else {
                await nonCancellable { await link.close() }
                return
            }
            let close = self.lock.withLock { () -> Bool in
                // Keep the entry visible until close completes so a new claim cannot race it.
                entry.closing = !entry.handedOver
                return !entry.handedOver
            }
            guard close else { return }
            await nonCancellable { await link.close() }
            self.lock.withLock {
                if self.lingering[deviceID] === entry { self.lingering.removeValue(forKey: deviceID) }
            }
        }
        guard let task else { return false }
        entry.task = task
        lingering[deviceID] = entry
        return true
    }
}
