import Foundation
@testable import SpotflowBleGateway

/// A clock that only moves when a test advances it. Sleepers wake in deadline order.
final class ManualClock: GatewayClock, @unchecked Sendable {
    private typealias Sleeper = (deadline: Int64, continuation: CheckedContinuation<Void, any Error>)

    private let lock = NSLock()
    private var now: Int64 = 0
    private var sleepers: [UInt64: Sleeper] = [:]
    private var nextID: UInt64 = 0

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    var nowMilliseconds: Int64 { locked { now } }

    /// How many tasks are sleeping on this clock.
    var sleeperCount: Int { locked { sleepers.count } }

    /// How many tasks are sleeping until [deadline], e.g. on a timeout of their own.
    func sleepersUntil(_ deadline: Int64) -> Int {
        locked { sleepers.values.filter { $0.deadline == deadline }.count }
    }

    func sleep(milliseconds: Int64) async throws {
        let (id, deadline) = locked { () -> (UInt64, Int64) in
            nextID += 1
            return (nextID, now + max(0, milliseconds))
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let ready: Result<Void, any Error>? = locked {
                    if Task.isCancelled { return .failure(CancellationError()) }
                    if deadline <= now { return .success(()) }
                    sleepers[id] = (deadline, continuation)
                    return nil
                }
                if let ready { continuation.resume(with: ready) }
            }
        } onCancel: {
            let sleeper = locked { sleepers.removeValue(forKey: id) }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }

    /// Moves time forward by [milliseconds], waking every sleeper whose deadline passes, in order, and
    /// letting the woken tasks run before moving on.
    func advance(by milliseconds: Int64) async {
        let target = locked { now + milliseconds }
        while true {
            await settle()
            let due = locked { () -> [Sleeper]? in
                guard let earliest = sleepers.values.map(\.deadline).filter({ $0 <= target }).min() else { return nil }
                now = max(now, earliest)
                let due = sleepers.filter { $0.value.deadline <= now }
                for id in due.keys { sleepers.removeValue(forKey: id) }
                return Array(due.values)
            }
            guard let due else { break }
            for sleeper in due { sleeper.continuation.resume() }
        }
        locked { now = max(now, target) }
        await settle()
    }
}

/// Lets tasks that are ready to run do so.
func settle() async {
    for _ in 0..<5 {
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(nanoseconds: 2_000_000)
    }
}

struct TimedOut: Error, CustomStringConvertible {
    let description: String
}

/// Waits (in real time) until [condition] holds. The timeout only bounds a failing test: one that passes
/// returns as soon as the condition holds. It is generous because the iOS Simulator of a CI runner runs
/// every suite at once on a few cores, so what takes milliseconds on a Mac takes seconds there.
func eventually(
    _ what: String = "condition",
    timeout: TimeInterval = 30,
    _ condition: () async throws -> Bool
) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if try await condition() { return }
        try await Task.sleep(nanoseconds: 5_000_000)
    }
    if try await condition() { return }
    throw TimedOut(description: "timed out waiting for \(what)")
}

/// A fresh, empty directory for one test.
func temporaryDirectory() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("spotflow-tests-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}
