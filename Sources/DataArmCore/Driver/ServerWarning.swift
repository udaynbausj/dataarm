import Foundation

/// One line of `SHOW WARNINGS`.
public struct ServerWarning: Hashable, Sendable {
    public enum Level: String, Sendable {
        case note = "Note", warning = "Warning", error = "Error"
    }

    public var level: Level
    /// MySQL error number, e.g. 1292.
    public var code: Int
    public var message: String

    public init(level: Level, code: Int, message: String) {
        self.level = level
        self.code = code
        self.message = message
    }
}
