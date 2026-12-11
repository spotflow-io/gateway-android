import CoreBluetooth
import Foundation

/// Supplies ``BleLink``s over a `CBPeripheral` the app holds itself, for ``SpotflowGateway/attach(_:)``.
///
/// ```swift
/// let bridge = PeripheralBridge(peripheral: peripheral, delegate: myPeripheralDelegate, queue: centralQueue)
/// // Once connected and the Spotflow service is discovered:
/// let attachment = try gateway.attach(bridge.link())
///
/// // In the app's CBCentralManagerDelegate:
/// func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
///     bridges[peripheral.identifier]?.peripheralDidDisconnect(error: error)
/// }
///
/// func centralManagerDidUpdateState(_ central: CBCentralManager) {
///     for bridge in bridges.values { bridge.centralDidUpdateState(central.state) }
/// }
/// ```
///
/// ## Host contract
/// 1. The bridge becomes the peripheral's delegate. It passes every event on to [delegate] once it has
///    seen it, as CoreBluetooth would have delivered it, the gateway's own too (notifications and results on
///    the Spotflow characteristics), which the app can ignore. Keep the bridge alive while it is in use:
///    `CBPeripheral` holds its delegate weakly. Set the peripheral's delegate only through the bridge.
/// 2. CoreBluetooth matches results to operations by characteristic. Run the app's own operations inside
///    ``runExclusive(_:)`` while attached, which serializes them with the gateway's, and keep them short: a
///    gateway operation has 10 s, counted from when it is issued, so also while it waits for the app's.
/// 3. The app owns connecting, discovery of the Spotflow service and reconnecting. It forwards the
///    central's disconnect callback to ``peripheralDidDisconnect(error:)`` and its state changes to
///    ``centralDidUpdateState(_:)``: iOS usually reports no disconnect when Bluetooth turns off, and an
///    operation pending then would never finish. After reconnecting, it attaches a fresh ``link()``. The
///    bridge discovers the service's characteristics itself if the app has not.
/// 4. Writes without response are flow-controlled: each frame waits for `canSendWriteWithoutResponse`.
public final class PeripheralBridge: NSObject, CBPeripheralDelegate, @unchecked Sendable {
    public let peripheral: CBPeripheral

    /// Receives every peripheral event after the bridge.
    public weak var delegate: (any CBPeripheralDelegate)?

    /// The queue the app's `CBCentralManager` delivers events on; the bridge issues its operations there.
    private let queue: DispatchQueue
    private let lock = Lock()
    /// One GATT operation at a time, the gateway's and the app's (``runExclusive(_:)``).
    private let operations = AsyncMutex()
    private var connection = Connection()
    private var pending: PendingOperation?
    private var subscriptions: [CBUUID: Subscription] = [:]
    private let readyToSend = Signal()

    /// One connection of the peripheral; links of a dropped connection stay dropped.
    fileprivate final class Connection: Sendable {
        let down = Deferred<Void>()
    }

    private enum OperationKind {
        case read, notify, discover
    }

    private final class PendingOperation: @unchecked Sendable {
        let kind: OperationKind
        let uuid: CBUUID
        let result = Deferred<Data>()

        init(kind: OperationKind, uuid: CBUUID) {
            self.kind = kind
            self.uuid = uuid
        }
    }

    private struct Subscription {
        let connection: Connection
        let listener: any NotificationListener
    }

    /// - Parameters:
    ///   - peripheral: the peripheral; the bridge becomes its delegate.
    ///   - delegate: receives every event after the bridge.
    ///   - queue: the queue of the `CBCentralManager` the peripheral belongs to (main if it was created with
    ///     a nil queue).
    public init(peripheral: CBPeripheral, delegate: (any CBPeripheralDelegate)? = nil, queue: DispatchQueue = .main) {
        self.peripheral = peripheral
        self.delegate = delegate
        self.queue = queue
        super.init()
        queue.setSpecific(key: Self.queueKey, value: ObjectIdentifier(queue))
        peripheral.delegate = self
    }

