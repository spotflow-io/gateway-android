import Foundation

/// Encodes and decodes the Spotflow BLE framed protocol.
///
/// A logical message may be larger than the negotiated ATT MTU (which can be as low as 23 bytes), so
/// messages are split into fragments. Every fragment starts with a 3-byte common header; the first
/// fragment of a message carries two extra bytes with the total message length:
///
/// ```
/// First fragment:        [0] type  [1] flags  [2] seq  [3..4] totalLen (u16 LE)  [5..] payload
/// Continuation fragment: [0] type  [1] flags  [2] seq  [3..]  payload
/// ```
///
/// All fragments of one message share the same `type` and `seq`; `seq` increments per message (per
/// type) and is how the `Reassembler` groups fragments. Flags mark the first and last fragment.
/// `flagNeedsAck` (protocol 1.1) asks the receiver for an ACK/NACK control frame once the message is
/// reassembled; the gateway sets it on OTA commands, the Device SDK on nothing it sends. A message whose
/// fragments disagree on it is malformed. The remaining flag bits are reserved: they are ignored.
enum FrameCodec {
    static let flagIsFirst: UInt8 = 0x01
    static let flagIsLast: UInt8 = 0x02
    static let flagNeedsAck: UInt8 = 0x04

    static let headerFirst = 5
    static let headerContinuation = 3

    /// ATT protocol overhead: 3 bytes of every ATT payload are the opcode and handle.
    static let attOverhead = 3

    /// Smallest MTU the BLE spec guarantees.
    static let minMtu = 23

    /// The smallest frame: what the smallest MTU leaves for a value.
    static let minFrameBytes = minMtu - attOverhead

    /// The largest frame: the protocol's limit on a GATT value, whatever MTU was negotiated.
    static let maxFrameBytes = 512

    static let maxMessageLength = 0xFFFF

    /// Splits [payload] of the given [type] into wire frames of at most [frameSize] bytes, which is taken
    /// into `minFrameBytes...maxFrameBytes`. An empty payload still produces exactly one frame, flagged
    /// both first and last. Throws `IllegalArgumentError` for a payload over `maxMessageLength`.
    static func fragment(
        type: MessageType,
        payload: Data,
        seq: Int,
        frameSize: Int,
        needsAck: Bool = false
    ) throws -> [Data] {
        guard payload.count <= maxMessageLength else {
            throw IllegalArgumentError("payload of \(payload.count) bytes exceeds max message length \(maxMessageLength)")
        }
        guard (0...0xFF).contains(seq) else { throw IllegalArgumentError("seq \(seq) out of range 0..255") }

        let bytes = [UInt8](payload)
        let frameBytes = min(max(frameSize, minFrameBytes), maxFrameBytes)
        let firstCapacity = frameBytes - headerFirst
        let continuationCapacity = frameBytes - headerContinuation

        let total = bytes.count
        var frames: [Data] = []
        var offset = 0
        var isFirst = true
        repeat {
            let capacity = isFirst ? firstCapacity : continuationCapacity
            let chunk = min(capacity, total - offset)
            let isLast = offset + chunk >= total

            var flags: UInt8 = needsAck ? flagNeedsAck : 0
            if isFirst { flags |= flagIsFirst }
            if isLast { flags |= flagIsLast }

            var frame: [UInt8] = [type.rawValue, flags, UInt8(seq)]
            if isFirst {
                frame.append(UInt8(total & 0xFF))
                frame.append(UInt8((total >> 8) & 0xFF))
            }
            frame.append(contentsOf: bytes[offset..<offset + chunk])
            frames.append(Data(frame))

            offset += chunk
            isFirst = false
        } while offset < total
        return frames
    }

    /// Reassembles inbound fragments (from TX Stream notifications) into complete messages.
    ///
    /// A malformed, orphaned or incomplete fragment sequence is dropped (returns nil) rather than throwing,
    /// so one bad notification cannot tear down the stream. A message is only delivered if its reassembled
    /// size matches the length declared in its first fragment: a lost fragment must not turn into a
    /// silently truncated payload being forwarded to the cloud. Memory is bounded: a partial never grows
    /// past its declared length, and at most `maxPartials` messages are in flight.
    final class Reassembler: @unchecked Sendable {
        private struct Key: Hashable {
            let type: UInt8
            let seq: UInt8
        }

        private struct Partial {
            let expectedLength: Int
            let needsAck: Bool
            var buffer: [UInt8] = []
        }

        /// Max messages reassembled concurrently; a well-behaved device interleaves very few.
        static let maxPartials = 8

        /// Which message types to reassemble. Frames of any other type, and ACK/NACK control frames
        /// (never fragmented), are dropped on arrival, so a type the gateway does not handle takes no
        /// memory and cannot push a wanted message out of the in-flight partials.
        private let accept: @Sendable (MessageType) -> Bool
        private let lock = Lock()
        private var partials: [Key: Partial] = [:]
        /// Insertion order of [partials], so the oldest is evicted first when over the cap.
        private var order: [Key] = []

        init(accept: @escaping @Sendable (MessageType) -> Bool = { _ in true }) {
            self.accept = accept
        }

        /// Feeds one raw notification frame. Returns a message when one completes, else nil.
        func onFragment(_ value: Data) -> Message? {
            let raw = [UInt8](value)
            guard raw.count >= headerContinuation else { return nil }
            // Unknown, control (ACK/NACK: byte 1 is the acknowledged type, not flags) or unwanted: drop.
            guard let type = MessageType(rawValue: raw[0]), !type.isControl, accept(type) else { return nil }
            let flags = raw[1]
            let key = Key(type: raw[0], seq: raw[2])
            let isFirst = flags & flagIsFirst != 0
            let isLast = flags & flagIsLast != 0
            let needsAck = flags & flagNeedsAck != 0

            return lock.withLock { () -> Message? in
                var partial: Partial
                let dataStart: Int
                if isFirst {
                    guard raw.count >= headerFirst else { return nil }
                    let expected = Int(raw[3]) | (Int(raw[4]) << 8)
                    partial = Partial(expectedLength: expected, needsAck: needsAck)
                    remove(key)
                    order.append(key)
                    dataStart = headerFirst
                } else {
                    // A continuation without a first fragment.
                    guard let existing = partials[key] else { return nil }
                    partial = existing
                    dataStart = headerContinuation
                }
                if partial.needsAck != needsAck {
                    // The protocol requires NEEDS_ACK in every fragment or in none: a mix is a corrupt stream.
                    remove(key)
                    return nil
                }
                let chunk = raw.count - dataStart
                if partial.buffer.count + chunk > partial.expectedLength {
                    // More data than the first fragment declared: a corrupt or hostile stream. Drop it
                    // rather than buffering without bound.
                    remove(key)
                    return nil
                }
                partial.buffer.append(contentsOf: raw[dataStart...])
                if !isLast {
                    partials[key] = partial
                    while order.count > Self.maxPartials { partials.removeValue(forKey: order.removeFirst()) }
                    return nil
                }
                remove(key)
                // A fragment was lost.
                guard partial.buffer.count == partial.expectedLength else { return nil }
                return Message(type: type, payload: Data(partial.buffer))
            }
        }

        /// Drops any in-flight partial messages (e.g. after a disconnect).
        func reset() {
            lock.withLock {
                partials.removeAll()
                order.removeAll()
            }
        }

        /// Must hold the lock.
        private func remove(_ key: Key) {
            partials.removeValue(forKey: key)
            order.removeAll { $0 == key }
        }
    }
}
