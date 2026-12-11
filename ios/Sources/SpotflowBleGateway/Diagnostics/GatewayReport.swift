import Foundation

/// A point-in-time diagnostic view, not an event log or a transactional view of all devices.
public struct GatewayReport: Equatable, Sendable {
    /// Devices tracked by peripheral, in the order the gateway started tracking them.
    public let devices: [DeviceReport]
    public let bufferUsage: BufferUsage
}

/// Diagnostic data for one peripheral. MQTT may remain connected after the attachment ends.
///
/// A device is tracked from its first attachment. Detaching drops it from the report (its buffered data
/// is still uploaded); after a disconnect or failure it stays, with how its attachment ended, until it is
/// attached again. Of such devices, the gateway keeps the 64 whose attachments ended last.
public struct DeviceReport: Equatable, Sendable {
    public let peripheralID: UUID
    public let deviceID: String?
    /// State of the latest attachment for this peripheral.
    public let attachmentState: AttachmentState
    public let cloudConnected: Bool
    /// Messages acknowledged by the cloud while this device has been tracked, across reconnects.
    public let forwarded: Int64
    /// Cloud messages queued for this device, counted before writing them to BLE.
    public let cloudMessagesReceived: Int64
    public let pendingMessages: Int64
    public let ramBytes: Int64
    public let flashBytes: Int64
    /// Why the device's cloud connection is not working, while it isn't: ``DeviceError/Kind/cloudUnreachable``
    /// or ``DeviceError/Kind/authRejected``. Retried in the background; cleared once a connection succeeds.
    public let cloudError: DeviceError?
    /// Whether the gateway and device both enable OTA. Known after reading device capabilities.
    public let otaEnabled: Bool
    /// Current firmware transfer, or nil when none is tracked. Not the outcome of the update.
    public let activeFirmwareTransfer: FirmwareTransfer?
}

/// Usage and configured limits of the shared store-and-forward buffer, including message overhead.
public struct BufferUsage: Equatable, Sendable {
    public let ramBytes: Int64
    public let ramMaxBytes: Int64
    public let flashBytes: Int64
    /// Zero when flash buffering is disabled.
    public let flashMaxBytes: Int64
    /// False if the persistent buffer could not be opened. Independent of the configured flash budget.
    public let flashAvailable: Bool
}

/// An OTA artifact being prepared or served to a device.
public struct FirmwareTransfer: Equatable, Sendable {
    /// The artifact's size, or nil while the gateway is preparing it.
    public let sizeBytes: Int64?
    /// End offset of the latest block prepared for a read, or zero before any read. Not a delivery
    /// acknowledgement.
    public let lastReadEndOffsetBytes: Int64
}

/// One in-memory row per tracked peripheral. Its lock protects fields only, never transport or disk work.
final class DeviceDiagnostics: @unchecked Sendable {
    struct Fields {
        var attachment: Attachment
        var deviceID: String?
        var cloudConnected = false
        var forwarded: Int64 = 0
        var cloudMessagesReceived: Int64 = 0
        var pendingMessages: Int64 = 0
        var ramBytes: Int64 = 0
        var flashBytes: Int64 = 0
        var cloudError: DeviceError?
        var otaEnabled = false
        var activeFirmwareTransfer: FirmwareTransfer?
        /// When this device's latest attachment ended, relative to the others' (larger is later).
        var endedOrder: Int64 = 0
    }

    private let peripheralID: UUID
    private let fields: Locked<Fields>

    init(attachment: Attachment) {
        peripheralID = attachment.peripheralID
        fields = Locked(Fields(attachment: attachment))
    }

    func update(_ change: (inout Fields) -> Void) {
        fields.withLock { change(&$0) }
    }

    var endedOrder: Int64 { fields.current.endedOrder }

    func snapshot() -> DeviceReport {
        let fields = self.fields.current
        return DeviceReport(
            peripheralID: peripheralID,
            deviceID: fields.deviceID,
            attachmentState: fields.attachment.state,
            cloudConnected: fields.cloudConnected,
            forwarded: fields.forwarded,
            cloudMessagesReceived: fields.cloudMessagesReceived,
            pendingMessages: fields.pendingMessages,
            ramBytes: fields.ramBytes,
            flashBytes: fields.flashBytes,
            cloudError: fields.cloudError,
            otaEnabled: fields.otaEnabled,
            activeFirmwareTransfer: fields.activeFirmwareTransfer
        )
    }
}
