import Foundation

/// The Spotflow BLE gateway: relays devices over BLE connections the host app owns to the Spotflow cloud.
///
/// The host hands it each device as a ``BleLink``, with ``attach(_:)``: an adapter over a connection the
/// host holds through whatever BLE library it uses, or, for a `CBPeripheral` the host holds itself, a
/// ``PeripheralBridge``'s link.
///
/// The host decides which devices to relay and owns their connections, including reconnecting: after a
/// link drops, it attaches the device again.
///
/// Buffered data is uploaded whenever the phone is online, including after a device disconnects. When the
/// gateway uses device-provisioned keys, data left on disk by an earlier run waits for the matching key to
/// be read again. Creating a gateway does no disk or network I/O on the calling thread; create one per
/// process, and call ``shutdown()`` when done with it.
public final class SpotflowGateway: @unchecked Sendable {
    static let category = "SpotflowGateway"

    /// Rows of devices that are no longer attached, kept at most; see ``DeviceReport``.
    static let maxInactiveRows = 64

    private final class Session: @unchecked Sendable {
        let attachment: Attachment
        var task: Task<Void, Never>?
        var requestedEnd: AttachmentEnd.Reason?

        init(attachment: Attachment) {
            self.attachment = attachment
        }
    }

    private let platform: any GatewayPlatform
    private let clock: any GatewayClock
    private let deviceKeyQueueID: (@Sendable (String, String) throws -> String)?
    /// Runs everything the gateway starts in the background; cancelled by ``shutdown()``.
    private let scope = TaskBag()
    private let lock = Lock(recursive: true)
    private var shutDown = false
    /// Includes retiring sessions, so even a burst of replacements cannot overtake their cleanup.
    private var sessions: [UUID: [Session]] = [:]
    /// The tracked peripherals, in the order they were first attached.
    private var tracked: [UUID: DeviceDiagnostics] = [:]
    private var trackedOrder: [UUID] = []
    /// Counts attachments that ended, to order the rows of devices no longer attached.
    private var endedCount: Int64 = 0
    /// The line each peripheral's link calls wait in (see `LinkConnection`). Held weakly: a line lives as
    /// long as a connection or a call in it does, and a new one is just as good once it is gone.
    private var callLines: [UUID: CallLine] = [:]

    private final class CallLine {
        weak var calls: AsyncMutex?

        init(_ calls: AsyncMutex) {
            self.calls = calls
        }
    }

    /// One RAM and one flash budget shared by every device (see `BufferPool`).
    private let buffers: BufferPool
    /// OTA artifacts downloaded for the devices, shared by all of them; nil with OTA off.
    private let artifacts: ArtifactCache?
    private var links: CloudLinkRegistry!

    /// A gateway that authenticates every device with the key [credentials] supplies.
    ///
    /// - Parameters:
    ///   - credentials: e.g. ``StaticIngestKey``, or a provider of per-device keys or rotation.
    ///   - options: where to upload, how much to buffer, OTA; see ``GatewayOptions``.
    /// - Throws: ``GatewayError/invalidOptions(_:)`` if an option is out of range.
    public convenience init(credentials: any CredentialsProvider, options: GatewayOptions = .default) throws {
        try options.validate()
        let platform = ApplePlatform(credentials: credentials, mqttConfig: MqttConfig(endpoint: options.endpoint))
        self.init(options: options, platform: platform, clock: SystemClock(), deviceKeyQueueID: nil)
    }

    /// A gateway that uses the optional Ingest Key GATT characteristic of each device as the only
    /// credential source. A missing, unreadable or invalid key fails the attachment. After a process
    /// restart, queued data waits until a device attaches with the same ID and key at the same endpoint.
    ///
    /// - Throws: ``GatewayError/invalidOptions(_:)`` if an option is out of range.
    public static func usingDeviceIngestKeys(options: GatewayOptions = .default) throws -> SpotflowGateway {
        try options.validate()
        let platform = ApplePlatform(credentials: nil, mqttConfig: MqttConfig(endpoint: options.endpoint))
        let queueIDs = DeviceKeyQueueIds(endpoint: options.endpoint)
        return SpotflowGateway(options: options, platform: platform, clock: SystemClock()) { deviceID, key in
            try queueIDs.queueID(deviceID: deviceID, ingestKey: key)
        }
    }

