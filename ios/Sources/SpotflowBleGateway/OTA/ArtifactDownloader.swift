import Foundation

/// Downloads OTA artifacts on the devices' behalf. A seam so that tests need no web server.
protocol ArtifactDownloader: Sendable {
    /// Downloads the artifact at [url] into [target] (replacing it) and returns its size. Throws
    /// `ArtifactDownloadError` with the status to report to the device.
    func download(url: String, secret: String, maxBytes: Int64, target: URL) async throws -> Int64
}

/// A failed download, and what the device is told about it.
struct ArtifactDownloadError: Error, CustomStringConvertible {
    let status: ArtifactProtocol.Status
    let description: String

    init(_ status: ArtifactProtocol.Status, _ description: String) {
        self.status = status
        self.description = description
    }
}

/// Downloads over HTTPS with `Authorization: OtaSecret <secret>`, as the Spotflow OTA protocol specifies.
///
/// - Redirects are followed (up to `maxRedirects`), HTTPS only; the secret goes only to the URL's own
///   host, never to the host it redirects to (typically storage that authorizes by a signed URL).
/// - A transfer cut off midway resumes where it stopped with an HTTP Range request, if the server allows.
/// - Nothing logged here contains the URL or the secret.
struct HTTPArtifactDownloader: ArtifactDownloader {
    private static let maxAttempts = 3
    private static let maxRedirects = 5

    /// Plain HTTP is refused unless this is set, for tests against a local server.
    var allowCleartext = false
    var connectTimeout: TimeInterval = 15
    var readTimeout: TimeInterval = 30

    func download(url: String, secret: String, maxBytes: Int64, target: URL) async throws -> Int64 {
        let origin = try parse(url)
        try? FileManager.default.removeItem(at: target)
        var lastFailure: ArtifactDownloadError?
        for _ in 0..<Self.maxAttempts {
            try Task.checkCancellation()
            do {
                return try await attempt(origin: origin, secret: secret, maxBytes: maxBytes, target: target)
            } catch let error as ArtifactDownloadError where error.status == .transientFailure {
                // Only a transfer the network broke off is worth another go right away.
                lastFailure = error
            }
        }
        // A transfer cancelled during the last attempt fails like the others: say why.
        try Task.checkCancellation()
        throw lastFailure ?? ArtifactDownloadError(.transientFailure, "download failed")
    }

    /// One request (and its redirects), resuming from what [target] already holds.
    private func attempt(origin: URL, secret: String, maxBytes: Int64, target: URL) async throws -> Int64 {
        let resumeFrom = fileSize(target)
        var url = origin
        var redirects = 0
        while true {
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: readTimeout)
            request.httpMethod = "GET"
            if Self.sameOrigin(url, origin) { request.setValue("OtaSecret \(secret)", forHTTPHeaderField: "Authorization") }
            if resumeFrom > 0 { request.setValue("bytes=\(resumeFrom)-", forHTTPHeaderField: "Range") }
            // URLSession asks for compression and hands over decompressed bytes, while Content-Length and
            // Range count compressed ones: ask for the bytes as stored, so sizes and offsets agree.
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")

            let result = try await Transfer.run(request, target: target, resumeFrom: resumeFrom, maxBytes: maxBytes,
                                                connectTimeout: connectTimeout)
            switch result {
            case let .redirect(location):
                guard let location else { throw ArtifactDownloadError(.invalidRequest, "redirect without a location") }
                redirects += 1
                guard redirects <= Self.maxRedirects else { throw ArtifactDownloadError(.invalidRequest, "too many redirects") }
                guard let next = URL(string: location, relativeTo: url)?.absoluteURL else {
                    throw ArtifactDownloadError(.invalidRequest, "invalid redirect")
                }
                url = try parse(next.absoluteString)
            case let .received(total, already, declared):
                if let declared, total != already + declared {
                    throw ArtifactDownloadError(.transientFailure, "transfer ended after \(total) bytes")
                }
                guard total > 0 else { throw ArtifactDownloadError(.invalidRequest, "empty artifact") }
                return total
            case .rangeNotSatisfiable:
                // What we have may already be all of it, or the artifact changed: start over.
                try? FileManager.default.removeItem(at: target)
                throw ArtifactDownloadError(.transientFailure, "range not satisfiable")
            case let .status(code):
                throw ArtifactDownloadError(Self.status(for: code), "HTTP \(code)")
            }
        }
    }

    private func parse(_ string: String) throws -> URL {
        guard let url = URL(string: string), let scheme = url.scheme?.lowercased(), url.host != nil else {
            throw ArtifactDownloadError(.invalidRequest, "not a URL")
        }
        guard scheme == "https" || (scheme == "http" && allowCleartext) else {
            throw ArtifactDownloadError(.invalidRequest, "not an HTTPS URL")
        }
        return url
    }

    private func fileSize(_ url: URL) -> Int64 {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
        return size ?? 0
    }

    private static func sameOrigin(_ a: URL, _ b: URL) -> Bool {
        func port(_ url: URL) -> Int { url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80) }
        return a.scheme?.lowercased() == b.scheme?.lowercased() && a.host?.lowercased() == b.host?.lowercased() && port(a) == port(b)
    }

    private static func status(for code: Int) -> ArtifactProtocol.Status {
        switch code {
        case 400: .invalidRequest
        case 401, 403, 404, 410: .accessDenied
        case 413: .tooLarge
        case 408, 425, 429, 500...599: .transientFailure
        default: .accessDenied
        }
    }
}

