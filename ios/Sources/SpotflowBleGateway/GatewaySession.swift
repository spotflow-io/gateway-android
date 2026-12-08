import Foundation

/// Bridges a single `BleConnection` to the device's `CloudLink`.
///
/// Received BLE messages are enqueued to the link's store-and-forward buffer (independent of network
/// state), and the link's drainer publishes them to MQTT, owning the connect/reconnect lifecycle. When the
/// BLE link drops, the session ends but the cloud link lingers (see `CloudLinkRegistry`) to finish
/// uploading what is buffered.
struct GatewaySession: Sendable {
    static let category = "SpotflowGateway"

    let connection: any BleConnection
    let links: CloudLinkRegistry
    let attachment: Attachment
    let diagnostics: DeviceDiagnostics
    /// Where OTA artifacts are downloaded to; nil when the gateway's OTA is off.
    let artifacts: ArtifactCache?
    /// Nil when credentials are supplied by the gateway.
    let deviceKeyQueueID: (@Sendable (_ deviceID: String, _ key: String) throws -> String)?

    /// What one of the session's tasks ended with.
    private enum Child: Sendable {
        case finished
        case connectionEnded(ConnectionState)
    }

    /// Runs until the connection is torn down or the task is cancelled.
    func run() async throws {
        do {
            try await runSession()
        } catch {
            diagnostics.update { $0.activeFirmwareTransfer = nil }
            let connection = self.connection
            await nonCancellable { await connection.close() }
            throw error
        }
        diagnostics.update { $0.activeFirmwareTransfer = nil }
        let connection = self.connection
        await nonCancellable { await connection.close() }
    }

    private func runSession() async throws {
        // Order per the Spotflow BLE protocol: read Capabilities, Device ID and Session Metadata first;
        // enable the TX stream last.
        await connection.prepare()
        // OTA only for a device that advertises it in a protocol version this gateway knows (and only if
        // the gateway's OTA is on): anything else is relayed for telemetry and configuration only.
        let ota: Bool
        do {
            let capabilities = try await connection.readCapabilities()
            if !capabilities.isCompatible {
                Log.w(Self.category, "device speaks protocol \(capabilities); this gateway speaks \(DeviceCapabilities.supportedMajor).x")
            } else if capabilities.otaSupported && artifacts == nil {
                Log.i(Self.category, "device supports OTA updates (protocol \(capabilities)); OTA is turned off in this gateway")
            }
            ota = capabilities.isCompatible && capabilities.otaSupported && artifacts != nil
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            Log.w(Self.category, "could not read capabilities: \(describe(error))")
            ota = false
        }
        diagnostics.update {
            $0.otaEnabled = ota
            $0.activeFirmwareTransfer = nil
        }
        let deviceID = try await connection.readDeviceID()
        guard !deviceID.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw BleLinkError(message: "device reported an empty device ID")
        }
        diagnostics.update { $0.deviceID = deviceID }

