import Foundation

/// The Spotflow BLE protocol over a ``BleLink``: the core of every attachment, whether the link is the
/// host's own or a ``PeripheralBridge``'s. It frames outgoing messages, reassembles incoming ones, handles
/// the ACK/NACK of acknowledged messages, and times every call it makes. One connection serves one
/// session and is not reused.
///
/// ## Calls
/// At most one link call is waited for at a time (`awaitDisconnect` aside). Each is timed from when it is
/// issued, so the time it spends behind the host's own operations counts, and a call that times out ends
/// the relay (`.failed`). Calls reach the link in the order they were issued, one at a time: each waits
/// in a line until the one before it has settled or its link has dropped, also when nobody waits for that
/// one any more (it timed out, or its session ended). The line is the peripheral's, shared with the
/// connections of its other attachments, so a replacement's calls do not overtake those issued before.
///
/// When the link drops, the pending call is no longer waited for and the state becomes `.idle`.
final class LinkConnection: BleConnection, @unchecked Sendable {
    static let category = "SpotflowLink"
    private static let largeMessageBytes = 4096

    /// How long a read, or a change to notifications, may take.
    static let opTimeoutMilliseconds = GattProfile.readTimeoutMilliseconds

    /// What a write gets per frame on top of `opTimeoutMilliseconds`: a 4096-byte artifact response at
    /// 20-byte frames is about 240 frames, which take about 12 s at one frame per 50 ms interval.
    static let writeTimeoutPerFrameMilliseconds: Int64 = 100

    static let stopStreamingTimeoutMilliseconds: Int64 = 2_000

    /// How long to wait for an ACK/NACK, and the backoff between retransmissions.
    static let ackTimeoutMilliseconds: Int64 = 5_000
    private static let ackRetryInitialMilliseconds: Int64 = 1_000
    private static let ackRetryMaxMilliseconds: Int64 = 30_000

    let peripheralID: UUID
    let state = StateCell<ConnectionState>(.idle)
    let incoming: AsyncStream<Message>

    /// The host's link. It stays up after the session, so `close()` turns the device's TX stream off: the
    /// device would otherwise keep notifying with nobody listening.
    private let link: any BleLink
    private let clock: any GatewayClock
    private let incomingContinuation: AsyncStream<Message>.Continuation

    private let lock = Lock()
    private var failed: (any Error)?
    private var prepared = false
    /// Whether TX Stream notifications were (asked to be) turned on, so `close()` turns them off.
    private var streamRequested = false
    private var closed = false
    private var disconnectWatch: Task<Void, Never>?

    /// Completed once the link has dropped.
    private let linkDown = Deferred<Void>()

    // Only what a device sends: anything else on the TX Stream is dropped on arrival.
    private let reassembler = FrameCodec.Reassembler { $0.isFromDevice }

    /// One call at a time.
    private let callLock = AsyncMutex()

    /// The line calls wait in before they go to the link (see `issue`).
    private let linkCalls: AsyncMutex

    /// A message sent with NEEDS_ACK, waiting for the device's ACK (true) or NACK (false).
    private final class PendingAck: Sendable {
        let seq: UInt8
        let result = Deferred<Bool>()

        init(seq: UInt8) {
            self.seq = seq
        }
    }

    /// Keyed by message type: the protocol allows one unacknowledged message per type.
    private var pendingAcks: [UInt8: PendingAck] = [:]

    /// Sequence number of the next message, per type: (type, seq) identifies a message.
    private var txSeq = [Int](repeating: 0, count: 256)

    /// - Parameter calls: the line the peripheral's calls wait in, shared by every connection of it.
    init(link: any BleLink, clock: any GatewayClock = SystemClock(), calls: AsyncMutex = AsyncMutex()) {
        self.link = link
        self.clock = clock
        linkCalls = calls
        peripheralID = link.peripheralID
        // Unbounded so a burst of large core-dump chunks is never dropped while MQTT publishing catches
        // up; drained by the single relay pump and bounded by the core dump's size.
        let (stream, continuation) = makeAsyncStream(of: Message.self, bufferingPolicy: .unbounded)
        incoming = stream
        incomingContinuation = continuation
    }

