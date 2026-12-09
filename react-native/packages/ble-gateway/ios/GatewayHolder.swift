import Foundation

/// What JS configured the gateway with. Equal configurations share one gateway.
struct GatewayConfig: Equatable, Sendable {
    /// nil: each device's GATT ingest key.
    let ingestKey: String?
    let options: GatewayOptions
}

/// The one gateway of the process. It outlives React contexts, so a JS reload configures the gateway it
/// already has and keeps uploading what is buffered.
///
/// Every gateway it creates gets an ID, which JS handles carry: a handle acts on its own gateway only,
/// never on one that replaced it (e.g. configured differently by another React context).
final class GatewayHolder: @unchecked Sendable {
    static let shared = GatewayHolder()

    private let lock = Lock()
    private var config: GatewayConfig?
    private var gateway: SpotflowGateway?
    private var id = 0

    /// The gateway with [id], while it is the current one.
    func current(_ id: Int) -> SpotflowGateway? {
        lock.withLock { id == self.id ? gateway : nil }
    }

    /// Returns the ID of the gateway for [config], creating it on first use. Another configuration shuts
    /// the previous gateway down first; its unsent data is handed over through the flash buffer if enabled.
    ///
    /// - Throws: ``GatewayError/invalidOptions(_:)`` for an option out of range.
    func configure(_ config: GatewayConfig) throws -> Int {
        try lock.withLock {
            if gateway != nil, config == self.config { return id }
            gateway?.shutdown()
            gateway = nil
            let created: SpotflowGateway
            if let key = config.ingestKey {
                created = try SpotflowGateway(credentials: StaticIngestKey(key), options: config.options)
            } else {
                created = try SpotflowGateway.usingDeviceIngestKeys(options: config.options)
            }
            self.config = config
            gateway = created
            id += 1
            return id
        }
    }

    /// Shuts the gateway with [id] down, unless another one has replaced it already.
    func shutdown(_ id: Int) {
        lock.withLock {
            guard id == self.id else { return }
            gateway?.shutdown()
            gateway = nil
            config = nil
        }
    }
}
