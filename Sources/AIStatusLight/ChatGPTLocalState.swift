import Foundation
import SQLite3

/// Reads only the turn status maintained by the current ChatGPT/Codex desktop
/// app. No prompt or response content is queried.
struct ChatGPTLocalState {
    private let databaseURL: URL

    init(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) {
        databaseURL = homeDirectory
            .appendingPathComponent(".codex", isDirectory: true)
            .appendingPathComponent("thread_history_1.sqlite")
    }

    func hasInProgressTurn() -> Bool {
        guard FileManager.default.fileExists(atPath: databaseURL.path) else {
            return false
        }

        var database: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(databaseURL.path, &database, flags, nil) == SQLITE_OK,
              let database else {
            if database != nil { sqlite3_close(database) }
            return false
        }
        defer { sqlite3_close(database) }

        sqlite3_busy_timeout(database, 100)

        var statement: OpaquePointer?
        let query = "SELECT 1 FROM thread_turns WHERE status = 'inProgress' LIMIT 1"
        guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            return false
        }
        defer { sqlite3_finalize(statement) }

        return sqlite3_step(statement) == SQLITE_ROW
    }
}
