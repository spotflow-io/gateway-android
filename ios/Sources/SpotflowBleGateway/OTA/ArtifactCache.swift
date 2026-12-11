import CryptoKit
import Foundation

/// The OTA artifacts the gateway has downloaded for its devices, as files in a directory of their own.
///
/// A device reads its artifact in small blocks over many minutes, gives up on a request after a while
/// (120 s in the Device SDK), reconnects, and resumes with a new transfer, and the protocol requires the
/// same bytes every time. So an artifact is downloaded once, completely, and served from here:
/// - a download runs in a task of its own, not in the request that started it, so it carries on when the
///   device times out or disconnects, and a later OPEN finds it done (or joins it);
/// - several devices updating to the same artifact share one download;
/// - a failed download is not remembered: the next OPEN tries again;
/// - nor is an artifact whose file was deleted behind the cache's back (iOS purges Caches when storage
///   runs low, and a gateway that replaces this one deletes its directory): the next OPEN downloads it
///   again, as does the one after a READ that could not read it (see `invalidate`).
///
/// At most `maxEntries` artifacts are kept; the least recently opened go first. Artifacts are not kept
/// across gateway runs: each cache keeps its files in a directory of its own under the shared root, which
/// it deletes when it is cleared, and before its first download it deletes what earlier runs left there.
final class ArtifactCache: @unchecked Sendable {
    static let category = "SpotflowOta"

    /// A downloaded artifact.
    struct Artifact: Sendable {
        let file: URL
        let size: Int64

