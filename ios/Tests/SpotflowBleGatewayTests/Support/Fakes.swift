import Foundation
@testable import SpotflowBleGateway

/// A `BleLink` over a scripted device. Calls run one at a time, in issue order, like a real adapter.
final class FakeLink: BleLink, @unchecked Sendable {
    let peripheralID: UUID
    private let lock = NSLock()
    private let queue = AsyncMutex()
    private var values: [UUID: Data]
    private var readFailures: [UUID: any Error] = [:]
    private var hanging: Set<UUID> = []
    private var hangingAll = false
    private let released = Deferred<Void>()
    private var recorded: [String] = []
    private var written: [[Data]] = []
    private var listener: (any NotificationListener)?
    private var frameSize = 20
    let down = Deferred<Void>()

    init(
        peripheralID: UUID = UUID(),
        deviceID: String = "device-1",
        capabilities: [UInt8] = [1, 1, 0],
        sessionMetadata: Data? = Data([0xA1, 0x01, 0x02]),
        ingestKey: String? = nil
    ) {
        self.peripheralID = peripheralID
        var values: [UUID: Data] = [
            GattProfile.capabilities: Data(capabilities),
            GattProfile.deviceID: Data(deviceID.utf8),
        ]
        values[GattProfile.sessionMetadata] = sessionMetadata
        values[GattProfile.ingestKey] = ingestKey.map { Data($0.utf8) }
        self.values = values
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    var maxWritePayloadBytes: Int {
        get { locked { frameSize } }
        set { locked { frameSize = newValue } }
    }

    /// What was called, in order: "read <name>", "write", "enable", "disable".
    var calls: [String] { locked { recorded } }

    /// The frames of every write, in order.
    var writes: [[Data]] { locked { written } }

    var isNotifying: Bool { locked { listener != nil } }

    func failReads(of characteristic: UUID, with error: any Error) {
        locked { readFailures[characteristic] = error }
    }

    func removeValue(of characteristic: UUID) {
        locked { values[characteristic] = nil }
    }

    /// Reads of [characteristic] hang, holding the queue like a real adapter's pending operation, until
    /// `releaseHungCalls()` or until the caller is cancelled. Dropping the link does not end them, so that
    /// the connection learns of the drop from `awaitDisconnect()` alone.
    func hangReads(of characteristic: UUID) {
        locked { _ = hanging.insert(characteristic) }
    }

    /// Every later call hangs like a hung read, as when the radio goes off and nothing says so: the first
    /// holds the queue, and the others wait behind it.
    func hangCalls() {
        locked { hangingAll = true }
    }

    /// Hung calls go on, and later ones no longer hang.
    func releaseHungCalls() {
        locked {
            hanging.removeAll()
            hangingAll = false
        }
        released.complete(())
    }

    func drop() {
        down.complete(())
    }

    /// Sends one framed message from the device.
    func send(_ type: MessageType, _ payload: Data, seq: Int = 0) throws {
        for frame in try FrameCodec.fragment(type: type, payload: payload, seq: seq, frameSize: 20) {
            notify(frame)
        }
    }

    func notify(_ value: Data) {
        locked { listener }?.onValue(value)
    }

    /// The messages the gateway wrote to the RX Stream, reassembled.
    func writtenMessages() -> [Message] {
        let reassembler = FrameCodec.Reassembler()
        return writes.flatMap { $0 }.compactMap { reassembler.onFragment($0) }
    }

    func awaitDisconnect() async {
        await down.join()
    }

    private func perform<T: Sendable>(_ call: String, hangs: Bool = false, _ body: () throws -> T) async throws -> T {
        try await queue.acquire()
        defer { queue.release() }
        locked { recorded.append(call) }
        if hangs || locked({ hangingAll }) { try await released.value() }
        if down.isCompleted { throw BleLinkError(message: "device disconnected") }
        return try locked(body)
    }

    func read(_ ref: GattRef) async throws -> Data {
        let hangs = locked { hanging.contains(ref.characteristic) }
        return try await perform("read \(GattProfile.name(ref.characteristic))", hangs: hangs) {
            if let failure = readFailures[ref.characteristic] { throw failure }
            guard let value = values[ref.characteristic] else { throw BleLinkError(message: "no such characteristic", attStatus: 10) }
            return value
        }
    }

    func writeWithoutResponse(_ ref: GattRef, frames: [Data]) async throws {
        try await perform("write") { written.append(frames) }
    }

    func enableNotifications(_ ref: GattRef, listener: any NotificationListener) async throws {
        try await perform("enable") { self.listener = listener }
    }

    func disableNotifications(_ ref: GattRef) async throws {
        try await perform("disable") { listener = nil }
    }
}

/// An `Uplink` that records what is published, and can be told to fail.
final class FakeUplink: Uplink, @unchecked Sendable {
    private let lock = NSLock()
    private var connectedFlag = false
    private var connectCount = 0
    private var connectError: (any Error)?
    private var holdingAcks = false
    private var held: [Deferred<Void>] = []
    private var sent: [(topic: String, payload: Data)] = []
    private var otaSubscribedFlag = false
    private var otaSubscriptions = 0
    private var otaAcks = 0
    private var handlers: (desired: (@Sendable (Data, @escaping @Sendable () -> Void) -> Void)?,
                           ota: (@Sendable (Data, @escaping @Sendable () -> Void) -> Void)?,
                           lost: (@Sendable () -> Void)?) = (nil, nil, nil)

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    var isConnected: Bool { locked { connectedFlag } }
    var connects: Int { locked { connectCount } }
    var published: [(topic: String, payload: Data)] { locked { sent } }
    var otaSubscribeCount: Int { locked { otaSubscriptions } }
    /// How many OTA commands the gateway acknowledged to the broker.
    var otaCommandAcknowledgements: Int { locked { otaAcks } }