    var linkLost: Bool { linkDown.isCompleted }

    var failure: (any Error)? { lock.withLock { failed } }

    func prepare() async {
        lock.withLock { prepared = true }
        state.value = .preparing
        let link = self.link
        let watch = Task { [weak self] in
            await link.awaitDisconnect()
            guard !Task.isCancelled else { return }
            self?.onLinkDown()
        }
        lock.withLock { disconnectWatch = watch }
    }

    func readCapabilities() async throws -> DeviceCapabilities {
        try DeviceCapabilities.parse(try await read(GattProfile.capabilitiesRef))
    }

    func readDeviceID() async throws -> String {
        try GattProfile.decodeDeviceID(try await read(GattProfile.deviceIDRef))
    }

    func readIngestKey() async throws -> Data {
        try await read(GattProfile.ingestKeyRef)
    }

    func readSessionMetadata() async throws -> Data {
        try await read(GattProfile.sessionMetadataRef)
    }

    private func read(_ ref: GattRef) async throws -> Data {
        try await call("read \(GattProfile.name(ref.characteristic))", timeout: Self.opTimeoutMilliseconds) { link in
            try await link.read(ref)
        }
    }

    func startStreaming() async throws {
        lock.withLock { streamRequested = true }
        let listener = TxListener(connection: self)
        try await call("enable notifications", timeout: Self.opTimeoutMilliseconds) { link in
            try await link.enableNotifications(GattProfile.txStreamRef, listener: listener)
        }
        // Only from preparing: if the link dropped just now, the state says so and must keep saying so,
        // or whoever waits for the session to end would wait forever.
        guard state.compareAndSet(where: { $0 == .preparing }, to: .streaming) else {
            throw IllegalStateError(failure.map(describe) ?? "device disconnected while its stream was being started")
        }
    }

    func sendDesiredConfiguration(_ payload: Data) async throws {
        try await writeMessage(.desiredConfiguration, payload)
    }

    func sendOtaCommand(_ payload: Data) async throws {
        try await writeAcknowledged(.otaC2D, payload)
    }

    func sendArtifactResponse(_ payload: Data) async throws {
        try await writeMessage(.artifactResponse, payload)
    }

    /// Fragments and writes one message of [type] to the RX Stream (best effort: no acknowledgement).
    private func writeMessage(_ type: MessageType, _ payload: Data) async throws {
        try await writeFrames(try FrameCodec.fragment(type: type, payload: payload, seq: nextSeq(type), frameSize: link.maxWritePayloadBytes))
    }

    /// Writes one message of [type] with NEEDS_ACK and returns once the device acknowledges it. A NACK or
    /// no answer within `ackTimeoutMilliseconds` retransmits the complete message, with the same sequence
    /// number, after a backoff, for as long as the link is up. Throws once it is not.
    private func writeAcknowledged(_ type: MessageType, _ payload: Data) async throws {
        let seq = nextSeq(type)
        let frames = try FrameCodec.fragment(type: type, payload: payload, seq: seq, frameSize: link.maxWritePayloadBytes, needsAck: true)
        var backoff = Self.ackRetryInitialMilliseconds
        while true {
            let pending = PendingAck(seq: UInt8(seq))
            // Armed before the write, so a quick answer can't slip past.
            lock.withLock { pendingAcks[type.rawValue] = pending }
            defer {
                lock.withLock {
                    if pendingAcks[type.rawValue] === pending { pendingAcks.removeValue(forKey: type.rawValue) }
                }
            }
            // The frames are on their way once this returns, so the wait for the answer starts now.
            try await writeFrames(frames)
            let answer = try await withTimeout(milliseconds: Self.ackTimeoutMilliseconds, clock: clock) {
                try await pending.result.value()
            }
            switch answer {
            case true?: return
            case false?: Log.d(Self.category, "device refused \(type) #\(seq) (NACK); retransmitting")
            case nil: Log.d(Self.category, "no acknowledgement of \(type) #\(seq); retransmitting")
            }
            try await clock.sleep(milliseconds: backoff)
            backoff = min(backoff * 2, Self.ackRetryMaxMilliseconds)
        }
    }

