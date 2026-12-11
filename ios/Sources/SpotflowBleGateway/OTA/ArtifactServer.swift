import Foundation

/// Answers one BLE session's artifact requests (OPEN, READ, CLOSE) from the cache.
///
/// The device drives the transfer and repeats a request (every 2 s in the Device SDK) until it gets its
/// response, each repetition being a new BLE message. A request that is already being handled (an OPEN
/// waiting for its download, typically) is therefore not handled again; one that was answered already is
/// answered again (the answer may have been lost). Answers to requests the device has stopped waiting
/// for are harmless: it matches responses to the request it is waiting for.
///
/// URLs and secrets are never logged.
final class ArtifactServer: @unchecked Sendable {
    static let category = "SpotflowOta"
    private static let maxTransfers = 4
    /// The protocol carries sizes and offsets as uint32.
    private static let maxArtifactSize = Int64(UInt32.max)

    private let cache: ArtifactCache
    private let deviceID: String
    private let send: @Sendable (Data) async throws -> Void
    /// The transfer under way, for the device's status; nil once it is closed.
    private let onProgress: @Sendable (FirmwareTransfer?) -> Void
    private let lock = Lock()
    /// Open transfers by ID. A device reopens with a new ID after a timeout, so old ones are capped.
    private var transfers: [UInt32: ArtifactCache.Artifact] = [:]
    private var transferOrder: [UInt32] = []
    /// Requests being handled right now.
    private var inProgress: Set<ArtifactProtocol.Header> = []

    init(
        cache: ArtifactCache,
        deviceID: String,
        send: @escaping @Sendable (Data) async throws -> Void,
        onProgress: @escaping @Sendable (FirmwareTransfer?) -> Void = { _ in }
    ) {
        self.cache = cache
        self.deviceID = deviceID
        self.send = send
        self.onProgress = onProgress
    }

    /// Handles one reassembled ARTIFACT_REQUEST in a task of [tasks], answering it through `send`.
    func handle(_ payload: Data, in tasks: TaskBag) {
        guard let request = ArtifactProtocol.parse(payload) else { return } // no header: nothing to answer to
        // A repetition of one under way.
        guard lock.withLock({ inProgress.insert(request.header).inserted }) else { return }
        let spawned = tasks.spawn { [self] in
            defer { _ = lock.withLock { inProgress.remove(request.header) } }
            let response = await respond(request)
            guard !Task.isCancelled else { return }
            do {
                try await send(response)
            } catch {
                Log.d(Self.category, "artifact response for \(deviceID) not sent: \(describe(error))")
            }
        }
        if spawned == nil { _ = lock.withLock { inProgress.remove(request.header) } }
    }

    private func respond(_ request: ArtifactProtocol.Request) async -> Data {
        switch request {
        case let .malformed(header, reason):
            Log.w(Self.category, "invalid artifact request from \(deviceID): \(reason)")
            return ArtifactProtocol.status(header, .invalidRequest)
        case let .open(header, url, secret):
            return await open(header, url: url, secret: secret)
        case let .read(header, offset, count):
            guard let artifact = lock.withLock({ transfers[header.transferID] }),
                  Int64(offset) + Int64(count) <= artifact.size else {
                return ArtifactProtocol.status(header, .invalidRequest)
            }
            let data: Data
            do {
                data = try artifact.read(offset: Int64(offset), count: count)
            } catch {
                // Evicted from the cache meanwhile, or deleted or damaged behind its back. The device reopens,
                // which downloads it again once the cache has forgotten it.
                Log.w(Self.category, "artifact for \(deviceID) no longer readable: \(describe(error))")
                _ = lock.withLock { removeTransfer(header.transferID) }
                cache.invalidate(artifact)
                return ArtifactProtocol.status(header, .transientFailure)
            }
            onProgress(FirmwareTransfer(sizeBytes: artifact.size, lastReadEndOffsetBytes: Int64(offset) + Int64(count)))
            return ArtifactProtocol.block(header, offset: offset, data: data)
        case let .close(header, consumed, complete):
            // Answered even for a transfer already closed: the device repeats CLOSE if the answer was lost.
            let artifact = lock.withLock { removeTransfer(header.transferID) }
            if artifact != nil {
                Log.i(Self.category, "artifact transfer to \(deviceID) \(complete ? "complete" : "interrupted at \(consumed) bytes")")
            }
            onProgress(nil)
            return ArtifactProtocol.status(header, .ok)
        }
    }

    private func open(_ header: ArtifactProtocol.Header, url: String, secret: String) async -> Data {
        onProgress(FirmwareTransfer(sizeBytes: nil, lastReadEndOffsetBytes: 0))
        let artifact: ArtifactCache.Artifact
        do {
            artifact = try await cache.open(url: url, secret: secret)
        } catch let error as ArtifactDownloadError {
            onProgress(nil)
            return ArtifactProtocol.status(header, error.status)
        } catch {
            // Cancelled: the session is ending, and the answer won't be sent.
            onProgress(nil)
            return ArtifactProtocol.status(header, .transientFailure)
        }
        guard artifact.size <= Self.maxArtifactSize else {
            onProgress(nil)
            return ArtifactProtocol.status(header, .tooLarge)
        }
        lock.withLock {
            transfers[header.transferID] = artifact
            transferOrder.removeAll { $0 == header.transferID }
            transferOrder.append(header.transferID)
            while transferOrder.count > Self.maxTransfers { transfers.removeValue(forKey: transferOrder.removeFirst()) }
        }
        Log.i(Self.category, "artifact transfer to \(deviceID) opened (\(artifact.size) bytes)")
        onProgress(FirmwareTransfer(sizeBytes: artifact.size, lastReadEndOffsetBytes: 0))
        return ArtifactProtocol.opened(header, size: UInt32(artifact.size))
    }

    /// Must hold the lock.
    @discardableResult
    private func removeTransfer(_ id: UInt32) -> ArtifactCache.Artifact? {
        transferOrder.removeAll { $0 == id }
        return transfers.removeValue(forKey: id)
    }
}
