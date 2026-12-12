import Foundation
import SQLite3

/// The single-file transport for large projects. Connections are confined to one save/open worker.
/// Only a private staging copy is ever opened for writing.
final class ProjectTileDatabase {
#if DEBUG
    @TaskLocal static var testMaximumPages: Int?
#endif
    private let database: OpaquePointer
    private static let applicationID = 0x41544658
    static func recognizes(_ url: URL) -> Bool {
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let file = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? file.close() }
        return (try? file.read(upToCount: 16)) == Data("SQLite format 3\0".utf8)
    }

    init(_ url: URL, writing: Bool, creating: Bool = false) throws {
        var handle: OpaquePointer?
        let mode = writing ? SQLITE_OPEN_READWRITE | (creating ? SQLITE_OPEN_CREATE : 0) : SQLITE_OPEN_READONLY
        guard let parent = realpath(url.deletingLastPathComponent().path, nil) else { throw CocoaError(.fileNoSuchFile) }
        defer { free(parent) }
        let path = String(cString: parent) + "/" + url.lastPathComponent
        guard sqlite3_open_v2(path, &handle, mode | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? url.lastPathComponent
            sqlite3_close(handle)
            throw PersistenceError.invalidProject("\(url.lastPathComponent) · \(message)")
        }
        database = handle
        sqlite3_limit(handle, SQLITE_LIMIT_LENGTH, 16 * 1024 * 1024)
        try execute("PRAGMA trusted_schema=OFF")
        if creating {
            try execute("PRAGMA application_id=\(Self.applicationID)")
            try execute("PRAGMA user_version=1")
            try execute("CREATE TABLE assets (name TEXT PRIMARY KEY, bytes BLOB NOT NULL) WITHOUT ROWID")
        }
        guard try integer("PRAGMA application_id") == Self.applicationID,
              try integer("PRAGMA user_version") == 1,
              try integer("SELECT count(*) FROM sqlite_schema WHERE type IN ('trigger','view')") == 0 else {
            throw PersistenceError.invalidProject("无法识别分块工程版本或结构")
        }
        if writing {
            try execute("PRAGMA journal_mode=DELETE")
            try execute("PRAGMA synchronous=FULL")
#if DEBUG
            if let pages = Self.testMaximumPages {
                try execute("PRAGMA max_page_count=\(max(1, pages))")
            }
#endif
        }
    }

    deinit { sqlite3_close(database) }

    private func failure() -> Error {
        if sqlite3_errcode(database) == SQLITE_FULL { return CocoaError(.fileWriteOutOfSpace) }
        return PersistenceError.invalidProject(String(cString: sqlite3_errmsg(database)))
    }

    func execute(_ sql: String) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw failure() }
    }

    private func statement<T>(_ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        var query: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &query, nil) == SQLITE_OK, let query else { throw failure() }
        defer { sqlite3_finalize(query) }
        return try body(query)
    }

    private func integer(_ sql: String) throws -> Int {
        try statement(sql) { query in
            guard sqlite3_step(query) == SQLITE_ROW else { throw failure() }
            return Int(sqlite3_column_int64(query, 0))
        }
    }

    private func bind(_ name: String, to query: OpaquePointer) throws {
        guard sqlite3_bind_text(query, 1, name, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK else { throw failure() }
    }

    func read(_ name: String, maximum: Int) throws -> Data {
        try statement("SELECT bytes FROM assets WHERE name=?") { query in
            try bind(name, to: query)
            let result = sqlite3_step(query)
            if result == SQLITE_DONE { throw ProjectArchiveV2Error.missingAsset(name) }
            guard result == SQLITE_ROW else { throw failure() }
            let count = Int(sqlite3_column_bytes(query, 0))
            guard count > 0, count <= maximum, let bytes = sqlite3_column_blob(query, 0) else {
                throw ProjectArchiveV2Error.assetTooLarge(path: name, byteCount: count)
            }
            return Data(bytes: bytes, count: count)
        }
    }

    func put(_ name: String, _ bytes: Data) throws {
        try statement("INSERT OR REPLACE INTO assets VALUES(?,?)") { query in
            try bind(name, to: query)
            try bytes.withUnsafeBytes { buffer in
                // SQLite borrows this pointer. End the borrow even when step fails.
                defer { sqlite3_clear_bindings(query) }
                guard sqlite3_bind_blob64(query, 2, buffer.baseAddress, UInt64(buffer.count), nil) == SQLITE_OK,
                      sqlite3_step(query) == SQLITE_DONE else { throw failure() }
            }
        }
    }

    func remove(_ name: String) throws {
        try statement("DELETE FROM assets WHERE name=?") { query in
            try bind(name, to: query)
            guard sqlite3_step(query) == SQLITE_DONE else { throw failure() }
        }
    }
}
