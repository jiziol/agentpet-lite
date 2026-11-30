import Foundation
import CSQLite
import CoreFoundation

/// Read-only, exact-ID metadata. Never select a conversation by working directory.
public enum CodexMetadata {
    public struct Record: Sendable, Equatable {
        public let title: String?
        public let model: String?
        public let rolloutPath: String?
        public let isDesktop: Bool
        public internal(set) var desktopFallback: Bool = false
    }

    public static var defaultHome: String {
        ProcessInfo.processInfo.environment["CODEX_HOME"] ?? NSHomeDirectory() + "/.codex"
    }

    public static func databasePath(home: String) -> String? {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: home)) ?? []
        return files.compactMap { name -> (Int, String)? in
            guard name.hasPrefix("state_"), name.hasSuffix(".sqlite"),
                  let version = Int(name.dropFirst(6).dropLast(7)) else { return nil }
            return (version, home + "/" + name)
        }.max { $0.0 < $1.0 }?.1
    }

    public static func read(sessionID: String, home: String = defaultHome) -> Record? {
        guard UUID(uuidString: sessionID) != nil, let path = databasePath(home: home) else { return nil }
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else {
            if let db { sqlite3_close(db) }; return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 100)
        var schema: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(threads)", -1, &schema, nil) == SQLITE_OK else { return nil }
        var columns = Set<String>()
        while sqlite3_step(schema) == SQLITE_ROW {
            if let value = sqlite3_column_text(schema, 1) { columns.insert(String(cString: value)) }
        }
        sqlite3_finalize(schema)
        guard columns.contains("id"), columns.contains("title") else { return nil }
        let title = columns.contains("name") ? "COALESCE(NULLIF(name, ''), title)" : "title"
        let model = columns.contains("model") ? "model" : "NULL"
        let rollout = columns.contains("rollout_path") ? "rollout_path" : "NULL"
        let origin = columns.contains("originator") ? "originator" : "NULL"
        let sourceColumn = columns.contains("source") ? "source" : "NULL"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT \(title), \(model), \(rollout), \(origin), \(sourceColumn) FROM threads WHERE id = ? LIMIT 1", -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, 1, sessionID, -1, transient)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        func string(_ index: Int32) -> String? {
            guard let pointer = sqlite3_column_text(statement, index) else { return nil }
            let result = String(cString: pointer).trimmingCharacters(in: .whitespacesAndNewlines)
            return result.isEmpty ? nil : result
        }
        let originator = string(3)?.lowercased()
        let source = string(4)
        let isTUIOrigin = originator == "codex-tui"
        // Desktop-resumed threads may keep a custom originator. The versioned
        // desktop SQLite state can establish the exact route for those threads.
        // Recent app-server versions can retain the original CLI source even
        // after a Desktop turn. The current Desktop database can establish an
        // alternate route while an exact terminal target still takes priority.
        let hasDesktopRoute = (source == "vscode" || (source == "cli" && isTUIOrigin))
            && hasDesktopNavigationEvidence(sessionID: sessionID, home: home,
                                            allowLegacyJSON: source == "vscode" && isTUIOrigin)
        return Record(title: string(0).map { String($0.prefix(240)) },
                      model: string(1).map { String($0.prefix(80)) }, rolloutPath: string(2),
                      isDesktop: originator?.contains("codex desktop") == true || (source == "vscode" && hasDesktopRoute),
                      desktopFallback: source == "cli" && hasDesktopRoute)
    }

    /// Persistent navigation availability, not exclusive live host ownership or
    /// a read receipt. Inspect only versioned activity/tab markers, never content.
    private static func hasDesktopNavigationEvidence(sessionID: String, home: String, allowLegacyJSON: Bool) -> Bool {
        let activityKey = "thread-user-activity-times-v1"
        let tabsKey = "thread-tab-routes-v1:" + sessionID
        let sqlitePath = home + "/.codex-global-state.sqlite"
        let atoms: [String: Any]?
        if FileManager.default.fileExists(atPath: sqlitePath) {
            atoms = desktopSQLiteAtoms(path: sqlitePath, keys: [activityKey, tabsKey])
        } else {
            atoms = allowLegacyJSON ? legacyDesktopAtoms(home: home) : nil
        }
        guard let atoms else { return false }
        if let activity = atoms[activityKey] as? [String: Any],
           let timestamp = activity["[\"local\",\"\(sessionID)\"]"] as? NSNumber,
           CFGetTypeID(timestamp) != CFBooleanGetTypeID(),
           timestamp.doubleValue.isFinite, timestamp.doubleValue > 0 { return true }
        // Desktop may evict activity for a background thread. A saved tab
        // topology (including an empty one) is independent exact-ID evidence.
        guard let tabs = atoms[tabsKey] as? [String: Any],
              let version = tabs["version"] as? NSNumber,
              CFGetTypeID(version) != CFBooleanGetTypeID(), version.doubleValue == 1,
              tabs["routes"] is [Any], tabs["topology"] is [String: Any] else { return false }
        return true
    }

    private static let desktopStateValueLimit = 4_194_304

    private static func legacyDesktopAtoms(home: String) -> [String: Any]? {
        let path = home + "/.codex-global-state.json"
        guard let size = try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber,
              size.intValue <= desktopStateValueLimit, let data = FileManager.default.contents(atPath: path),
              data.count <= desktopStateValueLimit,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return root["electron-persisted-atom-state"] as? [String: Any]
    }

    /// The migrated JSON can remain on disk as a backup. A versioned SQLite
    /// database takes precedence, including when it has no matching markers.
    private static func desktopSQLiteAtoms(path: String, keys: [String]) -> [String: Any]? {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else { return nil }
        sqlite3_busy_timeout(db, 100)
        // Read the owner and markers in the same snapshot across account switches.
        guard sqlite3_exec(db, "BEGIN", nil, nil, nil) == SQLITE_OK else { return nil }
        var version: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA user_version", -1, &version, nil) == SQLITE_OK else { return nil }
        let supported = sqlite3_step(version) == SQLITE_ROW && sqlite3_column_int(version, 0) == 1
        sqlite3_finalize(version)
        guard supported else { return nil }

        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT value FROM settings WHERE scope = ? AND key = ? LIMIT 1", -1,
                                 &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        func read(scope: String, key: String) -> Data? {
            sqlite3_reset(statement)
            sqlite3_bind_text(statement, 1, scope, -1, transient)
            sqlite3_bind_text(statement, 2, key, -1, transient)
            guard sqlite3_step(statement) == SQLITE_ROW, sqlite3_column_type(statement, 0) == SQLITE_TEXT else { return nil }
            let count = Int(sqlite3_column_bytes(statement, 0))
            guard count <= desktopStateValueLimit, let bytes = sqlite3_column_blob(statement, 0) else { return nil }
            return Data(bytes: bytes, count: count)
        }
        let owner = read(scope: "global", key: "electron-renderer-content-owner").flatMap {
            (try? JSONSerialization.jsonObject(with: $0, options: .fragmentsAllowed)) as? String
        }
        var atoms: [String: Any] = [:]
        for key in keys {
            let data = read(scope: "atom", key: key)
                ?? owner.flatMap { read(scope: "electron-owner-atoms:" + $0, key: key) }
            if let data { atoms[key] = try? JSONSerialization.jsonObject(with: data) }
        }
        return atoms
    }

    public static func threadURL(sessionID: String) -> URL? {
        guard UUID(uuidString: sessionID) != nil else { return nil }
        return URL(string: "codex://threads/\(sessionID)")
    }

    /// Read acknowledgement from the client's native persisted unread set.
    /// A true -> false transition after navigation is evidence of a read; a
    /// missing schema or an already-read thread is NOT a navigation receipt.
    public static func nativeUnread(sessionID: String, home: String = defaultHome) -> Bool? {
        let path = home + "/.codex-global-state.json"
        guard let size = try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber,
              size.intValue <= 4_194_304,
              let data = FileManager.default.contents(atPath: path),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let state = root["electron-thread-read-state-v1"] as? [String: Any],
              state["version"] as? Int == 1,
              let identities = state["unreadByIdentity"] as? [String: [String: [String]]] else { return nil }
        return identities.values.contains { $0.values.contains { $0.contains(sessionID) } }
    }
}