    private func writeFrames(_ frames: [Data]) async throws {
        let timeout = Self.opTimeoutMilliseconds + Self.writeTimeoutPerFrameMilliseconds * Int64(frames.count)
        try await call("write", timeout: timeout) { link in
            try await link.writeWithoutResponse(GattProfile.rxStreamRef, frames: frames)
        }
    }

    private func nextSeq(_ type: MessageType) -> Int {
        lock.withLock {
            let seq = txSeq[Int(type.rawValue)]
            txSeq[Int(type.rawValue)] = (seq + 1) & 0xFF
            return seq
        }
    }

    /// Issues one call on the link and waits for it: at most [timeout], and only while the link is up. On
    /// a timeout the connection fails; the call itself is left to settle.
    private func call<T: Sendable>(
        _ what: String,
        timeout: Int64,
        _ block: @escaping @Sendable (any BleLink) async throws -> T
    ) async throws -> T {
        try await callLock.withLock {
            let blocked: (any Error)? = lock.withLock {
                guard prepared else { return IllegalStateError("not prepared") }
                if linkDown.isCompleted || closed { return IllegalStateError("device disconnected") }
                return failed
            }
            if let blocked { throw blocked }

            // A call that times out keeps its place in line, and settles.
            let result = issue(block)
            let down = self.linkDown
            let settled = try await withTimeout(milliseconds: timeout, clock: clock) {
                try await firstCompleted(result, down)
            }
            if linkLost { throw IllegalStateError("device disconnected during \(what)") }
            switch settled {
            case nil:
                let cause = IOError("\(what) timed out after \(timeout / 1000) s")
                fail(cause)
                throw cause
            case false?:
                throw IllegalStateError("device disconnected during \(what)")
            case true?:
                do {
                    return try await result.value()
                } catch let error as BleLinkError {
                    if error.pairingLost { throw PairingLostError(what: what, attStatus: error.attStatus) }
                    guard let status = error.attStatus else { throw error }
                    throw BleLinkError(message: "\(what) failed: \(Self.describeAttStatus(status))", attStatus: status)
                }
            }
        }
    }

    /// Hands [block] to the link once every call issued before it has settled, or the link of that call
    /// has dropped; the result settles with the call. The place in line is taken here, before anything
    /// suspends: tasks start in no particular order, and the link must get calls in the order they were
    /// issued (see ``BleLink``). After `close()`, which stops watching for the drop, the line waits for the
    /// link to settle the call, as the adapter contract has it do once the link drops.
    private func issue<T: Sendable>(_ block: @escaping @Sendable (any BleLink) async throws -> T) -> Deferred<T> {
        let result = Deferred<T>()
        let link = self.link
        let down = linkDown
        linkCalls.enqueue {
            guard !down.isCompleted else {
                result.fail(IllegalStateError("device disconnected"))
                return
            }
            // In a task of its own, so that the line moves on when the link drops even if the call never
            // settles.
            Task {
                do {
                    result.complete(try await block(link))
                } catch {
                    result.fail(error)
                }
            }
            _ = try? await firstCompleted(result, down)
        }
        return result
    }

