import Foundation
import Testing
@testable import SpotflowBleGateway

/// The artifact transfer as a device drives it, against the cache and a fake download.
@Suite struct ArtifactServerTests {
    private static let url = "https://example.com/fw.bin"

    let root = temporaryDirectory()
    let firmware = randomBytes(10_000, seed: 1)
    let downloader = FakeDownloader()
    let tasks = TaskBag()
    let sent = Locked<[Data]>([])

    init() {
        downloader.serve(Self.url, firmware)
    }

    private func cache() -> ArtifactCache {
        ArtifactCache(root: root, downloader: downloader, maxArtifactBytes: 1_000_000)
    }

    private func makeServer(_ cache: ArtifactCache) -> ArtifactServer {
        let sent = self.sent
        return ArtifactServer(cache: cache, deviceID: "dev", send: { response in sent.withLock { $0.append(response) } })
    }

    /// Hands [request] to [server] and returns its answer.
    private func exchange(_ server: ArtifactServer, _ request: [UInt8]) async throws -> Data {
        let before = sent.current.count
        server.handle(Data(request), in: tasks)
        await tasks.join()
        let responses = sent.current
        try #require(responses.count == before + 1, "one answer")
        return responses[before]
    }

    private func status(_ response: Data) -> ArtifactProtocol.Status? {
        let bytes = [UInt8](response)
        return bytes.count > 9 ? ArtifactProtocol.Status(rawValue: bytes[9]) : nil
    }

    private func le32(_ value: UInt32) -> [UInt8] { (0..<4).map { UInt8((value >> ($0 * 8)) & 0xFF) } }
    private func le16(_ value: UInt16) -> [UInt8] { [UInt8(value & 0xFF), UInt8(value >> 8)] }

    private func header(_ operation: UInt8, transfer: UInt32, request: UInt32) -> [UInt8] {
        [operation] + le32(transfer) + le32(request)
    }

    private func open(transfer: UInt32, request: UInt32) -> [UInt8] {
        let url = Array(Self.url.utf8)
        let secret = Array("s".utf8)
        var bytes = header(ArtifactProtocol.opOpen, transfer: transfer, request: request)
        bytes += le16(UInt16(url.count))
        bytes.append(UInt8(secret.count))
        bytes += url
        bytes += secret
        return bytes
    }

    private func read(transfer: UInt32, request: UInt32, offset: UInt32, count: UInt16) -> [UInt8] {
        header(ArtifactProtocol.opRead, transfer: transfer, request: request) + le32(offset) + le16(count)
    }

    /// The artifact files of every run, wherever they are kept under `root`.
    private func artifactFiles() -> [URL] {
        let fileManager = FileManager.default
        var files: [URL] = []
        for run in (try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            files += (try? fileManager.contentsOfDirectory(at: run, includingPropertiesForKeys: nil)) ?? []
        }
        return files
    }

    @Test func anArtifactDeletedByAGatewayReplacingThisOneIsDownloadedAgain() async throws {
        let server = makeServer(cache())
        let opened = try await exchange(server, open(transfer: 5, request: 1))
        #expect(status(opened) == .ok)

        // A restart: the new gateway's cache deletes the directory of this one, which still has a session.
        let replacing = try await cache().open(url: Self.url, secret: "s")
        let failed = try await exchange(server, read(transfer: 5, request: 2, offset: 0, count: 100))
        #expect(status(failed) == .transientFailure)

        // The device reopens.
        let reopened = try await exchange(server, open(transfer: 6, request: 1))
        #expect(status(reopened) == .ok)
        #expect(downloader.downloadCount == 3)
        let block = try await exchange(server, read(transfer: 6, request: 2, offset: 100, count: 50))
        #expect(status(block) == .ok)
        #expect(block.suffix(50) == firmware[100..<150])
        #expect(FileManager.default.fileExists(atPath: replacing.file.path))
    }

    @Test func anArtifactThatCanNoLongerBeReadWholeIsDownloadedAgain() async throws {
        let server = makeServer(cache())
        let opened = try await exchange(server, open(transfer: 5, request: 1))
        #expect(status(opened) == .ok)
        let file = try #require(artifactFiles().first)
        try firmware.prefix(10).write(to: file)
        let failed = try await exchange(server, read(transfer: 5, request: 2, offset: 0, count: 100))
        #expect(status(failed) == .transientFailure)

        // The device reopens, and gets it downloaded again rather than the damaged file.
        let reopened = try await exchange(server, open(transfer: 6, request: 1))
        #expect(status(reopened) == .ok)
        #expect(downloader.downloadCount == 2)
        let last = UInt32(firmware.count - 50)
        let block = try await exchange(server, read(transfer: 6, request: 2, offset: last, count: 50))
        #expect(status(block) == .ok)
        #expect(block.suffix(50) == firmware.suffix(50))
    }
}
