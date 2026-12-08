import CoreBluetooth
import SpotflowBleGateway
import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var model: DemoModel

    var body: some View {
        NavigationView {
            List {
                settings
                if let error = model.error {
                    Section { Text(error).foregroundColor(.red) }
                }
                if model.running {
                    devices
                    if let usage = model.report?.bufferUsage { buffer(usage) }
                }
            }
            .navigationTitle("Spotflow Gateway")
        }
        .navigationViewStyle(.stack)
    }

    private var settings: some View {
        Section {
            Toggle("Use device ingest keys", isOn: $model.useDeviceKeys)
                .disabled(model.running)
            if !model.useDeviceKeys {
                SecureField("Ingest key", text: $model.ingestKey)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                    .disabled(model.running)
            }
            Button(model.running ? "Stop" : "Start") {
                model.running ? model.stop() : model.start()
            }
            .disabled(!model.running && !model.useDeviceKeys && model.ingestKey.isEmpty)
        } footer: {
            if model.bluetoothState != .poweredOn && model.bluetoothState != .unknown {
                Text("Bluetooth is not available.")
            }
        }
    }

    private var devices: some View {
        Section("Devices") {
            if model.sortedDevices.isEmpty {
                Text("Scanning for Spotflow devices…").foregroundColor(.secondary)
            }
            ForEach(model.sortedDevices) { device in
                Button { model.toggle(device.id) } label: {
                    DeviceRow(device: device, report: model.deviceReport(device.id))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func buffer(_ usage: BufferUsage) -> some View {
        Section("Buffer") {
            LabeledRow(label: "RAM", value: "\(kilobytes(usage.ramBytes)) of \(kilobytes(usage.ramMaxBytes))")
            LabeledRow(label: "Flash", value: usage.flashAvailable ? "\(kilobytes(usage.flashBytes)) of \(kilobytes(usage.flashMaxBytes))" : "unavailable")
        }
    }
}

private struct DeviceRow: View {
    let device: DemoModel.Device
    let report: DeviceReport?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Circle().fill(color).frame(width: 10, height: 10)
                Text(device.name).font(.headline)
                Spacer()
                Text("\(device.rssi) dBm").font(.caption).foregroundColor(.secondary)
            }
            LabeledRow(label: "BLE", value: device.connection.rawValue)
            if let state = report?.attachmentState ?? device.attachmentState {
                LabeledRow(label: "Relay", value: describe(state))
            }
            if let report {
                if let deviceID = report.deviceID { LabeledRow(label: "Device ID", value: deviceID) }
                LabeledRow(label: "MQTT", value: report.cloudConnected ? "Connected" : (report.cloudError?.message ?? "Disconnected"))
                LabeledRow(label: "Forwarded", value: "\(report.forwarded)")
                LabeledRow(label: "Waiting", value: "\(report.pendingMessages)")
                LabeledRow(label: "Received", value: "\(report.cloudMessagesReceived)")
                if let transfer = report.activeFirmwareTransfer {
                    LabeledRow(label: "Firmware transfer", value: transfer.sizeBytes.map { "\(transfer.lastReadEndOffsetBytes) of \($0) bytes" } ?? "downloading")
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var color: Color {
        switch report?.attachmentState ?? device.attachmentState {
        case .ready?: return report?.cloudConnected == true ? .green : .orange
        case .starting?: return .yellow
        case .ended?: return .red
        case nil: return .gray
        }
    }

    private func describe(_ state: AttachmentState) -> String {
        switch state {
        case .starting: return "Starting"
        case .ready: return "Relaying"
        case let .ended(end): return end.error.map { "\(end.reason): \($0.message)" } ?? "\(end.reason)"
        }
    }
}

private struct LabeledRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack(alignment: .top) {
            Text(label).foregroundColor(.secondary)
            Spacer()
            Text(value).multilineTextAlignment(.trailing)
        }
        .font(.subheadline)
    }
}

private func kilobytes(_ bytes: Int64) -> String {
    String(format: "%.1f kB", Double(bytes) / 1024)
}
