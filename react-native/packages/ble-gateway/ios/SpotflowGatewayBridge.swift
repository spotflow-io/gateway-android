import Foundation

/// The JS face of the process's ``SpotflowGateway``, for the TurboModule in RNSpotflowGateway.mm. MQTT,
/// buffering and the Spotflow BLE protocol stay in Swift; JS performs the GATT operations of each link it
/// registers (``JsLinkHub``).
///
/// Never logs GATT values: they include OTA commands and artifact requests, which carry download secrets.
@objc(SpotflowGatewayBridge)
public final class SpotflowGatewayBridge: NSObject, @unchecked Sendable {
    public typealias Emit = @Sendable (NSDictionary) -> Void
    public typealias Resolve = @Sendable (Any?) -> Void
    /// A rejection code, its message, the GATT (ATT) status where there is one, and whether the device
    /// no longer accepts this phone's pairing.
    public typealias Reject = @Sendable (String, String, NSNumber?, Bool) -> Void

    private static let category = "ReactNative"

    // Rejection codes; keep them in step with GatewayErrorCode in src/types.ts.
    private static let invalidOptions = "E_INVALID_OPTIONS"
    private static let gatewayFailed = "E_GATEWAY"
    private static let notConfigured = "E_NOT_CONFIGURED"
    private static let invalidPeripheralID = "E_INVALID_PERIPHERAL_ID"
    private static let linkDown = "E_LINK_DOWN"
    private static let bluetooth = "E_BLE"

    private static let gatewayGone = "this gateway has been shut down or replaced: create one with createGateway()"

    private let hub: JsLinkHub
    private let emitAttachmentState: Emit
    private let tasks = TaskBag()
    /// By the attachment ID JS chose; removed once the attachment has ended.
    private let attachments = Locked<[Int: Attachment]>([:])

    @objc(initWithEmitLinkRequest:emitAttachmentState:)
    public init(emitLinkRequest: @escaping Emit, emitAttachmentState: @escaping Emit) {
        hub = JsLinkHub { emitLinkRequest(requestDictionary($0)) }
        self.emitAttachmentState = emitAttachmentState
    }

    @objc(configure:resolve:reject:)
    public func configure(_ options: NSDictionary, resolve: @escaping Resolve, reject: @escaping Reject) {
        do {
            resolve(NSNumber(value: try GatewayHolder.shared.configure(try gatewayConfig(options))))
        } catch let error as IllegalArgumentError {
            reject(Self.invalidOptions, error.description, nil, false)
        } catch GatewayError.invalidOptions(let reason) {
            reject(Self.invalidOptions, reason, nil, false)
        } catch {
            reject(Self.gatewayFailed, describe(error), nil, false)
        }
    }

    @objc(shutdown:)
    public func shutdown(_ gatewayID: Int) {
        GatewayHolder.shared.shutdown(gatewayID)
    }

    @objc(openLink:maxWritePayloadBytes:)
    public func openLink(_ peripheralID: String, maxWritePayloadBytes: Int) -> Int {
        hub.open(peripheralID: peripheralID, maxWritePayloadBytes: maxWritePayloadBytes).id
    }

    @objc(setMaxWritePayloadBytes:bytes:)
    public func setMaxWritePayloadBytes(_ linkID: Int, bytes: Int) {
        hub.setMaxWritePayloadBytes(linkID, bytes)
    }

    @objc(linkDisconnected:)
    public func linkDisconnected(_ linkID: Int) {
        hub.disconnected(linkID)
    }

    @objc(resolveRequest:requestId:value:)
    public func resolveRequest(_ linkID: Int, requestID: Int, value: [NSNumber]) {
        hub.resolve(linkID, requestID, value: bytes(value))
    }

    @objc(rejectRequest:requestId:message:gattStatus:pairingLost:)
    public func rejectRequest(_ linkID: Int, requestID: Int, message: String, gattStatus: Int, pairingLost: Bool) {
        hub.reject(linkID, requestID, message: message, gattStatus: gattStatus >= 0 ? gattStatus : nil, pairingLost: pairingLost)
    }

    @objc(pushNotification:seq:value:)
    public func pushNotification(_ linkID: Int, seq: Int, value: [NSNumber]) {
        hub.notification(linkID, seq: seq, value: bytes(value))
    }

    @objc(notificationError:message:gattStatus:pairingLost:)
    public func notificationError(_ linkID: Int, message: String, gattStatus: Int, pairingLost: Bool) {
        hub.notificationError(linkID, message: message, gattStatus: gattStatus >= 0 ? gattStatus : nil, pairingLost: pairingLost)
    }

