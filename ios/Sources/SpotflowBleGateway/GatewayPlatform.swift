import CoreBluetooth
import Foundation
import Network
#if canImport(UIKit)
import UIKit
#endif

/// Everything `SpotflowGateway` needs from the system and from the network, behind one seam: Bluetooth,
/// connectivity, the app's lifecycle, and the MQTT client. The gateway's own logic sits on top of it and
/// is tested against a fake.
protocol GatewayPlatform: AnyObject, Sendable {
    /// Whether the phone has a network. Stays true if that cannot be observed.
    var online: StateCell<Bool> { get }

    /// Starts watching Bluetooth, the network and the app's lifecycle.
    func start(onBluetoothOff: @escaping @Sendable () -> Void, onBackground: @escaping @Sendable () -> Void)

    func stop()

    func createUplink(deviceID: String, credential: DeviceIngestCredential?) -> any Uplink

    /// Downloads OTA artifacts.
    var artifactDownloader: any ArtifactDownloader { get }

    /// Where OTA artifacts are kept between reads.
    var artifactDirectory: URL { get }
}

/// The gateway's platform on iOS (and macOS, for tests).
final class ApplePlatform: NSObject, GatewayPlatform, CBCentralManagerDelegate, @unchecked Sendable {
    let online = StateCell(true)
    let artifactDownloader: any ArtifactDownloader = HTTPArtifactDownloader()

    private let credentials: (any CredentialsProvider)?
    private let mqttConfig: MqttConfig
    private let queue = DispatchQueue(label: "io.spotflow.ble.platform")
    private let lock = Lock()
    private var pathMonitor: NWPathMonitor?
    private var central: CBCentralManager?
    private var onBluetoothOff: (@Sendable () -> Void)?
    private var backgroundObserver: (any NSObjectProtocol)?

    init(credentials: (any CredentialsProvider)?, mqttConfig: MqttConfig) {
        self.credentials = credentials
        self.mqttConfig = mqttConfig
    }

    var artifactDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent("io.spotflow.ble/ota", isDirectory: true)
    }

    func start(onBluetoothOff: @escaping @Sendable () -> Void, onBackground: @escaping @Sendable () -> Void) {
        lock.withLock {
            guard pathMonitor == nil else { return }
            self.onBluetoothOff = onBluetoothOff

            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] path in
                self?.online.value = path.status == .satisfied
            }
            monitor.start(queue: queue)
            pathMonitor = monitor

            // Turning Bluetooth off does not reliably report a disconnect for each peripheral, which would
            // leave sessions parked forever: watch the radio, so the gateway can end them. Only when the
            // app may use Bluetooth already, so that creating a gateway never prompts for it.
            if CBCentralManager.authorization == .allowedAlways {
                central = CBCentralManager(delegate: self, queue: queue, options: [CBCentralManagerOptionShowPowerAlertKey: false])
            }

            #if canImport(UIKit) && !os(watchOS)
            // iOS may terminate a suspended app without warning: write what is only in RAM to flash first.
            backgroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil
            ) { _ in onBackground() }
            #endif
        }
    }

    func stop() {
        let (monitor, observer) = lock.withLock { () -> (NWPathMonitor?, (any NSObjectProtocol)?) in
            defer {
                pathMonitor = nil
                central?.delegate = nil
                central = nil
                onBluetoothOff = nil
                backgroundObserver = nil
            }
            return (pathMonitor, backgroundObserver)
        }
        monitor?.cancel()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        online.value = true
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOff, .resetting, .unauthorized, .unsupported:
            lock.withLock { onBluetoothOff }?()
        default:
            break
        }
    }

    func createUplink(deviceID: String, credential: DeviceIngestCredential?) -> any Uplink {
        let provider: any CredentialsProvider
        if let credential {
            provider = StaticIngestKey(credential.key)
        } else if let credentials {
            provider = credentials
        } else {
            provider = NoCredentials()
        }
        return MqttUplink(deviceID: deviceID, credentials: provider, config: mqttConfig)
    }
}

/// Device-key mode without the device's key: never connects.
private struct NoCredentials: CredentialsProvider {
    func ingestKey(deviceID: String) async throws -> String {
        throw IllegalStateError("no ingest key for \(deviceID)")
    }
}
