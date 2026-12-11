import CocoaMQTT
import Foundation

/// Sends CocoaMQTT's own log to the system log when the app is launched with `-mqttLog YES`, for
/// diagnosing the broker connection on a device. Lines that carry credentials or payload bytes (the
/// CONNECT packet's password, and every packet's raw payload) are left out.
final class MQTTLog: CocoaMQTTLogger {
    static func installIfRequested() {
        guard UserDefaults.standard.bool(forKey: "mqttLog") else { return }
        CocoaMQTTLogger.logger = MQTTLog()
        CocoaMQTTLogger.logger.minLevel = .debug
    }

    override func log(level: CocoaMQTTLoggerLevel, message: String) {
        guard level.rawValue >= minLevel.rawValue else { return }
        let lowered = message.lowercased()
        guard !lowered.contains("password"), !lowered.hasPrefix("payload"), !lowered.contains("message to write") else { return }
        NSLog("CocoaMQTT(%@): %@", "\(level)", message)
    }
}
