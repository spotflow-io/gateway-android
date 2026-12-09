import Foundation

/// The artifact transfer of protocol 1.1: how a device downloads an OTA artifact through the gateway.
/// Requests arrive as `artifactRequest` messages, responses go back as `artifactResponse`; both are
/// ordinary framed messages, without NEEDS_ACK (the response is the acknowledgement). Integers are
/// unsigned little-endian.
///
/// ```
/// Common header:    [0] operation  [1..4] transfer ID  [5..8] request ID
/// OPEN request:     [9..10] URL length  [11] secret length  URL bytes  secret bytes (UTF-8, no terminators)
/// READ request:     [9..12] absolute offset  [13..14] byte count (1..4096)
/// CLOSE request:    [9..12] consumed offset  [13] reason (0 complete, 1 interrupted or canceled)
/// Response:         header with the request's operation | 0x80 and its IDs  [9] status
///   OPEN success:   [10..13] artifact size (positive)
///   READ success:   [10..13] absolute offset  then exactly the requested bytes
///   CLOSE success, and every error: nothing more (10 bytes)
/// ```
enum ArtifactProtocol {
    static let opOpen: UInt8 = 0x01
    static let opRead: UInt8 = 0x02
    static let opClose: UInt8 = 0x03
    private static let responseFlag: UInt8 = 0x80

    static let headerSize = 9

    /// Largest block a READ may ask for.
    static let maxRead = 4096

    /// Limits of the OPEN request's fields, from the protocol (and the OTA manifest they come from).
    static let maxURLBytes = 128
    static let maxSecretBytes = 24

    /// Response status.
    enum Status: UInt8, Sendable {
        case ok = 0
        case invalidRequest = 1
        case accessDenied = 2
        case transientFailure = 3
        case tooLarge = 4
    }

    /// What identifies a request, and so its response and its repetitions.
    struct Header: Hashable, Sendable {
        let operation: UInt8
        let transferID: UInt32
        let requestID: UInt32
    }

    enum Request: Sendable, CustomStringConvertible {
        case open(Header, url: String, secret: String)
        case read(Header, offset: UInt32, count: Int)
        case close(Header, consumed: UInt32, complete: Bool)
        /// A request with a readable header but a body that breaks the protocol: answered with an error.
        case malformed(Header, reason: String)

        var header: Header {
            switch self {
            case let .open(header, _, _), let .read(header, _, _), let .close(header, _, _), let .malformed(header, _):
                return header
            }
        }

        // Never print the URL or the secret: they authorize the download.
        var description: String {
            switch self {
            case let .open(header, _, _): return "Open(transfer \(header.transferID))"
            case let .read(header, offset, count): return "Read(transfer \(header.transferID), \(offset)+\(count))"
            case let .close(header, consumed, complete): return "Close(transfer \(header.transferID), \(consumed), complete: \(complete))"
            case let .malformed(header, reason): return "Malformed(transfer \(header.transferID): \(reason))"
            }
        }
    }

    /// Parses a reassembled request. Returns nil if not even the header can be read (such a request gets
    /// no response: there is nothing to address it with).
    static func parse(_ payload: Data) -> Request? {
        let bytes = [UInt8](payload)
        guard bytes.count >= headerSize else { return nil }
        var reader = LittleEndianReader(bytes)
        let operation = reader.u8()
        let transferID = reader.u32()
        let requestID = reader.u32()
        let header = Header(operation: operation, transferID: transferID, requestID: requestID)
        func malformed(_ reason: String) -> Request { .malformed(header, reason: reason) }
        if header.transferID == 0 { return malformed("transfer ID 0") }
        switch header.operation {
        case opOpen:
            guard reader.remaining >= 3 else { return malformed("OPEN too short") }
            let urlLength = Int(reader.u16())
            let secretLength = Int(reader.u8())
            if urlLength == 0 || urlLength > maxURLBytes { return malformed("URL length \(urlLength)") }
            if secretLength == 0 || secretLength > maxSecretBytes { return malformed("secret length \(secretLength)") }
            guard reader.remaining == urlLength + secretLength else { return malformed("OPEN length mismatch") }
            let urlBytes = reader.take(urlLength)
            let secretBytes = reader.take(secretLength)
            // A printable ASCII token: it goes into an HTTP header verbatim.
            if secretBytes.contains(where: { $0 < 0x21 || $0 > 0x7E }) { return malformed("secret is not a printable token") }
            guard let url = String(bytes: urlBytes, encoding: .utf8) else { return malformed("URL is not UTF-8") }
            return .open(header, url: url, secret: String(decoding: secretBytes, as: UTF8.self))
        case opRead:
            guard reader.remaining == 6 else { return malformed("READ length \(bytes.count)") }
            let offset = reader.u32()
            let count = Int(reader.u16())
            if count == 0 || count > maxRead { return malformed("READ count \(count)") }
            return .read(header, offset: offset, count: count)
        case opClose:
            guard reader.remaining == 5 else { return malformed("CLOSE length \(bytes.count)") }
            let consumed = reader.u32()
            let reason = reader.u8()
            guard reason <= 1 else { return malformed("CLOSE reason \(reason)") }
            return .close(header, consumed: consumed, complete: reason == 0)
        default:
            return malformed("operation \(header.operation)")
        }
    }

    /// A response with [status] and nothing more: every error, and a successful CLOSE.
    static func status(_ header: Header, _ status: Status) -> Data {
        Data(response(header, status))
    }

    /// A successful OPEN: the artifact's size.
    static func opened(_ header: Header, size: UInt32) -> Data {
        var bytes = response(header, .ok)
        appendU32(&bytes, size)
        return Data(bytes)
    }

    /// A successful READ: the block at [offset].
    static func block(_ header: Header, offset: UInt32, data: Data) -> Data {
        var bytes = response(header, .ok)
        appendU32(&bytes, offset)
        bytes.append(contentsOf: data)
        return Data(bytes)
    }

    private static func response(_ header: Header, _ status: Status) -> [UInt8] {
        var bytes: [UInt8] = [header.operation | responseFlag]
        appendU32(&bytes, header.transferID)
        appendU32(&bytes, header.requestID)
        bytes.append(status.rawValue)
        return bytes
    }

    private static func appendU32(_ bytes: inout [UInt8], _ value: UInt32) {
        for shift in stride(from: 0, to: 32, by: 8) { bytes.append(UInt8((value >> UInt32(shift)) & 0xFF)) }
    }
}

/// Reads little-endian integers from a byte array; callers check `remaining` first.
struct LittleEndianReader {
    private let bytes: [UInt8]
    private var index = 0

    init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    var remaining: Int { bytes.count - index }

    mutating func u8() -> UInt8 {
        defer { index += 1 }
        return bytes[index]
    }

    mutating func u16() -> UInt16 {
        let low = UInt16(u8())
        let high = UInt16(u8())
        return low | (high << 8)
    }

    mutating func u32() -> UInt32 {
        let low = UInt32(u16())
        let high = UInt32(u16())
        return low | (high << 16)
    }

    mutating func take(_ count: Int) -> [UInt8] {
        defer { index += count }
        return Array(bytes[index..<index + count])
    }
}
