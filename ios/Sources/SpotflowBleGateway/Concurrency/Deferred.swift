import Foundation

/// A value that is completed once, by anyone, and awaited by any number of tasks. Waiting is
/// cancellable: a cancelled waiter throws `CancellationError` and the value is left alone.
final class Deferred<Value: Sendable>: @unchecked Sendable {
    private let lock = Lock()
    private var result: Result<Value, any Error>?
    private var waiters: [UInt64: CheckedContinuation<Value, any Error>] = [:]
    private var nextWaiter: UInt64 = 0

    init() {}

    var isCompleted: Bool {
        lock.withLock { result != nil }
    }

    /// The outcome, if completed.
    var outcome: Result<Value, any Error>? {
        lock.withLock { result }
    }

    /// Whether it completed with an error.
    var isFailed: Bool {
        if case .failure = outcome { return true }
        return false
    }

    @discardableResult
    func complete(_ value: Value) -> Bool {
        resolve(.success(value))
    }

    @discardableResult
    func fail(_ error: any Error) -> Bool {
        resolve(.failure(error))
    }

    @discardableResult
    func resolve(_ outcome: Result<Value, any Error>) -> Bool {
        let resumed: [CheckedContinuation<Value, any Error>]? = lock.withLock {
            guard result == nil else { return nil }
            result = outcome
            defer { waiters.removeAll() }
            return Array(waiters.values)
        }
        guard let resumed else { return false }
        for waiter in resumed { waiter.resume(with: outcome) }
        return true
    }

    /// Waits for the value. Throws the error it was failed with, or `CancellationError`.
    func value() async throws -> Value {
        if let result = outcome { return try result.get() }
        let id = lock.withLock { () -> UInt64 in
            nextWaiter += 1
            return nextWaiter
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Value, any Error>) in
                let ready: Result<Value, any Error>? = lock.withLock {
                    if let result { return result }
                    if Task.isCancelled { return .failure(CancellationError()) }
                    waiters[id] = continuation
                    return nil
                }
                if let ready { continuation.resume(with: ready) }
            }
        } onCancel: {
            let waiter = lock.withLock { waiters.removeValue(forKey: id) }
            waiter?.resume(throwing: CancellationError())
        }
    }

    /// Waits until it is completed, however; returns early only when cancelled.
    func join() async {
        _ = try? await value()
    }
}

/// Suspends until the task is cancelled, then throws `CancellationError`.
func awaitCancellation() async throws -> Never {
    try await Deferred<Void>().value()
    fatalError("unreachable: the deferred is never completed")
}
