import CryptoKit
import Foundation
import SQLite3

/// A committed snapshot includes the action log, its receipts and the event cursor
/// in a single transaction. An unreadable current record must never resume older
/// work automatically, since a write might already have reached its destination.
struct StudioJournal {
    let source: URL
    var database: URL { source.appendingPathExtension("sqlite3") }
    var backup: URL { source.appendingPathExtension("before-studio") }

    private func access<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(),
            withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var handle: OpaquePointer?
        // macOS exposes temporary folders through /var -> /private/var.
        // Canonicalize just the directory and keep NOFOLLOW on the database.
        guard let directory = realpath(database.deletingLastPathComponent().path, nil) else {
            throw StudioProblem("De map voor het logboek is niet toegankelijk.")
        }
        defer { free(directory) }
        let target = URL(filePath: String(cString: directory), directoryHint: .isDirectory)
            .appendingPathComponent(database.lastPathComponent)
        let code = sqlite3_open_v2(target.path, &handle,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW, nil)
        defer { sqlite3_close(handle) }
        guard code == SQLITE_OK, let handle else { throw StudioProblem("Het logboek is niet toegankelijk.") }
        sqlite3_busy_timeout(handle, 1000)
        try sql(handle, """
            PRAGMA synchronous=FULL;
            CREATE TABLE IF NOT EXISTS revisions (
                seq INTEGER PRIMARY KEY, version INTEGER NOT NULL, digest TEXT NOT NULL, snapshot BLOB NOT NULL
            );
            """)
        return try body(handle)
    }

    private func sql(_ db: OpaquePointer, _ text: String) throws {
        guard sqlite3_exec(db, text, nil, nil, nil) == SQLITE_OK else {
            throw StudioProblem(String(cString: sqlite3_errmsg(db)))
        }
    }

    private func latest(_ db: OpaquePointer) throws -> Data? {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT version,digest,snapshot FROM revisions ORDER BY seq DESC LIMIT 1",
                                 -1, &stmt, nil) == SQLITE_OK else { throw StudioProblem("Logboek niet leesbaar.") }
        let status = sqlite3_step(stmt)
        if status == SQLITE_DONE { return nil }
        guard status == SQLITE_ROW, sqlite3_column_int(stmt, 0) == 1,
              let expected = sqlite3_column_text(stmt, 1),
              let bytes = sqlite3_column_blob(stmt, 2) else { throw StudioProblem("Onbekende logboekversie.") }
        let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 2)))
        guard String(cString: expected) == digest(data) else { throw StudioProblem("De inhoud van het logboek is beschadigd.") }
        return data
    }

    private func digest(_ data: Data) -> String {
        Data(SHA256.hash(data: data)).base64EncodedString()
    }

    private func insert(_ db: OpaquePointer, _ data: Data) throws {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard sqlite3_prepare_v2(db, "INSERT INTO revisions(version,digest,snapshot) VALUES(1,?,?)",
                                 -1, &stmt, nil) == SQLITE_OK,
              sqlite3_bind_text(stmt, 1, digest(data), -1, copy) == SQLITE_OK,
              data.withUnsafeBytes({ sqlite3_bind_blob64(stmt, 2, $0.baseAddress, UInt64($0.count), copy) }) == SQLITE_OK,
              sqlite3_step(stmt) == SQLITE_DONE else { throw StudioProblem(String(cString: sqlite3_errmsg(db))) }
        try sql(db, "DELETE FROM revisions WHERE seq < (SELECT max(seq) - 1 FROM revisions)")
    }

    func save(_ data: Data) throws {
        try access { db in
            try sql(db, "BEGIN IMMEDIATE")
            do {
                try insert(db, data)
                try sql(db, "COMMIT")
            } catch {
                try? sql(db, "ROLLBACK")
                throw error
            }
        }
    }

    func load(beforeCommit: () throws -> Void = {}) throws -> StudioLibrary? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: database.path) || fm.fileExists(atPath: source.path) else { return nil }
        return try access { db in
            if let data = try latest(db) { return try JSONDecoder().decode(StudioLibrary.self, from: data) }
            guard fm.fileExists(atPath: source.path) else { return nil }
            let original = try Data(contentsOf: source)
            let library = try JSONDecoder().decode(StudioLibrary.self, from: original)
            if !fm.fileExists(atPath: backup.path) { try original.write(to: backup, options: .withoutOverwriting) }
            guard try Data(contentsOf: backup) == original else { throw StudioProblem("De reservekopie wijkt af.") }
            try sql(db, "BEGIN IMMEDIATE")
            do {
                guard try latest(db) == nil else { throw StudioProblem("Een andere Mac-taak heeft het logboek gewijzigd.") }
                try insert(db, original)
                guard let check = try latest(db), check == original,
                      try JSONDecoder().decode(StudioLibrary.self, from: check) == library,
                      try Data(contentsOf: source) == original else { throw StudioProblem("De gegevens zijn gewijzigd.") }
                try beforeCommit()
                try sql(db, "COMMIT")
                return library
            } catch {
                try? sql(db, "ROLLBACK")
                throw error
            }
        }
    }
}