    var desiredConfigurationHandler: (@Sendable (Data, @escaping @Sendable () -> Void) -> Void)? {
        get { locked { handlers.desired } }
        set { locked { handlers.desired = newValue } }
    }

    var otaCommandHandler: (@Sendable (Data, @escaping @Sendable () -> Void) -> Void)? {
        get { locked { handlers.ota } }
        set { locked { handlers.ota = newValue } }
    }

    var onConnectionLost: (@Sendable () -> Void)? {
        get { locked { handlers.lost } }
        set { locked { handlers.lost = newValue } }
    }

    var isOtaSubscribed: Bool { locked { connectedFlag && otaSubscribedFlag } }
    var mayHoldOtaSubscription: Bool { false }

    /// Makes every later connect attempt fail with [error] (nil: succeed).
    func failConnects(with error: (any Error)?) {
        locked { connectError = error }
    }

    /// Keeps publishes unacknowledged until `acknowledgeAll()`.
    func holdAcks(_ hold: Bool) {
        locked { holdingAcks = hold }
    }

    func acknowledgeAll() {
        let pending = locked { () -> [Deferred<Void>] in
            defer { held.removeAll() }
            return held
        }
        for ack in pending { ack.complete(()) }
    }

    /// The broker drops the connection.
    func dropConnection() {
        let (pending, lost) = locked { () -> ([Deferred<Void>], (@Sendable () -> Void)?) in
            connectedFlag = false
            defer { held.removeAll() }
            return (held, handlers.lost)
        }
        for ack in pending { ack.fail(UplinkDisconnectedError(description: "connection lost", rejectedByBroker: false)) }
        lost?()
    }

    /// The cloud sends desired configuration.
    func sendDesiredConfiguration(_ payload: Data) {
        locked { handlers.desired }?(payload) {}
    }

    /// The cloud sends an OTA command; its acknowledgement is counted in `otaCommandAcknowledgements`.
    func sendOtaCommand(_ payload: Data) {
        locked { handlers.ota }?(payload) { self.acknowledgeOtaCommand() }
    }

    private func acknowledgeOtaCommand() {
        locked { otaAcks += 1 }
    }

    func subscribeOta() async throws {
        locked {
            otaSubscribedFlag = true
            otaSubscriptions += 1
        }
    }

    func unsubscribeOta() async throws {
        locked { otaSubscribedFlag = false }
    }