    @objc(readDeviceId:resolve:reject:)
    public func readDeviceID(_ linkID: Int, resolve: @escaping Resolve, reject: @escaping Reject) {
        guard let link = hub.link(linkID) else { return reject(Self.linkDown, "the link has disconnected", nil, false) }
        let started = tasks.spawn {
            do {
                resolve(try await GattProfile.readDeviceID(link))
            } catch is CancellationError {
                reject(Self.linkDown, "the React context was destroyed", nil, false)
            } catch {
                let failure = BleLinkError(error)
                reject(Self.bluetooth, failure.message, failure.attStatus.map { NSNumber(value: $0) }, failure.pairingLost)
            }
        }
        if started == nil { reject(Self.linkDown, "the React context was destroyed", nil, false) }
    }

    @objc(attach:linkId:attachmentId:resolve:reject:)
    public func attach(_ gatewayID: Int, linkID: Int, attachmentID: Int, resolve: @escaping Resolve, reject: @escaping Reject) {
        guard let gateway = GatewayHolder.shared.current(gatewayID) else { return reject(Self.notConfigured, Self.gatewayGone, nil, false) }
        guard let link = hub.link(linkID) else { return reject(Self.linkDown, "the link has disconnected", nil, false) }
        guard link.validPeripheralID != nil else {
            return reject(
                Self.invalidPeripheralID,
                "'\(link.jsPeripheralID)' is not a CoreBluetooth peripheral identifier in upper case",
                nil,
                false
            )
        }
        let attachment: Attachment
        do {
            attachment = try gateway.attach(link)
        } catch {
            return reject(Self.notConfigured, describe(error), nil, false)
        }
        attachments.withLock { $0[attachmentID] = attachment }
        let emit = emitAttachmentState
        let attachments = attachments
        _ = tasks.spawn {
            // The current state first; finishes after the end.
            for await state in attachment.stateUpdates {
                let event = stateDictionary(state)
                event["attachmentId"] = attachmentID
                emit(event)
            }
            attachments.withLock { $0[attachmentID] = nil }
        }
        resolve(nil)
    }

    @objc(detach:)
    public func detach(_ attachmentID: Int) {
        attachments.withLock { $0[attachmentID] }?.detach()
    }

    @objc(diagnosticsSnapshot:resolve:reject:)
    public func diagnosticsSnapshot(_ gatewayID: Int, resolve: @escaping Resolve, reject: @escaping Reject) {
        guard let gateway = GatewayHolder.shared.current(gatewayID) else { return reject(Self.notConfigured, Self.gatewayGone, nil, false) }
        resolve(reportDictionary(gateway.diagnosticsSnapshot()))
    }

    /// The React context is going away (e.g. a JS reload): no JS driver is left to serve the links, so every
    /// JS-driven attachment ends as disconnected. The gateway itself stays, with its buffers.
    @objc public func invalidate() {
        hub.invalidate()
        tasks.cancelAll()
    }
}

// Conversions between the gateway's types and the shapes in src/NativeSpotflowGateway.ts.

/// - Throws: ``IllegalArgumentError`` if an option is missing or malformed, ``GatewayError/invalidOptions(_:)``
///   if one is out of range.
private func gatewayConfig(_ options: NSDictionary) throws -> GatewayConfig {
    let source = try string(options, "ingestKeySource") ?? "device"
    let ingestKey: String?
    switch source {
    case "device":
        guard try string(options, "ingestKey") == nil else {
            throw IllegalArgumentError("ingestKey requires ingestKeySource: 'gateway'")
        }
        ingestKey = nil
    case "gateway":
        guard let key = try string(options, "ingestKey"), !key.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw IllegalArgumentError("ingestKey is required for ingestKeySource: 'gateway'")
        }
        ingestKey = key
    default:
        throw IllegalArgumentError("ingestKeySource must be 'device' or 'gateway'")
    }
    var gatewayOptions = GatewayOptions()
    if let endpoint = present(options, "endpoint") {
        guard let endpoint = endpoint as? NSDictionary, let host = try string(endpoint, "host") else {
            throw IllegalArgumentError("endpoint.host is required")
        }
        let port = try whole(endpoint, "port").map(Int.init) ?? CloudEndpoint.defaultPort
        gatewayOptions.endpoint = CloudEndpoint(host: host, port: port)
    }
    if let bytes = try whole(options, "ramBufferBytes") { gatewayOptions.ramBufferBytes = bytes }
    if let bytes = try whole(options, "flashBufferBytes") { gatewayOptions.flashBufferBytes = bytes }
    if let enabled = present(options, "otaEnabled") {
        guard let enabled = enabled as? NSNumber else { throw IllegalArgumentError("otaEnabled must be a boolean") }
        gatewayOptions.otaEnabled = enabled.boolValue
    }
    if let bytes = try whole(options, "otaMaxArtifactBytes") { gatewayOptions.otaMaxArtifactBytes = bytes }
    // Here, as on Android, rather than in the gateway's initializer: GatewayHolder shuts the running gateway
    // down before it creates the next one, and options it would refuse must leave the running one alone.
    try gatewayOptions.validate()
    return GatewayConfig(ingestKey: ingestKey, options: gatewayOptions)
}

