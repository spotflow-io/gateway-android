import Foundation

/// Where the gateway's waits and timeouts take their time from: the system clock, or a manual one in
/// tests. Milliseconds, since Swift's `Clock` and `Duration` need iOS 16.
protocol GatewayClock: Sendable {
    /// Milliseconds on a monotonic clock.
    var nowMilliseconds: Int64 { get }

    /// Suspends for [milliseconds]. Throws `CancellationError` if cancelled.
    func sleep(milliseconds: Int64) async throws
}

struct SystemClock: GatewayClock {
    var nowMilliseconds: Int64 {
        Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000)
    }

    func sleep(milliseconds: Int64) async throws {
        try await Task.sleep(nanoseconds: UInt64(max(0, milliseconds)) * 1_000_000)
    }
}

/// Runs [operation] for at most [milliseconds]; returns nil if it did not finish in time. The
/// operation is cancelled then, and this returns once it has stopped, so it must react to cancellation.
func withTimeout<T: Sendable>(
    milliseconds: Int64,
    clock: any GatewayClock,
    _ operation: @escaping @Sendable () async throws -> T
) async throws -> T? {
    try await withThrowingTaskGroup(of: Optional<T>.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await clock.sleep(milliseconds: milliseconds)
            return nil
        }
        defer { group.cancelAll() }
        guard let first = try await group.next() else { return nil }
        return first
    }
}

/// Runs [operation] in a task of its own, so that it is not cancelled with the caller, and waits for it.
/// For cleanup that must complete, like Kotlin's `withContext(NonCancellable)`.
@discardableResult
func nonCancellable<T: Sendable>(_ operation: @escaping @Sendable () async -> T) async -> T {
    await Task { await operation() }.value
}

/// Unstructured tasks that are cancelled and awaited together, like the children of a Kotlin `Job`.
final class TaskBag: @unchecked Sendable {
    private let lock = Lock()
    private var tasks: [UInt64: Task<Void, Never>] = [:]
    private var nextID: UInt64 = 0
    private var cancelled = false

    init() {}

    var isCancelled: Bool {
        lock.withLock { cancelled }
    }

    /// Starts [operation]; returns nil (and does not start it) once the bag is cancelled.
    @discardableResult
    func spawn(_ operation: @escaping @Sendable () async -> Void) -> Task<Void, Never>? {
        lock.withLock { () -> Task<Void, Never>? in
            guard !cancelled else { return nil }
            nextID += 1
            let id = nextID
            let task = Task { [weak self] in
                await operation()
                guard let self else { return }
                _ = self.lock.withLock { self.tasks.removeValue(forKey: id) }
            }
            tasks[id] = task
            return task
        }
    }

    /// Cancels every task, and refuses new ones.
    func cancelAll() {
        let running = lock.withLock { () -> [Task<Void, Never>] in
            cancelled = true
            return Array(tasks.values)
        }
        for task in running { task.cancel() }
    }

    /// Waits for every task started so far.
    func join() async {
        let running = lock.withLock { Array(tasks.values) }
        for task in running { await task.value }
    }
}

/// Waits for whichever of [first] and [second] completes first; true for [first]. Cancellable.
func firstCompleted<A: Sendable, B: Sendable>(_ first: Deferred<A>, _ second: Deferred<B>) async throws -> Bool {
    if first.isCompleted { return true }
    if second.isCompleted { return false }
    return try await withThrowingTaskGroup(of: Bool.self) { group in
        group.addTask {
            await first.join()
            try Task.checkCancellation()
            return true
        }
        group.addTask {
            await second.join()
            try Task.checkCancellation()
            return false
        }
        defer { group.cancelAll() }
        return try await group.next() ?? false
    }
}