    init(
        options: GatewayOptions,
        platform: any GatewayPlatform,
        clock: any GatewayClock,
        deviceKeyQueueID: (@Sendable (String, String) throws -> String)?
    ) {
        self.platform = platform
        self.clock = clock
        self.deviceKeyQueueID = deviceKeyQueueID
        let store = MessageStore.acquire(directory: options.storageDirectory ?? Self.defaultStorageDirectory, maxBytes: options.flashBufferBytes)
        let pool = BufferPool(store: store, ramMaxBytes: options.ramBufferBytes, flashMaxBytes: options.flashBufferBytes) {
            MessageStore.release(store)
        }
        buffers = pool
        artifacts = options.otaEnabled
            ? ArtifactCache(root: platform.artifactDirectory, downloader: platform.artifactDownloader, maxArtifactBytes: options.otaMaxArtifactBytes)
            : nil
        let registry = CloudLinkRegistry(scope: scope, clock: clock) { deviceID, diagnostics, credential in
            let queueID = credential?.queueID ?? MessageStore.suppliedKeyQueue(deviceID)
            return CloudLink(
                deviceID: deviceID,
                buffer: try pool.open(queueID),
                uplink: platform.createUplink(deviceID: deviceID, credential: credential),
                diagnostics: diagnostics,
                online: platform.online,
                clock: clock
            )
        }
        links = registry
        platform.start(
            onBluetoothOff: { [weak self] in self?.handleBluetoothOff() },
            onBackground: { registry.persistAll() }
        )
        // Upload buffers left on disk by an earlier run (e.g. the app was killed during an outage) even if
        // those devices never come back. This runs once right away (which is also what opens the flash
        // store, here rather than on the thread that created the gateway) and again whenever a gateway
        // that was shut down hands its data over: a restarted gateway overlaps with the previous one.
        let handoffs = pool.handoffs
        let recoverStored = deviceKeyQueueID == nil
        scope.spawn {
            for await _ in handoffs.updates() {
                Self.recoverStoredBuffers(pool, registry, recoverStored)
            }
        }
    }

    deinit {
        shutdown()
    }