    /// A link over the current connection. Call once it is connected and the Spotflow service has been
    /// discovered; after a reconnect, call again for a fresh one. A link of a peripheral that is not
    /// connected is down from the start.
    public func link() -> any BleLink {
        // A connection the peripheral no longer has ended, whether or not the app said so.
        let connected = onQueue { $0.state == .connected }
        if !connected { connectionEnded() }
        let current = lock.withLock { () -> Connection in
            if connected && connection.down.isCompleted { connection = Connection() }
            return connection
        }
        return BridgeLink(bridge: self, connection: current, peripheralID: peripheral.identifier)
    }

    /// Call from `centralManager(_:didDisconnectPeripheral:error:)` (and its reconnecting variant): every
    /// link of the connection drops, and pending operations fail.
    public func peripheralDidDisconnect(error: (any Error)? = nil) {
        connectionEnded()
    }

    /// Call from `centralManagerDidUpdateState(_:)` with the central's state. Any state but `.poweredOn`
    /// ends the connection like ``peripheralDidDisconnect(error:)``: when Bluetooth turns off, iOS usually
    /// does not report each peripheral's disconnect.
    public func centralDidUpdateState(_ state: CBManagerState) {
        if state != .poweredOn { connectionEnded() }
    }

    /// Drops the links of the current connection, or of [ended] only if it is still the current one, and
    /// fails the pending operation.
    private func connectionEnded(_ ended: Connection? = nil) {
        let dropped = lock.withLock { () -> (connection: Connection, operation: PendingOperation?)? in
            if let ended, ended !== connection { return nil }
            subscriptions = subscriptions.filter { $0.value.connection !== connection }
            defer { pending = nil }
            return (connection: connection, operation: pending)
        }
        guard let dropped else { return }
        dropped.connection.down.complete(())
        dropped.operation?.result.fail(BleLinkError(message: "device disconnected"))
        readyToSend.notify()
    }

    /// Runs the app's own GATT operations, one at a time with the gateway's. Keep [body] short.
    public func runExclusive<T: Sendable>(_ body: @Sendable (CBPeripheral) async throws -> T) async throws -> T {
        try await operations.withLock { try await body(peripheral) }
    }

    // MARK: - Operations

    fileprivate var maxWritePayloadBytes: Int {
        min(max(peripheral.maximumWriteValueLength(for: .withoutResponse), FrameCodec.minFrameBytes), FrameCodec.maxFrameBytes)
    }

    fileprivate func read(_ ref: GattRef, on connection: Connection) async throws -> Data {
        try await run(on: connection) { [self] in
            let characteristic = try await self.characteristic(ref, on: connection)
            return try await operation(.read, characteristic, on: connection) { peripheral in
                peripheral.readValue(for: characteristic)
            }
        }
    }

    fileprivate func writeWithoutResponse(_ ref: GattRef, frames: [Data], on connection: Connection) async throws {
        _ = try await run(on: connection) { [self] in
            let characteristic = try await self.characteristic(ref, on: connection)
            for frame in frames {
                // Written only when CoreBluetooth has room: it drops writes it has no room for.
                while true {
                    if connection.down.isCompleted { throw BleLinkError(message: "device disconnected") }
                    let written = onQueue { peripheral -> Bool in
                        guard peripheral.canSendWriteWithoutResponse else { return false }
                        peripheral.writeValue(frame, for: characteristic, type: .withoutResponse)
                        return true
                    }
                    if written { break }
                    try await waitUntilReadyToSend(connection)
                }
            }
            return Data()
        }
    }

    fileprivate func enableNotifications(_ ref: GattRef, listener: any NotificationListener, on connection: Connection) async throws {
        _ = try await run(on: connection) { [self] in
            let characteristic = try await self.characteristic(ref, on: connection)
            // Before the CCCD write, so no early value is missed.
            lock.withLock { subscriptions[characteristic.uuid] = Subscription(connection: connection, listener: listener) }
            do {
                return try await operation(.notify, characteristic, on: connection) { peripheral in
                    peripheral.setNotifyValue(true, for: characteristic)
                }
            } catch {
                lock.withLock {
                    if subscriptions[characteristic.uuid]?.connection === connection { subscriptions.removeValue(forKey: characteristic.uuid) }
                }
                throw error
            }
        }
    }

    fileprivate func disableNotifications(_ ref: GattRef, on connection: Connection) async throws {
        _ = try await run(on: connection) { [self] in
            let characteristic = try await self.characteristic(ref, on: connection)
            defer {
                lock.withLock {
                    if subscriptions[characteristic.uuid]?.connection === connection { subscriptions.removeValue(forKey: characteristic.uuid) }
                }
            }
            guard onQueue({ _ in characteristic.isNotifying }) else { return Data() }
            return try await operation(.notify, characteristic, on: connection) { peripheral in
                peripheral.setNotifyValue(false, for: characteristic)
            }
        }
    }