        var credential: DeviceIngestCredential?
        if let deviceKeyQueueID { credential = try await bindDeviceKey(deviceID, deviceKeyQueueID) }
        let link = try await links.claim(deviceID, diagnostics: diagnostics, credential: credential)
        link.setOtaEnabled(ota)
        // Artifact requests are answered in tasks of their own: an OPEN can wait minutes for its download,
        // and the session must not wait for that when it ends.
        let artifactTasks = TaskBag()
        do {
            try await relay(link: link, deviceID: deviceID, ota: ota, artifactTasks: artifactTasks)
        } catch {
            await release(link, artifactTasks)
            throw error
        }
        await release(link, artifactTasks)
    }

    /// Hands the link back once this session has really let go of it: releasing it starts another drain
    /// loop, and a link has a single consumer.
    private func release(_ link: CloudLink, _ artifactTasks: TaskBag) async {
        let links = self.links
        await nonCancellable {
            artifactTasks.cancelAll()
            await artifactTasks.join()
            await links.release(link)
        }
    }

    private func relay(link: CloudLink, deviceID: String, ota: Bool, artifactTasks: TaskBag) async throws {
        do {
            link.enqueueSessionMetadata(topic: SpotflowTopics.ingest, payload: try await connection.readSessionMetadata())
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Optional characteristic; relaying works without it.
            Log.w(Self.category, "session metadata unavailable for \(deviceID): \(describe(error))")
        }

        // Completed by the device's first reported configuration this session. The Device SDK registers its
        // desired-configuration handler just before sending that message; until then it accepts RX writes
        // but silently discards them.
        let deviceAcceptsConfiguration = Deferred<Void>()
        // Completed once the TX stream is on: the device acknowledges OTA commands over it.
        let streaming = Deferred<Void>()

        let connection = self.connection
        let diagnostics = self.diagnostics
        let artifactServer = artifacts.flatMap { cache -> ArtifactServer? in
            guard ota else { return nil }
            return ArtifactServer(cache: cache, deviceID: deviceID, send: { try await connection.sendArtifactResponse($0) }) { transfer in
                diagnostics.update { $0.activeFirmwareTransfer = transfer }
            }
        }

        // Everything of this session that uses the link runs in this group: leaving it cancels them all and
        // waits for them, so the link is handed over only once they are gone.
        try await withThrowingTaskGroup(of: Child.self) { group in
            // BLE -> buffer (RAM first; never blocks on the network).
            group.addTask {
                for await message in connection.incoming {
                    let topic: String
                    switch message.type {
                    case .telemetry:
                        topic = SpotflowTopics.ingest
                    case .reportedConfiguration:
                        if deviceAcceptsConfiguration.complete(()) {
                            Log.d(Self.category, "\(deviceID) reported its configuration; desired configuration can be delivered")
                        }
                        topic = SpotflowTopics.reportedConfiguration
                    case .otaD2C where ota:
                        topic = SpotflowTopics.otaResults
                    case .artifactRequest:
                        artifactServer?.handle(message.payload, in: artifactTasks)
                        continue
                    default:
                        continue
                    }
                    link.enqueue(topic: topic, payload: message.payload)
                }
                return .finished
            }

            // Buffer -> MQTT, owning connect/reconnect so offline just keeps buffering.
            group.addTask {
                try await link.drain(stopWhenEmpty: false)
                return .finished
            }

            // Cloud -> device, in order, and only once the device can take it (see above). A device that
            // never reports configuration doesn't support it, so pending desired configuration then stays
            // queued rather than being lost.
            group.addTask {
                try await deviceAcceptsConfiguration.value()
                try await link.deliverDesiredConfiguration { try await connection.sendDesiredConfiguration($0) }
                return .finished
            }

            // OTA commands, each acknowledged to the broker once the device has acknowledged it.
            if ota {
                group.addTask {
                    try await streaming.value()
                    try await link.deliverOtaCommands { try await connection.sendOtaCommand($0) }
                    return .finished
                }
            }

            // Reads are done: start the device's TX stream.
            try await connection.startStreaming()
            attachment.ready(deviceID: deviceID)
            streaming.complete(())

            group.addTask {
                .connectionEnded(try await connection.state.first { $0 == .idle || $0 == .failed })
            }

            // Until the connection ends; a task that fails (e.g. the cloud rejected the key) ends the
            // session with its error.
            while let child = try await group.next() {
                guard case let .connectionEnded(end) = child else { continue }
                // A link that failed (e.g. a call that timed out) ends the session with why.
                if end == .failed { throw connection.failure ?? IOError("the BLE link failed") }
                break
            }
            group.cancelAll()
        }
    }

    private func bindDeviceKey(_ deviceID: String, _ queueID: @Sendable (String, String) throws -> String) async throws -> DeviceIngestCredential {
        let value: Data
        do {
            value = try await connection.readIngestKey()
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as PairingLostError {
            throw error
        } catch {
            // Don't forward transport messages: a driver might include the raw value.
            let status = (error as? BleLinkError)?.attStatus
            if let status, LinkConnection.needsPairing(status) {
                // Not a key problem: the user has to pair the device (PAIRING_REQUIRED).
                throw BleLinkError(message: "read Ingest Key failed: \(LinkConnection.describeAttStatus(status))", attStatus: status)
            }
            throw DeviceIngestKeyError(
                "Could not read the device ingest key; check that it is provisioned and the BLE link is paired",
                attStatus: status
            )
        }
        let bytes = [UInt8](value)
        guard (1...512).contains(bytes.count), bytes.allSatisfy({ (0x21...0x7E).contains($0) }) else {
            throw DeviceIngestKeyError("The device returned a malformed ingest key")
        }
        let key = String(decoding: bytes, as: UTF8.self)
        do {
            return DeviceIngestCredential(key: key, queueID: try queueID(deviceID, key))
        } catch {
            throw DeviceIngestKeyError("Could not identify the device ingest key's local buffer")
        }
    }
}