private func present(_ map: NSDictionary, _ key: String) -> Any? {
    guard let value = map[key], !(value is NSNull) else { return nil }
    return value
}

private func string(_ map: NSDictionary, _ key: String) throws -> String? {
    guard let value = present(map, key) else { return nil }
    guard let string = value as? String else { throw IllegalArgumentError("\(key) must be a string") }
    return string
}

private func whole(_ map: NSDictionary, _ key: String) throws -> Int64? {
    guard let value = present(map, key) else { return nil }
    guard let number = value as? NSNumber, number.doubleValue.isFinite, number.doubleValue.rounded() == number.doubleValue,
          abs(number.doubleValue) < 9.0e15 else {
        throw IllegalArgumentError("\(key) must be a whole number")
    }
    return number.int64Value
}

private func requestDictionary(_ request: LinkRequest) -> NSDictionary {
    [
        "linkId": request.linkID,
        "requestId": request.requestID,
        "op": request.op.rawValue,
        "service": request.ref.service.uuidString.lowercased(),
        "characteristic": request.ref.characteristic.uuidString.lowercased(),
        "frames": request.frames.map(jsArray),
    ]
}

private func reportDictionary(_ report: GatewayReport) -> NSDictionary {
    let usage = report.bufferUsage
    return [
        "devices": report.devices.map(deviceDictionary),
        "bufferUsage": [
            "ramBytes": Double(usage.ramBytes),
            "ramMaxBytes": Double(usage.ramMaxBytes),
            "flashBytes": Double(usage.flashBytes),
            "flashMaxBytes": Double(usage.flashMaxBytes),
            "flashAvailable": usage.flashAvailable,
        ] as NSDictionary,
    ]
}

private func deviceDictionary(_ device: DeviceReport) -> NSDictionary {
    [
        "peripheralId": device.peripheralID.uuidString,
        "deviceId": orNull(device.deviceID),
        "attachmentState": stateDictionary(device.attachmentState),
        "cloudConnected": device.cloudConnected,
        "forwarded": Double(device.forwarded),
        "cloudMessagesReceived": Double(device.cloudMessagesReceived),
        "pendingMessages": Double(device.pendingMessages),
        "ramBytes": Double(device.ramBytes),
        "flashBytes": Double(device.flashBytes),
        "cloudError": orNull(device.cloudError.map(errorDictionary)),
        "otaEnabled": device.otaEnabled,
        "activeFirmwareTransfer": orNull(device.activeFirmwareTransfer.map { transfer -> NSDictionary in
            [
                "sizeBytes": orNull(transfer.sizeBytes.map(Double.init)),
                "lastReadEndOffsetBytes": Double(transfer.lastReadEndOffsetBytes),
            ]
        }),
    ]
}

private func stateDictionary(_ state: AttachmentState) -> NSMutableDictionary {
    switch state {
    case .starting:
        return ["type": "starting"]
    case let .ready(deviceID):
        return ["type": "ready", "deviceId": deviceID]
    case let .ended(end):
        return [
            "type": "ended",
            "result": ["reason": end.reason.description, "error": orNull(end.error.map(errorDictionary))] as NSDictionary,
        ]
    }
}

/// `gattStatus` is the ATT status on iOS: JS shares the field with Android, where it is the GATT status.
private func errorDictionary(_ error: DeviceError) -> NSDictionary {
    ["kind": error.kind.description, "message": error.message, "gattStatus": orNull(error.attStatus)]
}

/// JS null for nil.
private func orNull(_ value: Any?) -> Any {
    value ?? NSNull()
}

private func jsArray(_ bytes: Data) -> [NSNumber] {
    bytes.map { NSNumber(value: $0) }
}

private func bytes(_ array: [NSNumber]) -> Data {
    Data(array.map { UInt8(truncatingIfNeeded: $0.intValue) })
}