    /// Runs [body] as one operation of the queue, in a task of its own: an operation the caller stopped
    /// waiting for still holds the queue until it settles or the link drops. Takes its place in the queue
    /// before anything suspends, so operations run in the order they were issued.
    private func run(on connection: Connection, _ body: @escaping @Sendable () async throws -> Data) async throws -> Data {
        // A peripheral that is no longer connected has ended the connection, whether or not the app said
        // so: an operation pending on it would never finish, and would hold the queue.
        if !onQueue({ $0.state == .connected }) { connectionEnded(connection) }
        let result = Deferred<Data>()
        operations.enqueue {
            do {
                if connection.down.isCompleted { throw BleLinkError(message: "device disconnected") }
                result.complete(try await body())
            } catch let error as BleLinkError {
                result.fail(error)
            } catch {
                result.fail(BleLinkError(error))
            }
        }
        return try await result.value()
    }

    /// Issues one operation that a delegate callback completes, and waits for that callback (or the link
    /// to drop).
    private func operation(
        _ kind: OperationKind,
        _ characteristic: CBCharacteristic,
        on connection: Connection,
        _ issue: (CBPeripheral) -> Void
    ) async throws -> Data {
        let pending = PendingOperation(kind: kind, uuid: characteristic.uuid)
        lock.withLock { self.pending = pending }
        defer { lock.withLock { if self.pending === pending { self.pending = nil } } }
        if connection.down.isCompleted { throw BleLinkError(message: "device disconnected") }
        onQueue { issue($0) }
        guard try await firstCompleted(pending.result, connection.down) else {
            throw BleLinkError(message: "device disconnected")
        }
        return try await pending.result.value()
    }

    /// The characteristic behind [ref], discovering the service's characteristics if the app has not.
    private func characteristic(_ ref: GattRef, on connection: Connection) async throws -> CBCharacteristic {
        let serviceUUID = CBUUID(nsuuid: ref.service)
        let characteristicUUID = CBUUID(nsuuid: ref.characteristic)
        guard let service = onQueue({ $0.services?.first { $0.uuid == serviceUUID } }) else {
            throw BleLinkError(message: "\(GattProfile.name(ref.service)) not discovered")
        }
        func find() -> CBCharacteristic? {
            onQueue { _ in service.characteristics?.first { $0.uuid == characteristicUUID } }
        }
        if let found = find() { return found }
        let discovery = PendingOperation(kind: .discover, uuid: serviceUUID)
        lock.withLock { pending = discovery }
        defer { lock.withLock { if pending === discovery { pending = nil } } }
        onQueue { $0.discoverCharacteristics(nil, for: service) }
        guard try await firstCompleted(discovery.result, connection.down) else {
            throw BleLinkError(message: "device disconnected")
        }
        _ = try await discovery.result.value()
        guard let found = find() else { throw BleLinkError(message: "\(GattProfile.name(ref.characteristic)) not found") }
        return found
    }

