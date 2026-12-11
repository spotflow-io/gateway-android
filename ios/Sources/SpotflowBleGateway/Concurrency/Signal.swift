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
    /// What waits for the lock: a task in `acquire()`, or a job from `enqueue(_:)`.
    private enum Waiter {
        case task(CheckedContinuation<Void, any Error>)
        case job(@Sendable () async -> Void)
    }

    private let lock = Lock()
    private var locked = false
    private var waiters: [(id: UInt64, waiter: Waiter)] = []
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
                    waiters.append((id: id, waiter: .task(continuation)))
                    return nil
                }
                if let ready { continuation.resume(with: ready) }
            }
        } onCancel: {
            let waiter: CheckedContinuation<Void, any Error>? = lock.withLock {
                guard let index = waiters.firstIndex(where: { $0.id == id }),
                      case let .task(continuation) = waiters[index].waiter else { return nil }
                waiters.remove(at: index)
                return continuation
            }
            waiter?.resume(throwing: CancellationError())
        }
    }

    /// Takes a place in line at once, without suspending, and runs [job] with the lock once it is granted,
    /// in a task of its own; the lock is released when [job] returns. For callers whose order must be the
    /// order they call in: tasks start in no particular order, so a task that acquires may lose its place.
    func enqueue(_ job: @escaping @Sendable () async -> Void) {
        let granted = lock.withLock { () -> Bool in
            if !locked {
                locked = true
                return true
            }
            nextID += 1
            waiters.append((id: nextID, waiter: .job(job)))
            return false
        }
        if granted { run(job) }
    }

    /// Hands the lock to the next waiter, if any.
    func release() {
        let next: Waiter? = lock.withLock {
            if waiters.isEmpty {
                locked = false
                return nil
            }
            return waiters.removeFirst().waiter
        }
        switch next {
        case let .task(continuation)?:
            continuation.resume()
        case let .job(job)?:
            run(job)
        case nil:
            break
        }
    }

    private func run(_ job: @escaping @Sendable () async -> Void) {
        Task {
            await job()
            self.release()
        }
    }

    func withLock<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        try await acquire()
        defer { release() }
        return try await body()
    }
}
