import Foundation
import Network

/// A minimal MQTT 5 broker on a local TCP port, scripted by a test: what it answers to CONNECT, to each
/// PUBLISH and SUBSCRIBE, and what it sends or does on its own. One client at a time.
final class ScriptedBroker: @unchecked Sendable {
    enum PublishAnswer: Sendable {
        case ack
        case refuse(UInt8)
        case ignore
        case disconnect(UInt8)
        case close
    }

    struct Connect: Sendable {
        let clientID: String
        let username: String?
        let password: String?
        let cleanStart: Bool
    }

    struct Publish: Sendable {
        let topic: String
        let payload: Data
    }

    private let queue = DispatchQueue(label: "scripted-broker")
    private let listener: NWListener
    private let lock = NSLock()
    private var connection: NWConnection?
    private var buffer = Data()
    private var nextPacketID: UInt16 = 1

    // Script.
    private var connAckReason: UInt8 = 0
    /// Assigned to a client that sends an empty client identifier, as MQTT 5 requires.
    private var assignedClientID: String? = "assigned-by-broker"
    private var publishAnswer: PublishAnswer = .ack
    /// nil leaves every SUBSCRIBE unanswered.
    private var subAckReason: UInt8? = 1
    /// The Maximum Packet Size the CONNACK announces, if any.
    private var maximumPacketSize: UInt32?

    // Record.
    private var connects: [Connect] = []
    private var publishes: [Publish] = []
    private var subscriptions: [String] = []
    private var acknowledged: [UInt16] = []

    /// A broker listening on a free local port.
    static func start() async throws -> ScriptedBroker {
        let broker = try ScriptedBroker()
        await startListening(broker.listener, on: broker.queue)
        return broker
    }

    private init() throws {
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
    }

    var port: Int { Int(listener.port?.rawValue ?? 0) }

    func stop() {
        listener.cancel()
        locked { connection }?.cancel()
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    // MARK: - Script

    func answerConnect(with reason: UInt8) { locked { connAckReason = reason } }
    /// What the CONNACK assigns to a client that sent an empty client identifier; nil assigns nothing,
    /// against the specification.
    func assignClientIdentifier(_ id: String?) { locked { assignedClientID = id } }
    func answerPublishes(with answer: PublishAnswer) { locked { publishAnswer = answer } }
    /// nil leaves them unanswered, as over a half-open connection.
    func answerSubscribes(with reason: UInt8?) { locked { subAckReason = reason } }
    func announceMaximumPacketSize(_ bytes: UInt32) { locked { maximumPacketSize = bytes } }

    var receivedConnects: [Connect] { locked { connects } }
    var receivedPublishes: [Publish] { locked { publishes } }
    var receivedSubscriptions: [String] { locked { subscriptions } }
    var clientAcknowledgements: [UInt16] { locked { acknowledged } }

    /// Sends a QoS 1 PUBLISH to the client.
    func publish(topic: String, payload: Data) {
        let id = locked { () -> UInt16 in
            defer { nextPacketID += 1 }
            return nextPacketID
        }
        send(0x32, Self.string(topic) + Self.u16(id) + [0] + [UInt8](payload))
    }

    /// Sends a DISCONNECT with [reason], then closes the connection.
    func disconnect(reason: UInt8) {
        send(0xE0, [reason, 0])
        queue.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.closeConnection() }
    }

    /// Closes the connection without a word.
    func closeConnection() {
        locked { connection }?.cancel()
    }

    // MARK: - Connection

    private func accept(_ connection: NWConnection) {
        locked {
            self.connection?.cancel()
            self.connection = connection
            buffer = Data()
        }
        connection.start(queue: queue)
        receive(on: connection)
    }

