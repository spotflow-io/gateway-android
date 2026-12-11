import Foundation
import Network

/// A minimal HTTP/1.1 server on a local TCP port, scripted by a test: it answers the requests it receives,
/// in order, with the raw responses it was given, and closes each connection after its response.
final class ScriptedHTTPServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "scripted-http-server")
    private let listener: NWListener
    private let lock = NSLock()
    private var responses: [@Sendable (_ request: String) -> Data] = []
    private var requests: [String] = []

    /// A server listening on a free local port.
    static func start() async throws -> ScriptedHTTPServer {
        let server = try ScriptedHTTPServer()
        await startListening(server.listener, on: server.queue)
        return server
    }

    private init() throws {
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
    }

    var url: String { "http://127.0.0.1:\(listener.port?.rawValue ?? 0)/artifact" }

    func stop() {
        listener.cancel()
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// Answers the next request with [head] (the status line and headers, without the blank line), then
    /// [body]. The connection closes after it, also when [body] is shorter than the length declared.
    func respond(_ head: String, body: Data = Data()) {
        respond { _ in (head, body) }
    }

    /// Answers the next request with what [answer] makes of its head.
    func respond(_ answer: @escaping @Sendable (_ request: String) -> (head: String, body: Data)) {
        locked {
            responses.append { request in
                let (head, body) = answer(request)
                return Data((head + "\r\n\r\n").utf8) + body
            }
        }
    }

    /// The first byte a request asks for with `Range: bytes=<first>-`, if it does.
    static func rangeStart(_ request: String) -> Int? {
        request.lowercased().components(separatedBy: "\r\n")
            .first { $0.hasPrefix("range: bytes=") }
            .flatMap { Int($0.dropFirst("range: bytes=".count).prefix { $0.isNumber }) }
    }

    /// The head of every request received, in order.
    var receivedRequests: [String] { locked { requests } }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(on: connection, buffer: Data())
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            guard let self else { return }
            let buffer = buffer + (data ?? Data())
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
                let answer = self.locked { () -> (@Sendable (String) -> Data)? in
                    self.requests.append(head)
                    return self.responses.isEmpty ? nil : self.responses.removeFirst()
                }
                let response = answer?(head) ?? Data("HTTP/1.1 500 Unscripted\r\nContent-Length: 0\r\n\r\n".utf8)
                // Closed a little later: a client that loses the connection at once may drop the part of a
                // cut-off body it has not handed over yet, and a resume would then have nothing to resume.
                connection.send(content: response, completion: .contentProcessed { [queue = self.queue] _ in
                    queue.asyncAfter(deadline: .now() + 0.2) { connection.cancel() }
                })
            } else if complete || error != nil {
                connection.cancel()
            } else {
                self.receive(on: connection, buffer: buffer)
            }
        }
    }
}
