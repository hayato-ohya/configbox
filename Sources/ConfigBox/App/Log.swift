import os

/// macOS's unified logging. ConfigBox keeps no log file of its own: the messages go to the system
/// log (Console.app, or `log show --predicate 'subsystem == "com.hayato.configbox"'`).
enum Log {
    private static let logger = Logger(subsystem: "com.hayato.configbox", category: "app")
    static func info(_ s: String)  { logger.info("\(s, privacy: .public)") }
    static func error(_ s: String) { logger.error("\(s, privacy: .public)") }
    static func debug(_ s: String) { logger.debug("\(s, privacy: .public)") }
}