/// One HTTP request, streamed into the target file, without following redirects.
private final class Transfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum Result: Sendable {
        case redirect(location: String?)
        /// 200 or 206: [total] bytes in the file, [already] of them from before, [declared] by the server.
        case received(total: Int64, already: Int64, declared: Int64?)
        case rangeNotSatisfiable
        case status(Int)
    }

    private let target: URL
    private let resumeFrom: Int64
    private let maxBytes: Int64
    private let lock = Lock()
    private var continuation: CheckedContinuation<Result, any Error>?
    private var statusCode: Int?
    private var location: String?
    private var file: FileHandle?
    private var already: Int64 = 0
    private var declared: Int64?
    private var total: Int64 = 0
    private var failure: ArtifactDownloadError?

    private init(target: URL, resumeFrom: Int64, maxBytes: Int64) {
        self.target = target
        self.resumeFrom = resumeFrom
        self.maxBytes = maxBytes
    }

    static func run(_ request: URLRequest, target: URL, resumeFrom: Int64, maxBytes: Int64, connectTimeout: TimeInterval) async throws -> Result {
        let transfer = Transfer(target: target, resumeFrom: resumeFrom, maxBytes: maxBytes)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = max(connectTimeout, request.timeoutInterval)
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration, delegate: transfer, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                transfer.lock.withLock { transfer.continuation = continuation }
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        // Not followed here: the next request decides whether it gets the secret.
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            lock.withLock { failure = ArtifactDownloadError(.transientFailure, "not an HTTP response") }
            completionHandler(.cancel)
            return
        }
        let code = http.statusCode
        let declaredLength = http.expectedContentLength >= 0 ? http.expectedContentLength : nil
        let disposition: URLSession.ResponseDisposition = lock.withLock {
            statusCode = code
            location = http.value(forHTTPHeaderField: "Location")
            switch code {
            case 200:
                return open(append: false, declaredLength: declaredLength)
            case 206:
                // Only a continuation of exactly what we have is usable.
                let range = http.value(forHTTPHeaderField: "Content-Range") ?? ""
                guard resumeFrom > 0, range.hasPrefix("bytes \(resumeFrom)-") else {
                    try? FileManager.default.removeItem(at: target) // start over next time
                    failure = ArtifactDownloadError(.transientFailure, "unusable partial response")
                    return .cancel
                }
                return open(append: true, declaredLength: declaredLength)
            default:
                return .cancel
            }
        }
        completionHandler(disposition)
    }

    /// Must hold the lock.
    private func open(append: Bool, declaredLength: Int64?) -> URLSession.ResponseDisposition {
        already = append ? resumeFrom : 0
        declared = declaredLength
        total = already
        // Not `already + declaredLength`: the server's length can be anything, and the sum would trap.
        if let declaredLength, declaredLength > maxBytes - already {
            failure = ArtifactDownloadError(.tooLarge, "artifact over \(maxBytes) bytes (\(declaredLength) bytes after the first \(already))")
            return .cancel
        }
        if !append { try? FileManager.default.removeItem(at: target) }
        if !FileManager.default.fileExists(atPath: target.path) {
            FileManager.default.createFile(atPath: target.path, contents: nil)
        }
        // The throwing FileHandle calls: the older ones raise an Objective-C exception on an I/O error,
        // which crashes the app.
        do {
            let handle = try FileHandle(forWritingTo: target)
            try handle.seekToEnd()
            file = handle
        } catch {
            failure = ArtifactDownloadError(.transientFailure, "cannot write the artifact")
            return .cancel
        }
        return .allow
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let stop = lock.withLock { () -> Bool in
            guard failure == nil, let file else { return false }
            total += Int64(data.count)
            if total > maxBytes {
                failure = ArtifactDownloadError(.tooLarge, "artifact over \(maxBytes) bytes")
                return true
            }
            do {
                try file.write(contentsOf: data)
            } catch {
                // E.g. the storage is full. What was written stays: the next attempt resumes from it.
                failure = ArtifactDownloadError(.transientFailure, "cannot write the artifact")
                return true
            }
            return false
        }
        if stop { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let (continuation, outcome) = lock.withLock { () -> (CheckedContinuation<Result, any Error>?, Swift.Result<Result, any Error>) in
            try? file?.close()
            file = nil
            let continuation = self.continuation
            self.continuation = nil
            if let failure {
                if failure.status == .tooLarge { try? FileManager.default.removeItem(at: target) }
                return (continuation, .failure(failure))
            }
            guard let statusCode else {
                let reason = error.map { ($0 as NSError).code == NSURLErrorCancelled ? "cancelled" : "no response" } ?? "no response"
                return (continuation, .failure(ArtifactDownloadError(.transientFailure, reason)))
            }
            switch statusCode {
            case 300...399:
                return (continuation, .success(.redirect(location: location)))
            case 200, 206:
                // Keep what arrived: the next attempt continues from there.
                if error != nil { return (continuation, .failure(ArtifactDownloadError(.transientFailure, "transfer interrupted after \(total) bytes"))) }
                return (continuation, .success(.received(total: total, already: already, declared: declared)))
            case 416:
                return (continuation, .success(.rangeNotSatisfiable))
            default:
                return (continuation, .success(.status(statusCode)))
            }
        }
        continuation?.resume(with: outcome)
    }
}
