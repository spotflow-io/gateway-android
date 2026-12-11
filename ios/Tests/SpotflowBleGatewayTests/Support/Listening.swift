import Foundation
import Network

/// Starts [listener] on [queue] and returns once it is ready (or has failed), after 5 s at most, without
/// blocking a thread while it waits. Tests run on Swift's cooperative pool, which has one thread per core:
/// on a runner with few cores, a test server that blocked one while starting starved the tests running
/// alongside it for as long as it waited.
func startListening(_ listener: NWListener, on queue: DispatchQueue) async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        let once = ResumeOnce(continuation)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed, .cancelled: once.resume()
            default: break
            }
        }
        listener.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 5) { once.resume() }
    }
}

/// Resumes a continuation the first time it is asked to. Used only on the listener's serial queue.
private final class ResumeOnce: @unchecked Sendable {
    private var continuation: CheckedContinuation<Void, Never>?

    init(_ continuation: CheckedContinuation<Void, Never>) {
        self.continuation = continuation
    }

    func resume() {
        continuation?.resume()
        continuation = nil
    }
}