    private static var defaultStorageDirectory: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return support.appendingPathComponent("io.spotflow.ble", isDirectory: true)
    }

    private static func recoverStoredBuffers(_ buffers: BufferPool, _ links: CloudLinkRegistry, _ recover: Bool) {
        let stored = buffers.storedQueueIDs()
        // Device-key queues are opened by an attachment with matching credentials, never recovered under
        // configured credentials. The store is still read in device mode, to initialize usage counters.
        guard recover else { return }
        for deviceID in stored.compactMap(MessageStore.suppliedKeyDeviceID) {
            do {
                try links.recover(deviceID)
            } catch {
                Log.w(category, "cannot upload the stored buffer of \(deviceID): \(describe(error))")
            }
        }
    }

    /// Current diagnostics, built on demand from memory. Does not perform BLE, network or disk I/O.
    public func diagnosticsSnapshot() -> GatewayReport {
        let devices = lock.withLock { trackedOrder.compactMap { tracked[$0] } }
        return GatewayReport(devices: devices.map { $0.snapshot() }, bufferUsage: buffers.usageSnapshot())
    }

    /// Turning Bluetooth off drops every link, often without a disconnect callback, which would leave
    /// sessions parked forever: end them here.
    func handleBluetoothOff() {
        lock.withLock {
            for session in sessions.values.flatMap({ $0 }) { end(session, .disconnected) }
        }
    }

    /// Relays the device behind [link], a BLE connection the host app owns. Returns at once: the session
    /// runs in the background, reports through ``Attachment/state``, and ends when the link drops, a call
    /// to the link fails or times out, or the host detaches it; ``Attachment/awaitEnd()`` says which. The
    /// host attaches a fresh link after it reconnects.
    ///
    /// Attaching a peripheral that is already relayed replaces that session; the new one starts once the
    /// previous one has attempted to turn the stream off and released its cloud link. A link of another
    /// peripheral that reports a device ID already relayed ends with ``DeviceError/Kind/duplicateDevice``.
    ///
    /// To select devices by ID, use ``GattProfile/readDeviceID(_:)`` before attaching.
    ///
    /// - Throws: ``GatewayError/shutDown`` if this gateway has been shut down.
    public func attach(_ link: any BleLink) throws -> Attachment {
        let attachment = try startAttached(LinkConnection(link: link, clock: clock, calls: callLine(link.peripheralID)))
        // The app holds a connection, so it may use Bluetooth: the platform can watch it now if it could not
        // when the gateway was created.
        platform.bluetoothInUse()
        return attachment
    }

    private func callLine(_ peripheralID: UUID) -> AsyncMutex {
        lock.withLock {
            if let calls = callLines[peripheralID]?.calls { return calls }
            callLines = callLines.filter { $0.value.calls != nil }
            let calls = AsyncMutex()
            callLines[peripheralID] = CallLine(calls)
            return calls
        }
    }

    func startAttached(_ connection: any BleConnection) throws -> Attachment {
        try lock.withLock {
            guard !shutDown else { throw GatewayError.shutDown }
            let peripheralID = connection.peripheralID
            let attachment = Attachment(peripheralID: peripheralID) { [weak self] in self?.detach($0) }
            let session = Session(attachment: attachment)
            let previous = sessions[peripheralID] ?? []
            let diagnostics: DeviceDiagnostics
            if let existing = tracked[peripheralID] {
                diagnostics = existing
                diagnostics.update { $0.attachment = attachment }
            } else {
                diagnostics = DeviceDiagnostics(attachment: attachment)
                tracked[peripheralID] = diagnostics
                trackedOrder.append(peripheralID)
            }
            let run = GatewaySession(
                connection: connection,
                links: links,
                attachment: attachment,
                diagnostics: diagnostics,
                artifacts: artifacts,
                deviceKeyQueueID: deviceKeyQueueID
            )
            let previousTasks = previous.compactMap(\.task)
            // Created under the lock, which the end of the task takes too: it cannot finish before it is
            // registered here.
            let task = Task { [weak self] in
                for earlier in previousTasks { await earlier.value }
                var outcome: AttachmentEnd?
                if !Task.isCancelled {
                    do {
                        try await run.run()
                        outcome = AttachmentEnd(.disconnected)
                    } catch is CancellationError {
                        // Normal teardown, not an error.
                    } catch {
                        if connection.linkLost {
                            outcome = AttachmentEnd(.disconnected)
                        } else {
                            Log.w(Self.category, "session for \(peripheralID) failed: \(describe(error))")
                            outcome = AttachmentEnd(.failed, error: Self.deviceError(error))
                        }
                    }
                }
                let result = self?.sessionEnded(session, peripheralID: peripheralID, outcome: outcome)
                    ?? session.requestedEnd.map { AttachmentEnd($0) } ?? outcome ?? AttachmentEnd(.detached)
                attachment.finish(result)
            }
            session.task = task
            sessions[peripheralID, default: []].append(session)
            if let last = previous.last { end(last, .replaced) }
            return attachment
        }
    }

    private func sessionEnded(_ session: Session, peripheralID: UUID, outcome: AttachmentEnd?) -> AttachmentEnd {
        lock.withLock {
            let result = session.requestedEnd.map { AttachmentEnd($0) } ?? outcome ?? AttachmentEnd(.detached)
            sessions[peripheralID]?.removeAll { $0 === session }
            if sessions[peripheralID]?.isEmpty == true { sessions.removeValue(forKey: peripheralID) }
            if !hasAttachment(peripheralID), let row = tracked[peripheralID] {
                endedCount += 1
                let order = endedCount
                row.update { $0.endedOrder = order }
            }
            pruneInactive()
            return result
        }
    }

    /// Must hold the lock. The first requested end reason wins.
    private func end(_ session: Session, _ reason: AttachmentEnd.Reason) {
        if session.requestedEnd == nil { session.requestedEnd = reason }
        session.task?.cancel()
    }

    private func hasAttachment(_ peripheralID: UUID) -> Bool {
        lock.withLock { !(sessions[peripheralID]?.isEmpty ?? true) }
    }

    /// Ends [attachment], unless a newer one has replaced it, which keeps running.
    private func detach(_ attachment: Attachment) {
        lock.withLock {
            guard let session = sessions[attachment.peripheralID]?.last,
                  session.attachment === attachment, session.requestedEnd == nil else { return }
            tracked.removeValue(forKey: attachment.peripheralID)
            trackedOrder.removeAll { $0 == attachment.peripheralID }
            end(session, .detached)
        }
    }

    /// Keeps the rows of devices no longer attached to `maxInactiveRows`, dropping those whose
    /// attachments ended first. Must hold the lock.
    private func pruneInactive() {
        let inactive = trackedOrder.filter { !hasAttachment($0) }
        guard inactive.count > Self.maxInactiveRows else { return }
        let dropped = inactive.sorted { (tracked[$0]?.endedOrder ?? 0) < (tracked[$1]?.endedOrder ?? 0) }
            .prefix(inactive.count - Self.maxInactiveRows)
        for id in dropped {
            tracked.removeValue(forKey: id)
            trackedOrder.removeAll { $0 == id }
        }
    }

    /// Requests shutdown and returns immediately. Attachments end as ``AttachmentEnd/Reason/detached``.
    /// Resources are released and unsent data is handed off to the flash tier (if configured) in the
    /// background. This does not wait for cloud delivery. This gateway accepts no new attachments.
    public func shutdown() {
        let first = lock.withLock { () -> Bool in
            if shutDown { return false }
            shutDown = true
            for session in sessions.values.flatMap({ $0 }) { end(session, .detached) }
            return true
        }
        guard first else { return }
        scope.cancelAll()
        platform.stop()
        artifacts?.clear()
        // The flash store closes once every link has flushed and closed its buffer.
        buffers.shutdown()
    }

    static func deviceError(_ error: any Error) -> DeviceError {
        switch error {
        case let error as PairingLostError:
            return DeviceError(.pairingRequired, error.description, attStatus: error.attStatus)
        case let error as MqttAuthError:
            return DeviceError(.authRejected, error.description)
        case let error as DeviceIngestKeyError:
            return DeviceError(.deviceIngestKey, error.description, attStatus: error.attStatus)
        case let error as DuplicateDeviceError:
            return DeviceError(.duplicateDevice, error.description)
        case let error as BleLinkError:
            if error.pairingLost { return DeviceError(.pairingRequired, error.message, attStatus: error.attStatus) }
            let kind: DeviceError.Kind = error.attStatus.map(LinkConnection.needsPairing) == true ? .pairingRequired : .bluetooth
            return DeviceError(kind, error.message, attStatus: error.attStatus)
        default:
            return DeviceError(.bluetooth, describe(error))
        }
    }
}
