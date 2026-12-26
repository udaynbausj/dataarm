import Foundation

/// DataGrip keeps one generic password per data source, with the service name
/// `IntelliJ Platform DB — <data source uuid>`. The item belongs to DataGrip; see `ImportedPasswords`.
public enum DataGripPasswords {
    public static func service(for id: UUID) -> String {
        "IntelliJ Platform DB \u{2014} " + id.uuidString.lowercased()
    }

    public enum Answer: Equatable, Sendable {
        case found(String)
        case none
        /// The user said no to the macOS question, or the Keychain is locked.
        case refused
    }
}