    private func receive(on connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            guard let self else { return }
            if let data { self.consume(data) }
            if complete || error != nil { return }
            self.receive(on: connection)
        }
    }

    private func consume(_ data: Data) {
        buffer.append(data)
        while let packet = nextPacket() { handle(type: packet.0, flags: packet.1, body: [UInt8](packet.2)) }
    }

    /// Takes one complete packet off the buffer.
    private func nextPacket() -> (UInt8, UInt8, Data)? {
        let bytes = [UInt8](buffer)
        guard bytes.count >= 2 else { return nil }
        var length = 0
        var multiplier = 1
        var index = 1
        while true {
            guard index < bytes.count else { return nil }
            let byte = bytes[index]
            length += Int(byte & 0x7F) * multiplier
            multiplier *= 128
            index += 1
            if byte & 0x80 == 0 { break }
        }
        guard bytes.count >= index + length else { return nil }
        let body = Data(bytes[index..<index + length])
        buffer = Data(bytes[(index + length)...])
        return (bytes[0] >> 4, bytes[0] & 0x0F, body)
    }

    private func handle(type: UInt8, flags: UInt8, body: [UInt8]) {
        var reader = Reader(body)
        switch type {
        case 1: // CONNECT
            _ = reader.string() // "MQTT"
            _ = reader.byte() // version
            let connectFlags = reader.byte()
            _ = reader.u16() // keep alive
            reader.skipProperties()
            let clientID = reader.string()
            if connectFlags & 0x04 != 0 { // will
                reader.skipProperties()
                _ = reader.string()
                _ = reader.binary()
            }
            let username = connectFlags & 0x80 != 0 ? reader.string() : nil
            let password = connectFlags & 0x40 != 0 ? String(decoding: reader.binary(), as: UTF8.self) : nil
            let (reason, assigned, maximumPacketSize) = locked { () -> (UInt8, String?, UInt32?) in
                connects.append(Connect(clientID: clientID, username: username, password: password, cleanStart: connectFlags & 0x02 != 0))
                return (connAckReason, assignedClientID, self.maximumPacketSize)
            }
            var properties: [UInt8] = []
            if clientID.isEmpty, reason < 0x80, let assigned { properties = [0x12] + Self.string(assigned) }
            if let maximumPacketSize { properties += [0x27] + Self.u16(UInt16(maximumPacketSize >> 16)) + Self.u16(UInt16(maximumPacketSize & 0xFFFF)) }
            send(0x20, [0, reason, UInt8(properties.count)] + properties)
            if reason >= 0x80 { queue.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.closeConnection() } }
        case 3: // PUBLISH
            let qos = (flags >> 1) & 0x03
            let topic = reader.string()
            let id = qos > 0 ? reader.u16() : 0
            reader.skipProperties()
            let payload = Data(reader.rest())
            let answer = locked { () -> PublishAnswer in
                publishes.append(Publish(topic: topic, payload: payload))
                return publishAnswer
            }
            guard qos > 0 else { return }
            switch answer {
            case .ack: send(0x40, Self.u16(id) + [0, 0])
            case let .refuse(reason): send(0x40, Self.u16(id) + [reason, 0])
            case .ignore: break
            case let .disconnect(reason): disconnect(reason: reason)
            case .close: closeConnection()
            }
        case 4: // PUBACK from the client
            let id = reader.u16()
            locked { acknowledged.append(id) }
        case 8: // SUBSCRIBE
            let id = reader.u16()
            reader.skipProperties()
            var topics: [String] = []
            while reader.remaining > 0 {
                topics.append(reader.string())
                _ = reader.byte() // options
            }
            let reason = locked { () -> UInt8? in
                subscriptions.append(contentsOf: topics)
                return subAckReason
            }
            guard let reason else { return }
            send(0x90, Self.u16(id) + [0] + topics.map { _ in reason })
        case 10: // UNSUBSCRIBE
            let id = reader.u16()
            reader.skipProperties()
            var count = 0
            while reader.remaining > 0 {
                _ = reader.string()
                count += 1
            }
            send(0xB0, Self.u16(id) + [0] + Array(repeating: 0, count: count))
        case 12: // PINGREQ
            send(0xD0, [])
        case 14: // DISCONNECT
            closeConnection()
        default:
            break
        }
    }

    private func send(_ header: UInt8, _ body: [UInt8]) {
        var packet: [UInt8] = [header]
        var length = body.count
        repeat {
            var byte = UInt8(length % 128)
            length /= 128
            if length > 0 { byte |= 0x80 }
            packet.append(byte)
        } while length > 0
        packet.append(contentsOf: body)
        locked { connection }?.send(content: Data(packet), completion: .idempotent)
    }

    private static func u16(_ value: UInt16) -> [UInt8] { [UInt8(value >> 8), UInt8(value & 0xFF)] }

    private static func string(_ value: String) -> [UInt8] {
        let bytes = Array(value.utf8)
        return u16(UInt16(bytes.count)) + bytes
    }

    private struct Reader {
        private let bytes: [UInt8]
        private var index = 0

        init(_ bytes: [UInt8]) {
            self.bytes = bytes
        }

        var remaining: Int { bytes.count - index }

        mutating func byte() -> UInt8 {
            defer { index += 1 }
            return index < bytes.count ? bytes[index] : 0
        }

        mutating func u16() -> UInt16 {
            let high = UInt16(byte())
            let low = UInt16(byte())
            return (high << 8) | low
        }

        mutating func binary() -> [UInt8] {
            let length = Int(u16())
            let end = min(bytes.count, index + length)
            defer { index = end }
            return Array(bytes[index..<end])
        }

        mutating func string() -> String {
            String(decoding: binary(), as: UTF8.self)
        }

        mutating func varint() -> Int {
            var value = 0
            var multiplier = 1
            while true {
                let next = byte()
                value += Int(next & 0x7F) * multiplier
                multiplier *= 128
                if next & 0x80 == 0 || index >= bytes.count { return value }
            }
        }

        mutating func skipProperties() {
            let length = varint()
            index = min(bytes.count, index + length)
        }

        mutating func rest() -> [UInt8] {
            defer { index = bytes.count }
            return Array(bytes[index...])
        }
    }
}
