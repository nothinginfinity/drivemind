import Foundation
import SQLite3

enum SQLiteError: Error, LocalizedError {
    case openFailed(String)
    case execFailed(String)
    case prepareFailed(String)
    case stepFailed(String)
    case bindFailed(String)

    var errorDescription: String? {
        switch self {
        case .openFailed(let m), .execFailed(let m), .prepareFailed(let m),
             .stepFailed(let m), .bindFailed(let m):
            return m
        }
    }
}

/// Thin wrapper around iOS's built-in sqlite3 C library.
final class SQLiteDatabase: @unchecked Sendable {
    private var db: OpaquePointer?

    init(fileURL: URL) throws {
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        let status = sqlite3_open_v2(fileURL.path, &db, flags, nil)
        guard status == SQLITE_OK else {
            let message = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            throw SQLiteError.openFailed(message)
        }
        // WAL + NORMAL keeps Chat reads responsive while background indexing writes.
        try exec("PRAGMA journal_mode=WAL;")
        try exec("PRAGMA synchronous=NORMAL;")
        try exec("PRAGMA foreign_keys=ON;")
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    func exec(_ sql: String) throws {
        var errorMessage: UnsafeMutablePointer<CChar>?
        let status = sqlite3_exec(db, sql, nil, nil, &errorMessage)
        if status != SQLITE_OK {
            let message = errorMessage.map { String(cString: $0) } ?? "exec failed"
            sqlite3_free(errorMessage)
            throw SQLiteError.execFailed(message)
        }
    }

    func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        let status = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        guard status == SQLITE_OK, let statement else {
            throw SQLiteError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        return statement
    }

    func bindText(_ statement: OpaquePointer, index: Int32, value: String) throws {
        let status = sqlite3_bind_text(statement, index, value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard status == SQLITE_OK else {
            throw SQLiteError.bindFailed("text bind \(index)")
        }
    }

    func bindInt64(_ statement: OpaquePointer, index: Int32, value: Int64) throws {
        let status = sqlite3_bind_int64(statement, index, value)
        guard status == SQLITE_OK else {
            throw SQLiteError.bindFailed("int64 bind \(index)")
        }
    }

    func bindDouble(_ statement: OpaquePointer, index: Int32, value: Double) throws {
        let status = sqlite3_bind_double(statement, index, value)
        guard status == SQLITE_OK else {
            throw SQLiteError.bindFailed("double bind \(index)")
        }
    }

    func bindNull(_ statement: OpaquePointer, index: Int32) throws {
        let status = sqlite3_bind_null(statement, index)
        guard status == SQLITE_OK else {
            throw SQLiteError.bindFailed("null bind \(index)")
        }
    }

    func step(_ statement: OpaquePointer) throws -> Int32 {
        let status = sqlite3_step(statement)
        if status != SQLITE_DONE && status != SQLITE_ROW {
            throw SQLiteError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }
        return status
    }

    func columnText(_ statement: OpaquePointer, index: Int32) -> String {
        guard let cString = sqlite3_column_text(statement, index) else { return "" }
        return String(cString: cString)
    }

    func columnInt64(_ statement: OpaquePointer, index: Int32) -> Int64 {
        sqlite3_column_int64(statement, index)
    }

    func columnDouble(_ statement: OpaquePointer, index: Int32) -> Double {
        sqlite3_column_double(statement, index)
    }

    func finalize(_ statement: OpaquePointer) {
        sqlite3_finalize(statement)
    }

    func lastInsertRowID() -> Int64 {
        sqlite3_last_insert_rowid(db)
    }
}
