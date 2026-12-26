import Foundation

/// What the owner of the editor must provide. All calls happen on the main thread while the user types,
/// so answer from a cache; never go to the network here.
@MainActor
protocol SQLCompletionSource: AnyObject {
    /// Every database on the server.
    var databases: [String] { get }
    /// `database == nil` means the current (default) database.
    func tables(in database: String?) -> [CompletionTable]
    func columns(of table: String, in database: String?) -> [CompletionColumn]
}

struct CompletionTable: Hashable, Sendable {
    var name: String
    var isView: Bool

    init(name: String, isView: Bool = false) {
        self.name = name
        self.isView = isView
    }
}

struct CompletionColumn: Hashable, Sendable {
    var name: String
    var type: String

    init(name: String, type: String = "") {
        self.name = name
        self.type = type
    }
}

enum CompletionKind: String, Sendable {
    case database, table, view, column, keyword, function
    /// A primary-key column: shown with a key.
    case key
    /// A value for a column (an ENUM member, a frequent value).
    case value
}

struct CompletionItem: Hashable, Sendable {
    var kind: CompletionKind
    /// What the list shows and what the user's typing is matched against.
    var title: String
    /// What replaces the typed text. Already quoted with backticks if the name needs it.
    var insertText: String
    /// Dim text on the right: a column type, a table name, `view`.
    var detail: String
    /// Move the caret this many characters back after inserting (1 puts it inside `()`).
    var caretBack = 0
    /// Open the list again right after inserting (used for `db.` so tables show next).
    var reopens = false
}
