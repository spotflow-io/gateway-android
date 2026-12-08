import CryptoKit
import Foundation
import Security

/// Resolves a device-key queue in the flash buffer without storing the device's credential, or an
/// unkeyed hash of it: an HMAC-SHA256 under a random key of this installation, kept in the Keychain.
struct DeviceKeyQueueIds: Sendable {
    private let endpoint: CloudEndpoint
    private let localKey: @Sendable () throws -> SymmetricKey

    init(endpoint: CloudEndpoint, localKey: @escaping @Sendable () throws -> SymmetricKey = DeviceKeyQueueIds.loadOrCreateLocalKey) {
        self.endpoint = endpoint
        self.localKey = localKey
    }

    func queueID(deviceID: String, ingestKey: String) throws -> String {
        var hmac = HMAC<SHA256>(key: try localKey())
        for part in [endpoint.host, String(endpoint.port), deviceID, ingestKey] {
            var bytes = Array(part.utf8)
            defer { for index in bytes.indices { bytes[index] = 0 } }
            let length = UInt32(bytes.count)
            hmac.update(data: [UInt8(length >> 24), UInt8((length >> 16) & 0xFF), UInt8((length >> 8) & 0xFF), UInt8(length & 0xFF)])
            hmac.update(data: bytes)
        }
        let mac = hmac.finalize().map { String(format: "%02x", $0) }.joined()
        return MessageStore.deviceKeyQueue(mac)
    }

    private static let service = "io.spotflow.ble.device-key-queue.v1"
    private static let account = "hmac-sha256"
    private static let keyLock = Lock()

    /// This installation's HMAC key: created on first use and kept in the Keychain, on this device only.
    static func loadOrCreateLocalKey() throws -> SymmetricKey {
        try keyLock.withLock {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecReturnData as String: true,
            ]
            var item: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &item)
            if status == errSecSuccess, let data = item as? Data, data.count == 32 {
                return SymmetricKey(data: data)
            }
            guard status == errSecItemNotFound else { throw KeychainError(status: status) }

            var bytes = [UInt8](repeating: 0, count: 32)
            let random = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            guard random == errSecSuccess else { throw KeychainError(status: random) }
            let add: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                kSecValueData as String: Data(bytes),
            ]
            let added = SecItemAdd(add as CFDictionary, nil)
            guard added == errSecSuccess else { throw KeychainError(status: added) }
            return SymmetricKey(data: bytes)
        }
    }

    private struct KeychainError: Error, CustomStringConvertible {
        let status: OSStatus
        var description: String { "Keychain error \(status)" }
    }
}

/// In-memory credential for one device attachment and its uplink, never included in diagnostics.
struct DeviceIngestCredential: Sendable {
    let key: String
    let queueID: String
}