    fileprivate func onNotification(_ value: Data) {
        guard !lock.withLock({ closed }) else { return }
        guard let type = value.first else { return }
        if type == MessageType.ack.rawValue || type == MessageType.nack.rawValue {
            // [type, acknowledged type, acknowledged seq]: completes the message waiting for it, if any.
            let bytes = [UInt8](value)
            guard bytes.count >= 3 else { return }
            let pending = lock.withLock { pendingAcks[bytes[1]] }
            if let pending, pending.seq == bytes[2] {
                pending.result.complete(type == MessageType.ack.rawValue)
            }
            return
        }
        guard let message = reassembler.onFragment(value) else { return }
        if message.payload.count >= Self.largeMessageBytes {
            // Large telemetry messages are typically core-dump chunks; logged to aid diagnosis.
            Log.d(Self.category, "reassembled \(message.type) (\(message.payload.count) bytes)")
        }
        incomingContinuation.yield(message)
    }

    fileprivate func onSubscriptionError(_ error: BleLinkError) {
        guard !lock.withLock({ closed }) else { return }
        fail(error)
    }

    private func onLinkDown() {
        linkDown.complete(())
        reassembler.reset()
        state.value = .idle
        let pending = lock.withLock { Array(pendingAcks.values) }
        for ack in pending { ack.result.fail(IllegalStateError("device disconnected")) }
    }

    /// Ends the relay: the session sees `.failed` and `failure`.
    private func fail(_ cause: any Error) {
        let first = lock.withLock { () -> Bool in
            if failed != nil || linkDown.isCompleted { return false }
            failed = cause
            return true
        }
        guard first else { return }
        Log.w(Self.category, "link to \(peripheralID) failed: \(describe(cause))")
        let lost = linkLost
        state.value = lost ? .idle : .failed
        let pending = lock.withLock { Array(pendingAcks.values) }
        for ack in pending { ack.result.fail(cause) }
    }

    /// Ends the session's use of the link. First turns the device's TX stream off, waiting up to
    /// `stopStreamingTimeoutMilliseconds` for it; the write still runs, in order, if that wait ends first.
    /// Call from a non-cancellable context.
    func close() async {
        let (requested, watch) = lock.withLock { (streamRequested, disconnectWatch) }
        if requested && !linkDown.isCompleted {
            // Issued at once, also when a call of this session is still pending: it goes to the link after.
            let stopping = issue { link in try await link.disableNotifications(GattProfile.txStreamRef) }
            let down = self.linkDown
            let stopped = try? await withTimeout(milliseconds: Self.stopStreamingTimeoutMilliseconds, clock: clock) {
                try await firstCompleted(stopping, down) && !stopping.isFailed
            }
            if stopped != true { Log.w(Self.category, "could not turn the TX stream off before detaching") }
        }
        lock.withLock { closed = true }
        watch?.cancel()
        reassembler.reset()
        incomingContinuation.finish()
        state.update { if $0 != .failed { $0 = .idle } }
    }

    /// Whether a failed operation's ATT status means the phone has to pair with the device. A device can
    /// require an encrypted link for everything but its Capabilities (the Device SDK does by default when
    /// it is built with OTA), and then answers an unpaired gateway with one of these.
    static func needsPairing(_ status: Int) -> Bool {
        switch status {
        case 0x05, // Insufficient Authentication
             0x0C, // Insufficient Encryption Key Size
             0x0F: // Insufficient Encryption
            true
        default:
            false
        }
    }

    /// A failed operation's ATT status, explained where the user has to act.
    static func describeAttStatus(_ status: Int) -> String {
        needsPairing(status) ? "\(status), the device requires an encrypted link: pair it with this phone" : String(status)
    }
}

/// Feeds TX Stream notifications to its connection.
private final class TxListener: NotificationListener, @unchecked Sendable {
    private weak var connection: LinkConnection?

    init(connection: LinkConnection) {
        self.connection = connection
    }

    func onValue(_ value: Data) {
        connection?.onNotification(value)
    }

    func onError(_ error: BleLinkError) {
        connection?.onSubscriptionError(error)
    }
}
