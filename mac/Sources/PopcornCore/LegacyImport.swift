import Foundation
import SQLite3

/// The old (web) app kept its library inside the page's localStorage, a
/// SQLite file under ~/Library/WebKit. This reads it once, so nothing you
/// were watching is lost in the move to the native app.
public enum LegacyImport {
    static let storageKey = "pt.library.v1"
    /// bundle ids the web app shipped under
    static let bundleIds = ["app.popcorntime.nightly", "app.popcorntime"]

    /// Every localStorage database the old app may have left on this Mac.
    public static func databases(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        var found: [URL] = []
        for id in bundleIds {
            let root = home.appendingPathComponent("Library/WebKit/\(id)/WebsiteData")
            guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in walker where url.lastPathComponent == "localstorage.sqlite3" {
                found.append(url)
            }
        }
        return found
    }

    /// The library kept in `database`, or nil when there is none there. The
    /// file is copied first (with its write-ahead log, where recent changes
    /// live), so the original is never opened or changed.
    public static func read(database: URL) -> LibraryState? {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("pt-legacy-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }
        do {
            try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
            for suffix in ["", "-wal", "-shm"] {
                let src = URL(fileURLWithPath: database.path + suffix)
                if fm.fileExists(atPath: src.path) {
                    try fm.copyItem(at: src, to: tmp.appendingPathComponent("ls.sqlite3" + suffix))
                }
            }
        } catch {
            return nil
        }
        var db: OpaquePointer?
        guard sqlite3_open_v2(tmp.appendingPathComponent("ls.sqlite3").path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return nil
        }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT value FROM ItemTable WHERE key = ?1", -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, storageKey, -1, transient)
        guard sqlite3_step(stmt) == SQLITE_ROW, let bytes = sqlite3_column_blob(stmt, 0) else { return nil }
        let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0)))
        // WebKit stores localStorage values as UTF-16 (little endian)
        guard let json = String(data: data, encoding: .utf16LittleEndian)?.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(LibraryState.self, from: json)
    }

    /// The fullest library found in the old app's storage.
    public static func find(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> LibraryState? {
        databases(home: home).compactMap(read(database:))
            .max { ($0.progress.count + $0.watchlist.count) < ($1.progress.count + $1.watchlist.count) }
    }
}
