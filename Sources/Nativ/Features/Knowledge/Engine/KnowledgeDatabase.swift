import Foundation
import SQLite3

enum KnowledgeSQLValue: Equatable, Sendable {
    case null
    case integer(Int64)
    case real(Double)
    case text(String)
    case blob(Data)

    var string: String {
        switch self {
        case .text(let value): value
        case .integer(let value): String(value)
        case .real(let value): String(value)
        case .null, .blob: ""
        }
    }

    var optionalString: String? {
        if case .null = self { return nil }
        return string
    }

    var int: Int64 {
        switch self {
        case .integer(let value): value
        case .real(let value): Int64(value)
        case .text(let value): Int64(value) ?? 0
        case .null, .blob: 0
        }
    }

    var double: Double? {
        switch self {
        case .real(let value): value
        case .integer(let value): Double(value)
        case .text(let value): Double(value)
        case .null, .blob: nil
        }
    }

    var data: Data? {
        if case .blob(let value) = self { return value }
        return nil
    }
}

/// One SQLite connection with typed values. It is not thread-safe on its own: the store actor owns it.
final class KnowledgeDatabase {
    private var handle: OpaquePointer?
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            let error = failure()
            sqlite3_close(handle)
            handle = nil
            throw error
        }
        sqlite3_busy_timeout(handle, 2_000)
        try execute("PRAGMA journal_mode=WAL")
        try execute("PRAGMA synchronous=NORMAL")
    }

    deinit { sqlite3_close(handle) }

    var lastInsertedRowID: Int64 { sqlite3_last_insert_rowid(handle) }

    func execute(_ sql: String, _ values: [KnowledgeSQLValue] = []) throws {
        _ = try rows(sql, values)
    }

    func rows(_ sql: String, _ values: [KnowledgeSQLValue] = []) throws -> [[KnowledgeSQLValue]] {
        var result: [[KnowledgeSQLValue]] = []
        try each(sql, values) { result.append($0) }
        return result
    }

    /// Runs a statement and hands over its rows one at a time, so a large result is never held twice.
    func each(_ sql: String, _ values: [KnowledgeSQLValue] = [], _ body: ([KnowledgeSQLValue]) throws -> Void) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else { throw failure() }
        defer { sqlite3_finalize(statement) }
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let code = switch value {
            case .null: sqlite3_bind_null(statement, index)
            case .integer(let number): sqlite3_bind_int64(statement, index, number)
            case .real(let number): sqlite3_bind_double(statement, index, number)
            case .text(let text): sqlite3_bind_text(statement, index, text, -1, Self.transient)
            case .blob(let data): data.withUnsafeBytes {
                sqlite3_bind_blob(statement, index, $0.baseAddress, Int32($0.count), Self.transient)
            }
            }
            guard code == SQLITE_OK else { throw failure() }
        }
        var code = sqlite3_step(statement)
        while code == SQLITE_ROW {
            try body((0..<sqlite3_column_count(statement)).map { column in
                switch sqlite3_column_type(statement, column) {
                case SQLITE_INTEGER: .integer(sqlite3_column_int64(statement, column))
                case SQLITE_FLOAT: .real(sqlite3_column_double(statement, column))
                case SQLITE_TEXT: .text(sqlite3_column_text(statement, column).map { String(cString: $0) } ?? "")
                case SQLITE_BLOB:
                    .blob(sqlite3_column_blob(statement, column).map {
                        Data(bytes: $0, count: Int(sqlite3_column_bytes(statement, column)))
                    } ?? Data())
                default: .null
                }
            })
            code = sqlite3_step(statement)
        }
        guard code == SQLITE_DONE else { throw failure() }
    }

    @discardableResult
    func transaction<T>(_ work: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let value = try work()
            try execute("COMMIT")
            return value
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func failure() -> KnowledgeError {
        .database(sqlite3_errcode(handle), handle.map { String(cString: sqlite3_errmsg($0)) } ?? "Cannot open the index.")
    }
}
