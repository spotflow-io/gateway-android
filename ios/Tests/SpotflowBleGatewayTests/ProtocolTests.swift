import Foundation
import Testing
@testable import SpotflowBleGateway

/// Deterministic bytes for tests.
func randomBytes(_ count: Int, seed: UInt64) -> Data {
    var state = seed &+ 0x9E37_79B9_7F4A_7C15
    var bytes = [UInt8]()
    bytes.reserveCapacity(count)
    while bytes.count < count {
        state = state &+ 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        z ^= z >> 31
        withUnsafeBytes(of: z) { bytes.append(contentsOf: $0.prefix(count - bytes.count)) }
    }
    return Data(bytes)
}

@Suite struct FrameCodecTests {
    /// Feeds every frame through a fresh reassembler and returns the single completed message.
    private func roundTrip(_ type: MessageType, _ payload: Data, seq: Int, frameSize: Int) throws -> Message {
        let frames = try FrameCodec.fragment(type: type, payload: payload, seq: seq, frameSize: frameSize)
        let reassembler = FrameCodec.Reassembler()
        var result: Message?
        for (index, frame) in frames.enumerated() {
            let out = reassembler.onFragment(frame)
            if index < frames.count - 1 {
                #expect(out == nil, "message completed early at fragment \(index)")
            } else {
                result = out
            }
        }
        return try #require(result)
    }

    @Test func singleFragmentRoundTrip() throws {
        let message = try roundTrip(.telemetry, Data("hello".utf8), seq: 7, frameSize: 244)
        #expect(message == Message(type: .telemetry, payload: Data("hello".utf8)))
    }

    @Test func fitsInOneFrameAtMinimumMtu() throws {
        // 20-byte frames (MTU 23): first-fragment capacity = 15.
        let frames = try FrameCodec.fragment(type: .telemetry, payload: Data(0..<15), seq: 0, frameSize: 20)
        #expect(frames.count == 1)
        #expect(frames[0][1] & FrameCodec.flagIsFirst != 0)
        #expect(frames[0][1] & FrameCodec.flagIsLast != 0)
    }

    @Test func multiFragmentRoundTripAtMinimumMtu() throws {
        let payload = randomBytes(500, seed: 42)
        let frames = try FrameCodec.fragment(type: .reportedConfiguration, payload: payload, seq: 3, frameSize: 20)
        #expect(frames.count > 20)
        #expect(try roundTrip(.reportedConfiguration, payload, seq: 3, frameSize: 20).payload == payload)
    }

    @Test func firstAndLastFlagsLandOnTheRightFragments() throws {
        let frames = try FrameCodec.fragment(type: .telemetry, payload: randomBytes(200, seed: 1), seq: 1, frameSize: 37)
        for (index, frame) in frames.enumerated() {
            #expect((frame[1] & FrameCodec.flagIsFirst != 0) == (index == 0))
            #expect((frame[1] & FrameCodec.flagIsLast != 0) == (index == frames.count - 1))
            #expect(frame[2] == 1)
        }
    }

    @Test func emptyPayloadProducesOneFirstAndLastFrame() throws {
        let frames = try FrameCodec.fragment(type: .desiredConfiguration, payload: Data(), seq: 9, frameSize: 97)
        #expect(frames.count == 1)
        #expect(try roundTrip(.desiredConfiguration, Data(), seq: 9, frameSize: 97).payload.isEmpty)
    }

    @Test func firstFragmentDeclaresTheTotalLengthLittleEndian() throws {
        let frames = try FrameCodec.fragment(type: .telemetry, payload: Data(count: 0x0102), seq: 0, frameSize: 97)
        #expect(frames[0][3] == 0x02)
        #expect(frames[0][4] == 0x01)
    }

    @Test func noFrameExceedsTheProtocolLimitWhateverTheMtu() throws {
        let frames = try FrameCodec.fragment(type: .telemetry, payload: randomBytes(2000, seed: 4), seq: 0, frameSize: 514)
        #expect(frames.map(\.count).max() == 512)
        #expect(frames[0].count == 512)
    }

    @Test func aFrameSizeBelowTheSmallestMtuIsRaised() throws {
        let frames = try FrameCodec.fragment(type: .telemetry, payload: randomBytes(100, seed: 4), seq: 0, frameSize: 5)
        #expect(frames[0].count == FrameCodec.minFrameBytes)
    }

    @Test func maxLengthMessageRoundTrips() throws {
        let payload = randomBytes(FrameCodec.maxMessageLength, seed: 9)
        #expect(try roundTrip(.telemetry, payload, seq: 255, frameSize: 514).payload == payload)
    }

