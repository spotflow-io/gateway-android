import Foundation

/// A conflated wake-up, like Kotlin's `Channel<Unit>(CONFLATED)`: [notify] wakes one waiter, or is
/// remembered (once) until someone waits.
final class Signal: @unchecked Sendable {
    private let lock = Lock()
    private var pending = false
    private var waiters: [(id: UInt64, continuation: CheckedContinuation<Void, any Error>)] = []
    private var nextID: UInt64 = 0

    init() {}

    func notify() {
        let woken: CheckedContinuation<Void, any Error>? = lock.withLock {
            if waiters.isEmpty {
                pending = true
                return nil
            }
            return waiters.removeFirst().continuation
        }
        woken?.resume()
    }

    /// Returns once notified (at once if a notification is pending). Cancellable.
    func wait() async throws {
        let id = lock.withLock { () -> UInt64 in
            nextID += 1
            return nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let ready: Result<Void, any Error>? = lock.withLock {
                    if pending {
                        pending = false
                        return .success(())
                    }
                    if Task.isCancelled { return .failure(CancellationError()) }
                    waiters.append((id, continuation))
                    return nil
                }
                if let ready { continuation.resume(with: ready) }
            }
        } onCancel: {
            let waiter: CheckedContinuation<Void, any Error>? = lock.withLock {
                guard let index = waiters.firstIndex(where: { $0.id == id }) else { return nil }
                return waiters.remove(at: index).continuation
            }
            waiter?.resume(throwing: CancellationError())
        }
    }
}

/// A lock held across suspension points, granted in FIFO order. Waiting for it is cancellable.
final class AsyncMutex: @unchecked Sendable {
    private let lock = Lock()
    private var locked = false
    private var waiters: [(id: UInt64, continuation: CheckedContinuation<Void, any Error>)] = []
    private var nextID: UInt64 = 0

    init() {}

    /// How many are waiting for the lock.
    var waiterCount: Int {
        lock.withLock { waiters.count }
    }

    func acquire() async throws {
        let id = lock.withLock { () -> UInt64 in
            nextID += 1
            return nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let ready: Result<Void, any Error>? = lock.withLock {
                    if !locked {
                        locked = true
                        return .success(())
                    }
                    if Task.isCancelled { return .failure(CancellationError()) }
                    waiters.append((id, continuation))
                    return nil
                }
                if let ready { continuation.resume(with: ready) }
            }
        } onCancel: {
            let waiter: CheckedContinuation<Void, any Error>? = lock.withLock {
                guard let index = waiters.firstIndex(where: { $0.id == id }) else { return nil }
                return waiters.remove(at: index).continuation
            }
            waiter?.resume(throwing: CancellationError())
        }
    }

    /// Hands the lock to the next waiter, if any.
    func release() {
        let next: CheckedContinuation<Void, any Error>? = lock.withLock {
            if waiters.isEmpty {
                locked = false
                return nil
            }
            return waiters.removeFirst().continuation
        }
        next?.resume()
    }

    func withLock<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        try await acquire()
        defer { release() }
        return try await body()
    }
}
