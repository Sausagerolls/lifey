import Foundation
import SQLite3

enum SQLiteError: Error, LocalizedError {
    case open(String)
    case prepare(String, sql: String)
    case step(String)

    var errorDescription: String? {
        switch self {
        case .open(let m): "Could not open the rules database: \(m)"
        case .prepare(let m, let sql): "Database query failed: \(m) (\(sql.prefix(80)))"
        case .step(let m): "Database read failed: \(m)"
        }
    }
}

/// Values that can be bound to a statement parameter.
enum SQLValue {
    case text(String)
    case int(Int64)
    case double(Double)
    case null
}

extension SQLValue: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral {
    init(stringLiteral value: String) { self = .text(value) }
    init(integerLiteral value: Int64) { self = .int(value) }
}

/// One result row. Columns are read by index, in SELECT order.
struct SQLRow {
    fileprivate let stmt: OpaquePointer

    func string(_ i: Int32) -> String {
        guard let c = sqlite3_column_text(stmt, i) else { return "" }
        return String(cString: c)
    }

    func int(_ i: Int32) -> Int64 { sqlite3_column_int64(stmt, i) }
    func double(_ i: Int32) -> Double { sqlite3_column_double(stmt, i) }
}

/// Minimal read-only wrapper around the system SQLite library.
/// Not thread-safe: own it from a single actor.
final class SQLiteDatabase {
    private var handle: OpaquePointer?

    init(readOnlyAt url: URL) throws {
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        // immutable=1 tells SQLite the file never changes (it lives in the app bundle).
        let uri = "file:\(url.path(percentEncoded: true))?immutable=1"
        let rc = sqlite3_open_v2(uri, &handle, flags | SQLITE_OPEN_URI, nil)
        guard rc == SQLITE_OK else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "code \(rc)"
            sqlite3_close(handle)
            throw SQLiteError.open(msg)
        }
    }

    /// Opens (creating if needed) a database for writing. Used only when building updated data.
    init(writableAt url: URL) throws {
        let rc = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, nil)
        guard rc == SQLITE_OK else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "code \(rc)"
            sqlite3_close(handle)
            throw SQLiteError.open(msg)
        }
    }

    deinit { sqlite3_close(handle) }

    /// Runs one or more SQL statements that return no rows.
    func execute(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(handle, sql, nil, nil, &err) == SQLITE_OK else {
            let msg = err.map { String(cString: $0) } ?? "unknown error"
            sqlite3_free(err)
            throw SQLiteError.step(msg)
        }
    }

    /// A reusable INSERT/UPDATE statement for bulk writes.
    final class Statement {
        private let stmt: OpaquePointer
        private let db: OpaquePointer?

        fileprivate init(_ stmt: OpaquePointer, db: OpaquePointer?) {
            self.stmt = stmt
            self.db = db
        }

        deinit { sqlite3_finalize(stmt) }

        @discardableResult
        func run(_ params: [SQLValue]) throws -> Int64 {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            for (offset, value) in params.enumerated() {
                let idx = Int32(offset + 1)
                switch value {
                case .text(let s): sqlite3_bind_text(stmt, idx, s, -1, transient)
                case .int(let v): sqlite3_bind_int64(stmt, idx, v)
                case .double(let v): sqlite3_bind_double(stmt, idx, v)
                case .null: sqlite3_bind_null(stmt, idx)
                }
            }
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw SQLiteError.step(String(cString: sqlite3_errmsg(db)))
            }
            return sqlite3_last_insert_rowid(db)
        }
    }

    func prepare(_ sql: String) throws -> Statement {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw SQLiteError.prepare(String(cString: sqlite3_errmsg(handle)), sql: sql)
        }
        return Statement(stmt, db: handle)
    }

    func query<T>(_ sql: String, _ params: [SQLValue] = [], map: (SQLRow) throws -> T) throws -> [T] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw SQLiteError.prepare(String(cString: sqlite3_errmsg(handle)), sql: sql)
        }
        defer { sqlite3_finalize(stmt) }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, value) in params.enumerated() {
            let idx = Int32(offset + 1)
            switch value {
            case .text(let s): sqlite3_bind_text(stmt, idx, s, -1, transient)
            case .int(let v): sqlite3_bind_int64(stmt, idx, v)
            case .double(let v): sqlite3_bind_double(stmt, idx, v)
            case .null: sqlite3_bind_null(stmt, idx)
            }
        }

        var out: [T] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                out.append(try map(SQLRow(stmt: stmt)))
            } else if rc == SQLITE_DONE {
                return out
            } else {
                throw SQLiteError.step(String(cString: sqlite3_errmsg(handle)))
            }
        }
    }
}
