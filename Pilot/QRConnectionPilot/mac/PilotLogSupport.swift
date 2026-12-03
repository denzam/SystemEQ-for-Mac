import Foundation

// The standalone pilot has no app logger. Keep the same surface used by the
// production pilot session file without importing the full app logger.
enum LogLevel {
    case warning
    case info
}

enum LogCategory {
    case calibration
}

func dlog(
    _ message: @autoclosure () -> String,
    level: LogLevel = .info,
    category: LogCategory = .calibration
) {
    _ = message
    _ = level
    _ = category
}
