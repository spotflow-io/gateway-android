import Foundation

/// A mutual-exclusion lock for short critical sections that never suspend.
final class Lock: @unchecked Sendable {
    private let lock: NSLocking

    /// A recursive lock can be taken again by the thread that holds it, like a JVM monitor.
    init(recursive: Bool = false) {
        lock = recursive ? NSRecursiveLock() : NSLock()
    }

    func withLock<R>(_ body: () throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}

/// A value that is only read and written under its own lock.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func withLock<R>(_ body: (inout Value) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value)
    }

    var current: Value {
        withLock { $0 }
    }

    func set(_ newValue: Value) {
        withLock { $0 = newValue }
    }
}
