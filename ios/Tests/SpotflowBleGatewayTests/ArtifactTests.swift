import Foundation
import Testing
@testable import SpotflowBleGateway

/// `HTTPArtifactDownloader` against a local HTTP server. Serialized like the broker tests: starting a
/// server blocks a thread, which tests running alongside need on a runner with few cores.
@Suite(.serialized) struct HTTPArtifactDownloaderTests {
    let server: ScriptedHTTPServer
    let target = temporaryDirectory().appendingPathComponent("artifact")
    let downloader: HTTPArtifactDownloader = {
        var downloader = HTTPArtifactDownloader()
        downloader.allowCleartext = true
        return downloader
    }()

    init() throws {
        server = try ScriptedHTTPServer()
    }

    /// What [download] failed with, as the device would be told.
    private func failure(_ download: () async throws -> Int64) async -> ArtifactProtocol.Status? {
        do {
            _ = try await download()
            return nil
        } catch {
            return (error as? ArtifactDownloadError)?.status
        }
    }

    @Test func theArtifactIsDownloadedAsStoredWithTheSecret() async throws {
        defer { server.stop() }
        server.respond("HTTP/1.1 200 OK\r\nContent-Length: 4", body: Data([1, 2, 3, 4]))
        let size = try await downloader.download(url: server.url, secret: "s3cret", maxBytes: 100, target: target)
        #expect(size == 4)
        #expect(try Data(contentsOf: target) == Data([1, 2, 3, 4]))
        let request = try #require(server.receivedRequests.first).lowercased()
        #expect(request.contains("authorization: otasecret s3cret"))
        // Compressed bytes would not match Content-Length and Range offsets.
        #expect(request.contains("accept-encoding: identity"))
    }

    /// An artifact large enough that the first part of a transfer cut off midway reaches the file.
    private static let artifact = Data((0..<(512 * 1024)).map { UInt8(truncatingIfNeeded: $0 * 7) })

    /// Answers the first request with half of `artifact` and then hangs up.
    private func cutOffHalfway() {
        let artifact = Self.artifact
        server.respond("HTTP/1.1 200 OK\r\nContent-Length: \(artifact.count)", body: artifact.prefix(artifact.count / 2))
    }

    @Test func aTransferCutOffResumesWhereItStopped() async throws {
        defer { server.stop() }
        cutOffHalfway()
        let artifact = Self.artifact
        server.respond { request in
            let first = ScriptedHTTPServer.rangeStart(request) ?? 0
            return ("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(first)-\(artifact.count - 1)/\(artifact.count)\r\n"
                + "Content-Length: \(artifact.count - first)", artifact.suffix(from: first))
        }
        let size = try await downloader.download(url: server.url, secret: "s", maxBytes: 1 << 20, target: target)
        #expect(size == Int64(artifact.count))
        #expect(try Data(contentsOf: target) == artifact)
        let resumedFrom = try #require(server.receivedRequests.last.flatMap(ScriptedHTTPServer.rangeStart))
        #expect(resumedFrom > 0)
    }

    @Test func aResumedTransferDeclaringAnyLengthIsCheckedAgainstTheLimit() async throws {
        defer { server.stop() }
        cutOffHalfway()
        let artifact = Self.artifact
        server.respond { request in
            let first = ScriptedHTTPServer.rangeStart(request) ?? 0
            // Added to what is there already, this length would overflow.
            return ("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(first)-\(artifact.count - 1)/\(artifact.count)\r\n"
                + "Content-Length: \(Int64.max)", artifact.suffix(from: first))
        }
        let status = await failure { try await downloader.download(url: server.url, secret: "s", maxBytes: 1 << 20, target: target) }
        #expect(status == .tooLarge)
        #expect(ScriptedHTTPServer.rangeStart(server.receivedRequests.last ?? "") != nil)
        #expect(!FileManager.default.fileExists(atPath: target.path))
    }
}

/// `ArtifactCache` over a fake downloader.
@Suite struct ArtifactCacheTests {
    @Test func nothingIsDownloadedOnceTheCacheIsCleared() async throws {
        let downloader = FakeDownloader()
        downloader.serve("https://example.com/a", Data([1]))
        let cache = ArtifactCache(root: temporaryDirectory(), downloader: downloader, maxArtifactBytes: 100)
        #expect(try await cache.open(url: "https://example.com/a", secret: "s").size == 1)
        cache.clear()
        await #expect(throws: ArtifactDownloadError.self) { try await cache.open(url: "https://example.com/a", secret: "s") }
        #expect(downloader.downloadCount == 1)
    }

    @Test func anArtifactWhoseFileIsGoneIsDownloadedAgainAndTheNewOneKept() async throws {
        let downloader = FakeDownloader()
        downloader.serve("https://example.com/a", Data([1, 2, 3]))
        let cache = ArtifactCache(root: temporaryDirectory(), downloader: downloader, maxArtifactBytes: 100)
        let first = try await cache.open(url: "https://example.com/a", secret: "s")
        try FileManager.default.removeItem(at: first.file)

        let second = try await cache.open(url: "https://example.com/a", secret: "s")
        #expect(downloader.downloadCount == 2)
        #expect(second.file != first.file)
        #expect(try Data(contentsOf: second.file) == Data([1, 2, 3]))

        // A transfer still on the first one fails to read it: the second one stays.
        cache.invalidate(first)
        #expect(try await cache.open(url: "https://example.com/a", secret: "s").file == second.file)
        #expect(downloader.downloadCount == 2)
        #expect(FileManager.default.fileExists(atPath: second.file.path))

        cache.invalidate(second)
        #expect(!FileManager.default.fileExists(atPath: second.file.path))
        #expect(try await cache.open(url: "https://example.com/a", secret: "s").size == 3)
        #expect(downloader.downloadCount == 3)
    }
}
