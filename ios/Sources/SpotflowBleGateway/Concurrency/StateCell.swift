import Foundation

/// A current value that tasks can wait on, like Kotlin's `MutableStateFlow`: [first(where:)] waits for
/// a value that matches, [updates()] streams the current value and every later one.
final class StateCell<Value: Sendable>: @unchecked Sendable {
    private struct Waiter {
        let matches: @Sendable (Value) -> Bool
        let continuation: CheckedContinuation<Value, any Error>
    }

    private let lock = Lock()
    private var stored: Value
    private var waiters: [UInt64: Waiter] = [:]
    private var subscribers: [UInt64: AsyncStream<Value>.Continuation] = [:]
    private var nextID: UInt64 = 0

    init(_ value: Value) {
        stored = value
    }

    var value: Value {
        get { lock.withLock { stored } }
        set { update { $0 = newValue } }
    }

    /// How many are waiting in `first(where:)`.
    var waiterCount: Int {
        lock.withLock { waiters.count }
    }

    /// Changes the value under the lock, then wakes whoever waits for it.
    func update(_ change: (inout Value) -> Void) {
        let (value, woken) = lock.withLock { () -> (Value, [Waiter]) in
            change(&stored)
            let value = stored
            let woken = waiters.filter { $0.value.matches(value) }
            for id in woken.keys { waiters.removeValue(forKey: id) }
            // Under the lock, so that concurrent updates reach subscribers in the order they were made: a
            // stream that keeps only the newest value must end with the current one. Yielding never blocks.
            for stream in subscribers.values { stream.yield(value) }
            return (value, Array(woken.values))
        }
        for waiter in woken { waiter.continuation.resume(returning: value) }
    }

    /// Sets [newValue] only if the current value [matches]; returns whether it did.
    @discardableResult
    func compareAndSet(where matches: (Value) -> Bool, to newValue: Value) -> Bool {
        var changed = false
        update { value in
            if matches(value) {
                value = newValue
                changed = true
            }
        }
        return changed
    }

    /// Waits for the first value, current or later, that [matches]. Cancellable.
    func first(where matches: @escaping @Sendable (Value) -> Bool) async throws -> Value {
        let id = lock.withLock { () -> UInt64 in
            nextID += 1
            return nextID
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Value, any Error>) in
                let ready: Result<Value, any Error>? = lock.withLock {
                    if matches(stored) { return .success(stored) }
                    if Task.isCancelled { return .failure(CancellationError()) }
                    waiters[id] = Waiter(matches: matches, continuation: continuation)
                    return nil
                }
                if let ready { continuation.resume(with: ready) }
            }
        } onCancel: {
            let waiter = lock.withLock { waiters.removeValue(forKey: id) }
            waiter?.continuation.resume(throwing: CancellationError())
        }
    }

    /// The current value, then every later one, newest first when the consumer is slow.
    func updates() -> AsyncStream<Value> {
        let (stream, continuation) = makeAsyncStream(of: Value.self, bufferingPolicy: .bufferingNewest(1))
        let id = lock.withLock { () -> UInt64 in
            nextID += 1
            subscribers[nextID] = continuation
            continuation.yield(stored)
            return nextID
        }
        continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            _ = self.lock.withLock { self.subscribers.removeValue(forKey: id) }
        }
        return stream
    }
}

/// A stream and its continuation (`AsyncStream.makeStream` needs a newer OS than iOS 15).
func makeAsyncStream<Element>(
    of _: Element.Type,
    bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy
) -> (AsyncStream<Element>, AsyncStream<Element>.Continuation) {
    var continuation: AsyncStream<Element>.Continuation!
    let stream = AsyncStream<Element>(bufferingPolicy: bufferingPolicy) { continuation = $0 }
    return (stream, continuation)
}

extension StateCell where Value == Bool {
    /// Waits until the value is [expected].
    func wait(for expected: Bool) async throws {
        _ = try await first { $0 == expected }
    }
}
