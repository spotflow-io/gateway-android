import Foundation

/// A device relayed over a host-owned link; returned by ``SpotflowGateway/attach(_:)``.
public final class Attachment: @unchecked Sendable {
    /// The peripheral's CoreBluetooth identifier.
    public let peripheralID: UUID

    private let cell = StateCell<AttachmentState>(.starting)
    private let detacher: @Sendable (Attachment) -> Void

    init(peripheralID: UUID, detacher: @escaping @Sendable (Attachment) -> Void) {
        self.peripheralID = peripheralID
        self.detacher = detacher
    }

    /// Lifecycle of this attachment only. The final value is retained after cleanup.
    public var state: AttachmentState {
        cell.value
    }

    /// The current state, then every later one; finishes after ``AttachmentState/ended(_:)``.
    public var stateUpdates: AsyncStream<AttachmentState> {
        let states = cell.updates()
        return AsyncStream { continuation in
            let task = Task {
                for await state in states {
                    continuation.yield(state)
                    if case .ended = state { break }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Waits for the relay session to end and returns why. The gateway waits up to 2 s for best-effort
    /// TX notification cleanup; this does not guarantee notifications are off or the link is
    /// disconnected. Cancelling the waiter throws `CancellationError`; it does not detach the session.
    public func awaitEnd() async throws -> AttachmentEnd {
        let ended = try await cell.first { if case .ended = $0 { true } else { false } }
        guard case let .ended(end) = ended else { preconditionFailure("not ended") }
        return end
    }

    /// Stops relaying this attachment (not a newer one for the same peripheral) and turns the device's
    /// TX Stream notifications off if possible. Returns at once; ``awaitEnd()`` gives the outcome. The
    /// host owns the link, and data already buffered is still uploaded. The device leaves
    /// ``SpotflowGateway/diagnosticsSnapshot()`` until it is attached again.
    public func detach() {
        detacher(self)
    }

    func ready(deviceID: String) {
        cell.compareAndSet(where: { $0 == .starting }, to: .ready(deviceID: deviceID))
    }

    /// Records how the attachment ended, after cleanup.
    func finish(_ end: AttachmentEnd) {
        cell.value = .ended(end)
    }
}

/// Lifecycle of one Spotflow relay, independent of the host's BLE connection and of MQTT.
public enum AttachmentState: Equatable, Sendable {
    /// Waiting to set up the relay, or setting up Spotflow notifications.
    case starting
    /// The gateway can receive and buffer messages. MQTT may still be disconnected.
    case ready(deviceID: String)
    /// This attachment is finished. Buffered uploads may still continue.
    case ended(AttachmentEnd)
}

/// How an ``Attachment`` ended.
public struct AttachmentEnd: Equatable, Sendable, CustomStringConvertible {
    public enum Reason: Sendable, CustomStringConvertible {
        /// The host called ``Attachment/detach()`` or shut the gateway down.
        case detached
        /// The same peripheral was attached again; the new attachment took over.
        case replaced
        /// The link dropped (``BleLink/awaitDisconnect()`` returned), or Bluetooth was turned off.
        case disconnected
        /// A call failed or timed out, or the device or the cloud refused the session; ``error`` says which.
        case failed

        public var description: String {
            switch self {
            case .detached: "DETACHED"
            case .replaced: "REPLACED"
            case .disconnected: "DISCONNECTED"
            case .failed: "FAILED"
            }
        }
    }

    public let reason: Reason
    /// Why it failed, with ``Reason/failed``; nil otherwise.
    public let error: DeviceError?

    init(_ reason: Reason, error: DeviceError? = nil) {
        self.reason = reason
        self.error = error
    }

    public var description: String {
        "AttachmentEnd(\(reason)" + (error.map { ", \($0)" } ?? "") + ")"
    }
}
