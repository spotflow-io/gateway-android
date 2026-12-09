import Foundation
import os

/// How important a log message is.
public enum SpotflowLogLevel: Int, Comparable, Sendable {
    case debug, info, warning, error

    public static func < (lhs: SpotflowLogLevel, rhs: SpotflowLogLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Receives the library's log output; see ``SpotflowLog``.
public protocol SpotflowLogger: Sendable {
    func log(level: SpotflowLogLevel, category: String, message: String, error: (any Error)?)
}

/// Where the library logs. By default it writes to the unified log (subsystem `io.spotflow.ble`) at
/// `info` and above. Log lines can contain device IDs, never ingest keys, URLs or OTA secrets; a host
/// app may route them through its own logging, raise ``minLevel``, or set ``logger`` to `nil`.
public enum SpotflowLog {
    private static let state = Locked<(logger: (any SpotflowLogger)?, minLevel: SpotflowLogLevel)>(
        (OSLogLogger(), .info)
    )

    /// Receives every message at or above ``minLevel``; `nil` drops them all.
    public static var logger: (any SpotflowLogger)? {
        get { state.current.logger }
        set { state.withLock { $0.logger = newValue } }
    }

    /// Messages below this level are dropped.
    public static var minLevel: SpotflowLogLevel {
        get { state.current.minLevel }
        set { state.withLock { $0.minLevel = newValue } }
    }

    static func emit(_ level: SpotflowLogLevel, _ category: String, _ message: @autoclosure () -> String, _ error: (any Error)?) {
        let (logger, minLevel) = state.current
        guard level >= minLevel, let logger else { return }
        logger.log(level: level, category: category, message: message(), error: error)
    }
}

/// Writes to the unified log.
struct OSLogLogger: SpotflowLogger {
    func log(level: SpotflowLogLevel, category: String, message: String, error: (any Error)?) {
        let logger = Logger(subsystem: "io.spotflow.ble", category: category)
        let text = error.map { "\(message): \($0)" } ?? message
        switch level {
        case .debug: logger.debug("\(text, privacy: .public)")
        case .info: logger.info("\(text, privacy: .public)")
        case .warning: logger.warning("\(text, privacy: .public)")
        case .error: logger.error("\(text, privacy: .public)")
        }
    }
}

/// The library's internal logging entry point.
enum Log {
    static func d(_ category: String, _ message: @autoclosure () -> String) {
        SpotflowLog.emit(.debug, category, message(), nil)
    }

    static func i(_ category: String, _ message: @autoclosure () -> String) {
        SpotflowLog.emit(.info, category, message(), nil)
    }

    static func w(_ category: String, _ message: @autoclosure () -> String, _ error: (any Error)? = nil) {
        SpotflowLog.emit(.warning, category, message(), error)
    }

    static func e(_ category: String, _ message: @autoclosure () -> String, _ error: (any Error)? = nil) {
        SpotflowLog.emit(.error, category, message(), error)
    }
}