    private func waitUntilReadyToSend(_ connection: Connection) async throws {
        let readyToSend = self.readyToSend
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await readyToSend.wait() }
            group.addTask { await connection.down.join() }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
    }

    /// Runs [body] with the peripheral on the central's queue.
    private func onQueue<T>(_ body: (CBPeripheral) -> T) -> T {
        if DispatchQueue.getSpecific(key: Self.queueKey) == ObjectIdentifier(queue) { return body(peripheral) }
        return queue.sync { body(peripheral) }
    }

    private static let queueKey = DispatchSpecificKey<ObjectIdentifier>()

    // MARK: - CBPeripheralDelegate

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: (any Error)?) {
        let operation = lock.withLock { pending?.kind == .discover && pending?.uuid == service.uuid ? pending : nil }
        if let operation {
            if let error { operation.result.fail(BleLinkError(error, operation: "discover characteristics")) } else { operation.result.complete(Data()) }
        }
        delegate?.peripheral?(peripheral, didDiscoverCharacteristicsFor: service, error: error)
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: (any Error)?) {
        let uuid = characteristic.uuid
        let (operation, subscription) = lock.withLock { () -> (PendingOperation?, Subscription?) in
            let operation = pending?.kind == .read && pending?.uuid == uuid ? pending : nil
            return (operation, operation == nil ? subscriptions[uuid] : nil)
        }
        let value = characteristic.value ?? Data()
        if let operation {
            if let error { operation.result.fail(BleLinkError(error)) } else { operation.result.complete(value) }
        } else if let subscription {
            if let error { subscription.listener.onError(BleLinkError(error)) } else { subscription.listener.onValue(value) }
        }
        delegate?.peripheral?(peripheral, didUpdateValueFor: characteristic, error: error)
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: (any Error)?) {
        let operation = lock.withLock { pending?.kind == .notify && pending?.uuid == characteristic.uuid ? pending : nil }
        if let operation {
            if let error { operation.result.fail(BleLinkError(error)) } else { operation.result.complete(Data()) }
        }
        delegate?.peripheral?(peripheral, didUpdateNotificationStateFor: characteristic, error: error)
    }

    public func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        readyToSend.notify()
        delegate?.peripheralIsReady?(toSendWriteWithoutResponse: peripheral)
    }

    // Every other delegate method goes straight to the app's delegate. Implemented one by one rather than
    // forwarded through the Objective-C runtime: CoreBluetooth checks which methods its delegate implements
    // when the delegate is set, so a forwarded method would be missed if `delegate` was set later, or sent
    // nowhere (an unrecognized selector) once the app's delegate was gone.

    public func peripheralDidUpdateName(_ peripheral: CBPeripheral) {
        delegate?.peripheralDidUpdateName?(peripheral)
    }

    public func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        delegate?.peripheral?(peripheral, didModifyServices: invalidatedServices)
    }

    public func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: (any Error)?) {
        delegate?.peripheral?(peripheral, didReadRSSI: RSSI, error: error)
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: (any Error)?) {
        delegate?.peripheral?(peripheral, didDiscoverServices: error)
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverIncludedServicesFor service: CBService, error: (any Error)?) {
        delegate?.peripheral?(peripheral, didDiscoverIncludedServicesFor: service, error: error)
    }

    public func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: (any Error)?) {
        delegate?.peripheral?(peripheral, didWriteValueFor: characteristic, error: error)
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverDescriptorsFor characteristic: CBCharacteristic, error: (any Error)?) {
        delegate?.peripheral?(peripheral, didDiscoverDescriptorsFor: characteristic, error: error)
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor descriptor: CBDescriptor, error: (any Error)?) {
        delegate?.peripheral?(peripheral, didUpdateValueFor: descriptor, error: error)
    }

    public func peripheral(_ peripheral: CBPeripheral, didWriteValueFor descriptor: CBDescriptor, error: (any Error)?) {
        delegate?.peripheral?(peripheral, didWriteValueFor: descriptor, error: error)
    }

    public func peripheral(_ peripheral: CBPeripheral, didOpen channel: CBL2CAPChannel?, error: (any Error)?) {
        delegate?.peripheral?(peripheral, didOpen: channel, error: error)
    }
}

/// A link over one connection of a bridged peripheral.
private final class BridgeLink: BleLink, @unchecked Sendable {
    let peripheralID: UUID
    private let bridge: PeripheralBridge
    private let connection: PeripheralBridge.Connection

    init(bridge: PeripheralBridge, connection: PeripheralBridge.Connection, peripheralID: UUID) {
        self.bridge = bridge
        self.connection = connection
        self.peripheralID = peripheralID
    }

    var maxWritePayloadBytes: Int { bridge.maxWritePayloadBytes }

    func awaitDisconnect() async {
        await connection.down.join()
    }

    func read(_ ref: GattRef) async throws -> Data {
        try await bridge.read(ref, on: connection)
    }

    func writeWithoutResponse(_ ref: GattRef, frames: [Data]) async throws {
        try await bridge.writeWithoutResponse(ref, frames: frames, on: connection)
    }

    func enableNotifications(_ ref: GattRef, listener: any NotificationListener) async throws {
        try await bridge.enableNotifications(ref, listener: listener, on: connection)
    }

    func disableNotifications(_ ref: GattRef) async throws {
        try await bridge.disableNotifications(ref, on: connection)
    }
}
