import CoreBluetooth
import Foundation
import Security
import SpotflowBleGateway

/// A reference gateway app: scans for Spotflow devices, connects to each one the user picks, and relays
/// it through a `PeripheralBridge`. Reconnects a device that drops until the user disconnects it.
/// CoreBluetooth calls it on the main queue, where the UI reads it.
final class DemoModel: NSObject, ObservableObject {
    struct Device: Identifiable {
        let id: UUID
        var name: String
        var rssi: Int
        var connection: Connection = .idle
        var attachmentState: AttachmentState?
    }

    enum Connection: String {
        case idle = "Not connected"
        case connecting = "Connecting"
        case connected = "Connected"
    }

    @Published private(set) var devices: [UUID: Device] = [:]
    @Published private(set) var report: GatewayReport?
    @Published private(set) var bluetoothState: CBManagerState = .unknown
    @Published private(set) var running = false
    @Published private(set) var error: String?
    @Published var useDeviceKeys = UserDefaults.standard.bool(forKey: "useDeviceKeys")
    @Published var ingestKey = KeychainKey.load() ?? ""

    private var central: CBCentralManager!
    private var gateway: SpotflowGateway?
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var bridges: [UUID: PeripheralBridge] = [:]
    /// Peripherals the user wants relayed; dropped ones are reconnected.
    private var wanted: Set<UUID> = []
    private var timer: Timer?

    /// Launch arguments for unattended runs (iOS puts `-key value` arguments into the defaults):
    /// `-autoStart YES` starts the gateway at launch, `-relayAll YES` relays every Spotflow device found,
    /// and `-useDeviceKeys YES` picks device-key mode.
    private let autoStart = UserDefaults.standard.bool(forKey: "autoStart")
    private let relayAll = UserDefaults.standard.bool(forKey: "relayAll")

    override init() {
        super.init()
        SpotflowLog.minLevel = .debug
        MQTTLog.installIfRequested()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    var sortedDevices: [Device] {
        devices.values.sorted { $0.name == $1.name ? $0.id.uuidString < $1.id.uuidString : $0.name < $1.name }
    }

    func start() {
        error = nil
        UserDefaults.standard.set(useDeviceKeys, forKey: "useDeviceKeys")
        if !useDeviceKeys { KeychainKey.save(ingestKey) }
        do {
            gateway = useDeviceKeys
                ? try SpotflowGateway.usingDeviceIngestKeys()
                : try SpotflowGateway(credentials: StaticIngestKey(ingestKey.trimmingCharacters(in: .whitespacesAndNewlines)))
        } catch {
            self.error = "\(error)"
            return
        }
        running = true
        scan()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        refresh()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        central.stopScan()
        for id in wanted { if let peripheral = peripherals[id] { central.cancelPeripheralConnection(peripheral) } }
        wanted.removeAll()
        gateway?.shutdown()
        gateway = nil
        running = false
        report = nil
    }

    func toggle(_ id: UUID) {
        guard let peripheral = peripherals[id] else { return }
        if wanted.contains(id) {
            wanted.remove(id)
            central.cancelPeripheralConnection(peripheral)
        } else {
            wanted.insert(id)
            devices[id]?.connection = .connecting
            central.connect(peripheral)
        }
    }

    func deviceReport(_ id: UUID) -> DeviceReport? {
        report?.devices.first { $0.peripheralID == id }
    }

    private func scan() {
        guard running, central.state == .poweredOn else { return }
        central.scanForPeripherals(withServices: [CBUUID(nsuuid: GattProfile.service)])
    }

    /// After a failed attachment (e.g. the pairing alert was not answered in time), reconnects the device
    /// a little later, which attaches it again.
    private func retry(_ id: UUID) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, self.running, self.wanted.contains(id), let peripheral = self.peripherals[id] else { return }
            self.central.cancelPeripheralConnection(peripheral)
        }
    }

    private func refresh() {
        report = gateway?.diagnosticsSnapshot()
    }

    private func attach(_ peripheral: CBPeripheral) {
        guard let gateway, let bridge = bridges[peripheral.identifier] else { return }
        do {
            let attachment = try gateway.attach(bridge.link())
            let id = peripheral.identifier
            Task { @MainActor [weak self] in
                for await state in attachment.stateUpdates {
                    self?.devices[id]?.attachmentState = state
                    if case let .ended(end) = state, end.reason == .failed { self?.retry(id) }
                }
            }
        } catch {
            self.error = "\(error)"
        }
    }
}

extension DemoModel: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        bluetoothState = central.state
        // Turning Bluetooth off disconnects every peripheral, usually without didDisconnectPeripheral.
        for bridge in bridges.values { bridge.centralDidUpdateState(central.state) }
        if central.state == .poweredOn {
            // Pending connects did not survive Bluetooth turning off either.
            for id in wanted {
                guard let peripheral = peripherals[id], peripheral.state == .disconnected else { continue }
                devices[id]?.connection = .connecting
                central.connect(peripheral)
            }
        } else {
            for id in devices.keys { devices[id]?.connection = .idle }
        }
        if autoStart && !running && central.state == .poweredOn && gateway == nil { start() }
        scan()
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? "Unnamed"
        peripherals[peripheral.identifier] = peripheral
        let isNew = devices[peripheral.identifier] == nil
        var device = devices[peripheral.identifier] ?? Device(id: peripheral.identifier, name: name, rssi: RSSI.intValue)
        device.name = name
        device.rssi = RSSI.intValue
        devices[peripheral.identifier] = device
        if relayAll && isNew && running { toggle(peripheral.identifier) }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        devices[peripheral.identifier]?.connection = .connected
        let bridge = bridges[peripheral.identifier] ?? PeripheralBridge(peripheral: peripheral, delegate: self, queue: .main)
        bridges[peripheral.identifier] = bridge
        peripheral.discoverServices([CBUUID(nsuuid: GattProfile.service)])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        devices[peripheral.identifier]?.connection = .idle
        if wanted.contains(peripheral.identifier) { central.connect(peripheral) }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        bridges[peripheral.identifier]?.peripheralDidDisconnect(error: error)
        devices[peripheral.identifier]?.connection = .idle
        // A pending connect has no timeout: iOS connects as soon as the device is back.
        if wanted.contains(peripheral.identifier) {
            devices[peripheral.identifier]?.connection = .connecting
            central.connect(peripheral)
        }
    }
}

extension DemoModel: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, peripheral.services?.contains(where: { $0.uuid == CBUUID(nsuuid: GattProfile.service) }) == true else {
            self.error = "\(peripheral.name ?? "The device") has no Spotflow service"
            return
        }
        attach(peripheral)
    }
}

/// The ingest key, kept in the Keychain.
enum KeychainKey {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "io.spotflow.gateway.demo",
        kSecAttrAccount as String: "ingest-key",
    ]

    static func load() -> String? {
        var item: CFTypeRef?
        var search = query
        search[kSecReturnData as String] = true
        guard SecItemCopyMatching(search as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ key: String) {
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = Data(key.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }
}