    @Test func aPayloadOverTheMaximumIsRefused() {
        #expect(throws: IllegalArgumentError.self) {
            try FrameCodec.fragment(type: .telemetry, payload: Data(count: FrameCodec.maxMessageLength + 1), seq: 0, frameSize: 20)
        }
    }

    @Test func continuationWithoutFirstFragmentIsDropped() {
        #expect(FrameCodec.Reassembler().onFragment(Data([MessageType.telemetry.rawValue, 0x00, 0x05, 1, 2, 3])) == nil)
    }

    @Test func unknownMessageTypeIsDropped() {
        let flags = FrameCodec.flagIsFirst | FrameCodec.flagIsLast
        #expect(FrameCodec.Reassembler().onFragment(Data([0x7F, flags, 0x00, 0x01, 0x00, 42])) == nil)
    }

    @Test func typesTheReassemblerDoesNotAcceptAreDropped() throws {
        let reassembler = FrameCodec.Reassembler { $0 == .telemetry || $0 == .reportedConfiguration }
        let ota = try FrameCodec.fragment(type: .otaD2C, payload: randomBytes(60, seed: 5), seq: 1, frameSize: 27)
        let artifact = try FrameCodec.fragment(type: .artifactRequest, payload: randomBytes(20, seed: 6), seq: 1, frameSize: 27)
        for frame in ota + artifact { #expect(reassembler.onFragment(frame) == nil) }
        let payload = randomBytes(60, seed: 7)
        let telemetry = try FrameCodec.fragment(type: .telemetry, payload: payload, seq: 1, frameSize: 27)
        #expect(telemetry.map { reassembler.onFragment($0) }.last??.payload == payload)
    }

    @Test func ackAndNackControlFramesAreIgnored() {
        let reassembler = FrameCodec.Reassembler()
        // type, acknowledged type (OTA_C2D), acknowledged seq: byte 1 must not be taken for flags.
        #expect(reassembler.onFragment(Data([0x00, 0x06, 0x03])) == nil)
        #expect(reassembler.onFragment(Data([0x01, 0x06, 0x03])) == nil)
        #expect(reassembler.onFragment(Data([0x00, 0x03, 0x03, 0x01, 0x00, 0x2A])) == nil)
    }

    @Test func aMessageWhoseFragmentsDisagreeOnNeedsAckIsDropped() {
        let reassembler = FrameCodec.Reassembler()
        let type = MessageType.telemetry.rawValue
        #expect(reassembler.onFragment(Data([type, FrameCodec.flagIsFirst | FrameCodec.flagNeedsAck, 4, 4, 0, 1, 2])) == nil)
        #expect(reassembler.onFragment(Data([type, FrameCodec.flagIsLast, 4, 3, 4])) == nil)
    }

    @Test func reservedFlagBitsDoNotAffectReassembly() {
        let reassembler = FrameCodec.Reassembler()
        let type = MessageType.telemetry.rawValue
        #expect(reassembler.onFragment(Data([type, FrameCodec.flagIsFirst | FrameCodec.flagNeedsAck | 0xF8, 4, 4, 0, 1, 2])) == nil)
        #expect(reassembler.onFragment(Data([type, FrameCodec.flagIsLast | FrameCodec.flagNeedsAck, 4, 3, 4]))
            == Message(type: .telemetry, payload: Data([1, 2, 3, 4])))
    }

    @Test func tooShortFrameIsDropped() {
        #expect(FrameCodec.Reassembler().onFragment(Data([0x02, 0x01])) == nil)
    }

    @Test func interleavedMessagesReassembleIndependently() throws {
        let reassembler = FrameCodec.Reassembler()
        let a = randomBytes(120, seed: 1)
        let b = randomBytes(90, seed: 2)
        let framesA = try FrameCodec.fragment(type: .telemetry, payload: a, seq: 10, frameSize: 37)
        let framesB = try FrameCodec.fragment(type: .telemetry, payload: b, seq: 11, frameSize: 37)
        var completed: [Message] = []
        for index in 0..<max(framesA.count, framesB.count) {
            if index < framesA.count, let message = reassembler.onFragment(framesA[index]) { completed.append(message) }
            if index < framesB.count, let message = reassembler.onFragment(framesB[index]) { completed.append(message) }
        }
        #expect(Set(completed.map(\.payload)) == [a, b])
    }

    @Test func lostMiddleFragmentDropsTheMessage() throws {
        let frames = try FrameCodec.fragment(type: .telemetry, payload: randomBytes(200, seed: 1), seq: 1, frameSize: 37)
        let reassembler = FrameCodec.Reassembler()
        for (index, frame) in frames.enumerated() where index != 2 {
            #expect(reassembler.onFragment(frame) == nil)
        }
    }

    @Test func fragmentsBeyondTheDeclaredLengthAreDropped() {
        let reassembler = FrameCodec.Reassembler()
        let type = MessageType.telemetry.rawValue
        #expect(reassembler.onFragment(Data([type, FrameCodec.flagIsFirst, 1, 4, 0, 1, 2])) == nil)
        #expect(reassembler.onFragment(Data([type, 0, 1, 3, 4, 5, 6])) == nil) // 2 + 4 > 4 declared
        #expect(reassembler.onFragment(Data([type, FrameCodec.flagIsLast, 1, 3])) == nil) // nothing left
    }

    @Test func inFlightPartialsAreCapped() throws {
        let reassembler = FrameCodec.Reassembler()
        let messages = try (0..<20).map { seq in
            try FrameCodec.fragment(type: .telemetry, payload: Data(repeating: UInt8(seq), count: 100), seq: seq, frameSize: 37)
        }
        for frames in messages { _ = reassembler.onFragment(frames[0]) }
        // The newest partial still completes; the oldest was evicted.
        var out: Message?
        for frame in messages.last!.dropFirst() { out = reassembler.onFragment(frame) ?? out }
        #expect(out?.payload.count == 100)
        for frame in messages.first!.dropFirst() { #expect(reassembler.onFragment(frame) == nil) }
    }

    @Test func resetDropsInFlightPartials() throws {
        let reassembler = FrameCodec.Reassembler()
        let frames = try FrameCodec.fragment(type: .telemetry, payload: randomBytes(200, seed: 3), seq: 4, frameSize: 27)
        _ = reassembler.onFragment(frames[0])
        reassembler.reset()
        for frame in frames.dropFirst() { #expect(reassembler.onFragment(frame) == nil) }
    }

    @Test func needsAckSetsTheFlagInEveryFragment() throws {
        let acknowledged = try FrameCodec.fragment(type: .otaC2D, payload: randomBytes(100, seed: 8), seq: 9, frameSize: 27, needsAck: true)
        #expect(acknowledged.count > 2)
        #expect(acknowledged.allSatisfy { $0[1] & FrameCodec.flagNeedsAck != 0 })
        let plain = try FrameCodec.fragment(type: .desiredConfiguration, payload: randomBytes(100, seed: 8), seq: 9, frameSize: 27)
        #expect(plain.allSatisfy { $0[1] & FrameCodec.flagNeedsAck == 0 })
    }

    @Test func theGatewayReassemblesWhatDevicesSendAndNothingElse() throws {
        let reassembler = FrameCodec.Reassembler { $0.isFromDevice }
        for type in [MessageType.otaD2C, .artifactRequest, .telemetry] {
            let payload = randomBytes(50, seed: UInt64(type.rawValue))
            let out = try FrameCodec.fragment(type: type, payload: payload, seq: 2, frameSize: 27).map { reassembler.onFragment($0) }.last!
            #expect(out == Message(type: type, payload: payload))
        }
        for type in [MessageType.otaC2D, .artifactResponse, .desiredConfiguration] {
            for frame in try FrameCodec.fragment(type: type, payload: randomBytes(50, seed: 1), seq: 2, frameSize: 27) {
                #expect(reassembler.onFragment(frame) == nil)
            }
        }
    }
}

@Suite struct ArtifactProtocolTests {
    private func le32(_ value: UInt32) -> [UInt8] { (0..<4).map { UInt8((value >> ($0 * 8)) & 0xFF) } }
    private func le16(_ value: UInt16) -> [UInt8] { [UInt8(value & 0xFF), UInt8(value >> 8)] }

    private func header(_ op: UInt8, transfer: UInt32 = 0xA1B2_C3D4, request: UInt32 = 7) -> [UInt8] {
        [op] + le32(transfer) + le32(request)
    }

    private func open(_ url: String, _ secret: String, transfer: UInt32 = 0xA1B2_C3D4) -> Data {
        let u = Array(url.utf8)
        let s = Array(secret.utf8)
        return Data(header(ArtifactProtocol.opOpen, transfer: transfer) + le16(UInt16(u.count)) + [UInt8(s.count)] + u + s)
    }

    private func read(_ offset: UInt32, _ count: UInt16) -> Data {
        Data(header(ArtifactProtocol.opRead) + le32(offset) + le16(count))
    }

    private func close(_ consumed: UInt32, _ reason: UInt8) -> Data {
        Data(header(ArtifactProtocol.opClose) + le32(consumed) + [reason])
    }

    private func isMalformed(_ payload: Data) -> Bool {
        if case .malformed = ArtifactProtocol.parse(payload) { return true }
        return false
    }

    @Test func parsesOpenWithUnsignedIDs() throws {
        guard case let .open(header, url, secret)? = ArtifactProtocol.parse(open("https://example.com/a.bin", "s3cr3t")) else {
            Issue.record("not an OPEN")
            return
        }
        #expect(header == ArtifactProtocol.Header(operation: ArtifactProtocol.opOpen, transferID: 0xA1B2_C3D4, requestID: 7))
        #expect(url == "https://example.com/a.bin")
        #expect(secret == "s3cr3t")
    }

    @Test func anOpenRequestNeverPrintsItsURLOrSecret() throws {
        let text = String(describing: try #require(ArtifactProtocol.parse(open("https://example.com/a.bin", "s3cr3t"))))
        #expect(!text.contains("example") && !text.contains("s3cr3t"))
    }

    @Test func parsesReadAndClose() throws {
        guard case let .read(_, offset, count)? = ArtifactProtocol.parse(read(0xFFFF_0000, 4096)) else {
            Issue.record("not a READ")
            return
        }
        #expect(offset == 0xFFFF_0000 && count == 4096)
        guard case let .close(_, consumed, complete)? = ArtifactProtocol.parse(close(512, 0)) else {
            Issue.record("not a CLOSE")
            return
        }
        #expect(consumed == 512 && complete)
        guard case let .close(_, _, interrupted)? = ArtifactProtocol.parse(close(512, 1)) else {
            Issue.record("not a CLOSE")
            return
        }
        #expect(!interrupted)
    }

    @Test func aRequestWithoutAWholeHeaderGetsNoAnswer() {
        #expect(ArtifactProtocol.parse(Data(count: 8)) == nil)
    }

    @Test func requestsThatBreakTheProtocolAreMalformed() throws {
        #expect(isMalformed(open("https://a", "s", transfer: 0)), "transfer ID 0")
        #expect(isMalformed(open("https://a", "")), "empty secret")
        #expect(isMalformed(open("https://a", String(repeating: "x", count: 25))), "secret too long")
        #expect(isMalformed(open("https://a", "a b")), "secret with a space")
        #expect(isMalformed(open("https://" + String(repeating: "a", count: 121), "s")), "URL too long")
        #expect(isMalformed(open("https://a", "s") + Data([0])), "trailing bytes")
        #expect(isMalformed(read(0, 0)), "READ of nothing")
        #expect(isMalformed(read(0, 4097)), "READ over 4096")
        #expect(isMalformed(read(0, 1).prefix(14)), "short READ")
        #expect(isMalformed(close(0, 2)), "CLOSE reason 2")
        #expect(isMalformed(Data(header(0x04))), "unknown operation")
        #expect(try #require(ArtifactProtocol.parse(read(0, 0))).header.requestID == 7)
    }

    @Test func responsesEchoTheIDsWithTheResponseBitSet() {
        let header = ArtifactProtocol.Header(operation: ArtifactProtocol.opRead, transferID: 0xA1B2_C3D4, requestID: 0x0102_0304)
        let block = ArtifactProtocol.block(header, offset: 0x10000, data: Data([9, 8, 7]))
        let ids: [UInt8] = [0x82] + le32(0xA1B2_C3D4) + le32(0x0102_0304)
        let payload: [UInt8] = [0] + le32(0x10000) + [9, 8, 7]
        #expect(block == Data(ids + payload))

        let opened = ArtifactProtocol.opened(ArtifactProtocol.Header(operation: ArtifactProtocol.opOpen, transferID: 0xA1B2_C3D4, requestID: 0x0102_0304), size: 0xFFFF_FFFF)
        #expect(opened.count == 14)
        #expect(opened[0] == 0x81)
        #expect(Array(opened[10..<14]) == [0xFF, 0xFF, 0xFF, 0xFF])

        let error = ArtifactProtocol.status(ArtifactProtocol.Header(operation: ArtifactProtocol.opClose, transferID: 1, requestID: 2), .tooLarge)
        #expect(error.count == 10)
        #expect(error[0] == 0x83)
        #expect(error[9] == 4)
    }
}

@Suite struct DeviceCapabilitiesTests {
    @Test func protocol10DevicesExposeOnlyTheVersion() throws {
        let capabilities = try DeviceCapabilities.parse(Data([1]))
        #expect(capabilities == DeviceCapabilities(major: 1, minor: 0, features: 0))
        #expect(capabilities.isCompatible && !capabilities.otaSupported)
    }

    @Test func protocol11DevicesAdvertiseOta() throws {
        let capabilities = try DeviceCapabilities.parse(Data([1, 1, 1, 0xFF]))
        #expect(capabilities.otaSupported)
        #expect(capabilities.description == "1.1 (OTA)")
    }

    @Test func anotherMajorVersionIsIncompatible() throws {
        #expect(try !DeviceCapabilities.parse(Data([2, 0, 1])).isCompatible)
    }

    @Test func anEmptyValueIsRefused() {
        #expect(throws: IllegalArgumentError.self) { try DeviceCapabilities.parse(Data()) }
    }
}