        /// Reads [count] bytes at [offset]; throws if the file is gone (evicted, or deleted behind the cache's back).
        func read(offset: Int64, count: Int) throws -> Data {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(offset))
            // Not readData(ofLength:): it raises an Objective-C exception on an I/O error.
            let data = try handle.read(upToCount: count) ?? Data()
            guard data.count == count else { throw IOError("artifact shorter than expected") }
            return data
        }
    }

    private final class Entry: @unchecked Sendable {
        let download: Deferred<Artifact>
        let task: Task<Void, Never>
        var lastUsed: Int64

        init(download: Deferred<Artifact>, task: Task<Void, Never>, lastUsed: Int64) {
            self.download = download
            self.task = task
            self.lastUsed = lastUsed
        }
    }

    /// Largest artifact accepted; a larger one is refused with `tooLarge`.
    let maxArtifactBytes: Int64

    private let root: URL
    /// This cache's own directory under [root].
    private let directory: URL
    private let downloader: any ArtifactDownloader
    private let maxEntries: Int
    private let lock = Lock()
    private var entries: [String: Entry] = [:]
    private var clock: Int64 = 0
    private var nextFile = 0
    /// Set by `clear()`: the gateway is shutting down, and nothing more is downloaded.
    private var cleared = false
    /// Deletes what earlier runs left in [root]; every download waits for it, on first use.
    private var prepared: Task<Void, Never>?

    init(root: URL, downloader: any ArtifactDownloader, maxArtifactBytes: Int64, maxEntries: Int = 4) {
        self.root = root
        directory = root.appendingPathComponent("run-\(UUID().uuidString)", isDirectory: true)
        self.downloader = downloader
        self.maxArtifactBytes = maxArtifactBytes
        self.maxEntries = maxEntries
    }

    /// Returns the artifact at [url], downloading it unless it is here already or on its way. Throws
    /// `ArtifactDownloadError` with the status for the device.
    func open(url: String, secret: String) async throws -> Artifact {
        let artifact = try await openEntry(url: url, secret: secret)
        // Deleted behind the cache's back: downloaded again rather than handed out to fail every READ.
        guard !FileManager.default.fileExists(atPath: artifact.file.path) else { return artifact }
        Log.w(Self.category, "OTA artifact file gone, downloading it again")
        invalidate(artifact)
        return try await openEntry(url: url, secret: secret)
    }

    /// Forgets [artifact] and deletes its file, so that the next `open` downloads it again: for an artifact
    /// that can no longer be read whole, its file deleted or damaged behind the cache's back. Does nothing
    /// if the artifact is no longer here (evicted, or replaced already by a newer download, which stays).
    func invalidate(_ artifact: Artifact) {
        let removed = lock.withLock { () -> Bool in
            guard let match = entries.first(where: { Self.completed($0.value.download)?.file == artifact.file }) else {
                return false
            }
            entries.removeValue(forKey: match.key)
            return true
        }
        if removed { try? FileManager.default.removeItem(at: artifact.file) }
    }

    private func openEntry(url: String, secret: String) async throws -> Artifact {
        let key = Self.key(url, secret)
        let entry = try lock.withLock { () -> Entry in
            // A download started now would outlive the gateway, into a directory being deleted.
            if cleared { throw ArtifactDownloadError(.transientFailure, "the gateway is shutting down") }
            clock += 1
            if let existing = entries[key], !existing.download.isFailed {
                existing.lastUsed = clock
                return existing
            }
            let entry = startDownload(key: key, url: url, secret: secret)
            entries[key] = entry
            return entry
        }
        do {
            return try await entry.download.value()
        } catch is CancellationError where !entry.download.isCompleted {
            // Our caller gave up (its session ended); the download itself goes on for the next OPEN.
            throw CancellationError()
        } catch let error as ArtifactDownloadError {
            throw error
        } catch is CancellationError {
            throw ArtifactDownloadError(.transientFailure, "download canceled")
        } catch {
            throw ArtifactDownloadError(.transientFailure, "download failed: \(type(of: error))")
        }
    }

    /// Stops every download and deletes every artifact, in the background. Later opens fail.
    func clear() {
        let stopped = lock.withLock { () -> [Entry] in
            cleared = true
            defer { entries.removeAll() }
            return Array(entries.values)
        }
        for entry in stopped { entry.task.cancel() }
        let directory = self.directory
        Task.detached { try? FileManager.default.removeItem(at: directory) }
    }

    /// Must hold the lock.
    private func startDownload(key: String, url: String, secret: String) -> Entry {
        let directory = self.directory
        let file = directory.appendingPathComponent("artifact-\(nextFile)")
        nextFile += 1
        let download = Deferred<Artifact>()
        let prepared = prepareOnce()
        let downloader = self.downloader
        let maxBytes = maxArtifactBytes
        let task = Task { [weak self] in
            await prepared.value
            let started = Date()
            do {
                try Task.checkCancellation() // cleared: the directory is being deleted
                // Every time: the directory may have been deleted since, with the files in it.
                Self.createDirectory(directory)
                let size = try await downloader.download(url: url, secret: secret, maxBytes: maxBytes, target: file)
                Log.i(Self.category, "OTA artifact downloaded: \(size) bytes in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
                self?.evictOverflow(arriving: key)
                download.complete(Artifact(file: file, size: size))
            } catch {
                try? FileManager.default.removeItem(at: file) // what a failed download left
                if !(error is CancellationError) { Log.w(Self.category, "OTA artifact download failed: \(describe(error))") }
                download.fail(error)
            }
        }
        return Entry(download: download, task: task, lastUsed: clock)
    }

    /// Must hold the lock.
    private func prepareOnce() -> Task<Void, Never> {
        if let prepared { return prepared }
        let root = self.root
        let directory = self.directory
        let task = Task.detached {
            let fileManager = FileManager.default
            let earlier = (try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
            for item in earlier where item.lastPathComponent != directory.lastPathComponent {
                try? fileManager.removeItem(at: item)
            }
        }
        prepared = task
        return task
    }

    /// Creates [directory] (and the root) unless it exists.
    private static func createDirectory(_ directory: URL) {
        var attributes: [FileAttributeKey: Any] = [:]
        #if os(iOS)
        attributes[.protectionKey] = FileProtectionType.completeUntilFirstUserAuthentication
        #endif
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: attributes)
    }

    /// Makes room for the artifact [arriving] (whose download is about to complete): keeps at most
    /// `maxEntries` downloaded artifacts, dropping the least recently opened.
    private func evictOverflow(arriving: String) {
        let evicted = lock.withLock { () -> [Artifact] in
            let done = entries.filter { $0.key != arriving && Self.completed($0.value.download) != nil }
            let excess = max(0, done.count + 1 - maxEntries)
            let victims = done.sorted { $0.value.lastUsed < $1.value.lastUsed }.prefix(excess)
            for victim in victims { entries.removeValue(forKey: victim.key) }
            return victims.compactMap { Self.completed($0.value.download) }
        }
        for artifact in evicted { try? FileManager.default.removeItem(at: artifact.file) }
    }

    private static func completed(_ download: Deferred<Artifact>) -> Artifact? {
        if case let .success(artifact)? = download.outcome { return artifact }
        return nil
    }

    /// Identifies an artifact without keeping its URL or secret around in the clear.
    private static func key(_ url: String, _ secret: String) -> String {
        SHA256.hash(data: Data("\(url)\n\(secret)".utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