    func connect() async throws {
        try locked {
            connectCount += 1
            if let connectError { throw connectError }
            connectedFlag = true
            otaSubscribedFlag = false
        }
    }

    func startPublish(topic: String, payload: Data) -> Deferred<Void> {
        let ack = Deferred<Void>()
        locked {
            guard connectedFlag else {
                ack.fail(UplinkDisconnectedError(description: "not connected", rejectedByBroker: false))
                return
            }
            sent.append((topic, payload))
            if holdingAcks { held.append(ack) } else { ack.complete(()) }
        }
        return ack
    }

    func disconnect() async {
        locked { connectedFlag = false }
    }
}

/// A `GatewayPlatform` with fake uplinks, one per device ID (and per device key).
final class FakePlatform: GatewayPlatform, @unchecked Sendable {
    let online = StateCell(true)
    let artifactDirectory = temporaryDirectory()
    let artifactDownloader: any ArtifactDownloader
    private let lock = NSLock()
    private var uplinks: [String: FakeUplink] = [:]
    private var bluetoothOff: (@Sendable () -> Void)?
    private var background: (@Sendable () -> Void)?
    private var inUse = 0
    /// Called for every uplink created, before it is handed out.
    var configureUplink: @Sendable (FakeUplink) -> Void = { _ in }

    init(downloader: any ArtifactDownloader = FakeDownloader()) {
        artifactDownloader = downloader
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// The uplink of [deviceID] (with [key] in device-key mode), created on first use.
    func uplink(_ deviceID: String, key: String? = nil) -> FakeUplink {
        let name = key.map { "\(deviceID)|\($0)" } ?? deviceID
        return locked {
            if let existing = uplinks[name] { return existing }
            let uplink = FakeUplink()
            configureUplink(uplink)
            uplinks[name] = uplink
            return uplink
        }
    }

    func hasUplink(_ deviceID: String, key: String? = nil) -> Bool {
        locked { uplinks[key.map { "\(deviceID)|\($0)" } ?? deviceID] != nil }
    }

    func start(onBluetoothOff: @escaping @Sendable () -> Void, onBackground: @escaping @Sendable () -> Void) {
        locked {
            bluetoothOff = onBluetoothOff
            background = onBackground
        }
    }

    /// How many times the gateway said Bluetooth is in use.
    var bluetoothInUseCount: Int { locked { inUse } }

    func bluetoothInUse() {
        locked { inUse += 1 }
    }

    func stop() {
        locked {
            bluetoothOff = nil
            background = nil
        }
    }

    func turnBluetoothOff() {
        locked { bluetoothOff }?()
    }

    func enterBackground() {
        locked { background }?()
    }

    func createUplink(deviceID: String, credential: DeviceIngestCredential?) -> any Uplink {
        uplink(deviceID, key: credential?.key)
    }
}

/// An `ArtifactDownloader` that serves artifacts from memory.
final class FakeDownloader: ArtifactDownloader, @unchecked Sendable {
    private let lock = NSLock()
    private var artifacts: [String: Data] = [:]
    private var downloads = 0
    private var gate: Deferred<Void>?

    var downloadCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return downloads
    }

    func serve(_ url: String, _ data: Data) {
        lock.lock()
        artifacts[url] = data
        lock.unlock()
    }

    /// Downloads wait until [gate] completes.
    func hold(until gate: Deferred<Void>) {
        lock.lock()
        self.gate = gate
        lock.unlock()
    }

    private func begin(_ url: String) -> (Deferred<Void>?, Data?) {
        lock.lock()
        defer { lock.unlock() }
        downloads += 1
        return (gate, artifacts[url])
    }

    func download(url: String, secret: String, maxBytes: Int64, target: URL) async throws -> Int64 {
        let (gate, data) = begin(url)
        try await gate?.value()
        guard let data else { throw ArtifactDownloadError(.accessDenied, "HTTP 404") }
        guard Int64(data.count) <= maxBytes else { throw ArtifactDownloadError(.tooLarge, "too large") }
        try data.write(to: target)
        return Int64(data.count)
    }
}
