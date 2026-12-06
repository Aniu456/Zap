import Foundation
import SQLite3

/// The legacy JSON is the fallback until the first transaction commits.
enum ClipboardHistoryDatabase {
    static func read(in directory: URL) throws -> [ClipboardItem] {
        if let database = try open(in: directory, create: false),
           let items = try database.read() { return items }
        do {
            let data = try Data(contentsOf: directory.appendingPathComponent("history.json"))
            return try JSONDecoder().decode([ClipboardItem].self, from: data)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
    }

    static func write(_ items: [ClipboardItem], after previous: [ClipboardItem]?, in directory: URL) throws {
        guard let database = try open(in: directory, create: true) else { throw CocoaError(.fileWriteUnknown) }
        let stored = try previous ?? database.read()
        try database.write(items, after: stored)
        // Once SQLite owns the history, a stale JSON would retain deleted text.
        guard previous == nil else { return }
        let legacy = directory.appendingPathComponent("history.json")
        do {
            try FileManager.default.removeItem(at: legacy)
        } catch CocoaError.fileNoSuchFile {
        } catch {
            NSLog("Zap legacy clipboard history cleanup failed: %@", error.localizedDescription)
        }
    }

    private static func open(in directory: URL, create: Bool) throws -> Connection? {
        let url = directory.appendingPathComponent("history.sqlite3")
        guard create || FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try Connection(url: url, create: create)
    }

    private final class Connection {
        private let handle: OpaquePointer

        init(url: URL, create: Bool) throws {
            var opened: OpaquePointer?
            // A reader may need to recover a rollback journal after an interrupted write.
            let flags = SQLITE_OPEN_READWRITE | (create ? SQLITE_OPEN_CREATE : 0)
            guard sqlite3_open_v2(url.path, &opened, flags, nil) == SQLITE_OK, let opened else {
                sqlite3_close(opened)
                throw CocoaError(.fileReadUnknown)
            }
            handle = opened
            sqlite3_busy_timeout(handle, 2_000)
        }

        deinit { sqlite3_close(handle) }

        func read() throws -> [ClipboardItem]? {
            try run("BEGIN")
            defer { try? run("ROLLBACK") }
            var initialized = false
            try statement("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'history_order'") {
                initialized = try step($0) == SQLITE_ROW
            }
            guard initialized else { return nil }
            let decoder = JSONDecoder()
            var order: [UUID]?
            try statement("SELECT ids FROM history_order WHERE id = 1") {
                if try step($0) == SQLITE_ROW { order = try decoder.decode([UUID].self, from: blob($0)) }
            }
            guard let order else { return nil }
            var records: [UUID: ClipboardItem] = [:]
            try statement("SELECT payload FROM history_records") { query in
                while try step(query) == SQLITE_ROW {
                    let item = try decoder.decode(ClipboardItem.self, from: blob(query))
                    records[item.id] = item
                }
            }
            return try order.map { id in
                guard let item = records[id] else { throw CocoaError(.fileReadCorruptFile) }
                return item
            }
        }

        func write(_ items: [ClipboardItem], after previous: [ClipboardItem]?) throws {
            try run("BEGIN IMMEDIATE")
            do {
                if previous == nil {
                    try run("CREATE TABLE IF NOT EXISTS history_records (id TEXT PRIMARY KEY, payload BLOB NOT NULL)")
                    try run("CREATE TABLE IF NOT EXISTS history_order (id INTEGER PRIMARY KEY, ids BLOB NOT NULL)")
                    try run("DELETE FROM history_records")
                }
                let ids = items.map(\.id)
                let retained = Set(ids)
                let old = Dictionary((previous ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                let encoder = JSONEncoder()
                try statement("DELETE FROM history_records WHERE id = ?") { query in
                    for id in old.keys where !retained.contains(id) {
                        try bind(id, to: query)
                        try execute(query)
                    }
                }
                try statement("INSERT OR REPLACE INTO history_records VALUES (?, ?)") { query in
                    for item in items where old[item.id] != item {
                        try bind(item.id, to: query)
                        try bind(encoder.encode(item), to: query, column: 2)
                        try execute(query)
                    }
                }
                if ids != previous?.map(\.id) {
                    try statement("INSERT OR REPLACE INTO history_order VALUES (1, ?)") { query in
                        try bind(encoder.encode(ids), to: query, column: 1)
                        try execute(query)
                    }
                }
                try run("COMMIT")
            } catch {
                try? run("ROLLBACK")
                throw error
            }
        }

        private func run(_ sql: String) throws {
            try check(sqlite3_exec(handle, sql, nil, nil, nil))
        }

        private func statement(_ sql: String, using body: (OpaquePointer) throws -> Void) throws {
            var query: OpaquePointer?
            try check(sqlite3_prepare_v2(handle, sql, -1, &query, nil))
            guard let query else { throw CocoaError(.fileReadCorruptFile) }
            defer { sqlite3_finalize(query) }
            try body(query)
        }

        private func step(_ query: OpaquePointer) throws -> Int32 {
            let result = sqlite3_step(query)
            if result != SQLITE_ROW && result != SQLITE_DONE { try check(result) }
            return result
        }

        private func execute(_ query: OpaquePointer) throws {
            _ = try step(query)
            try check(sqlite3_reset(query))
        }

        private func bind(_ id: UUID, to query: OpaquePointer) throws {
            try check(sqlite3_bind_text(query, 1, id.uuidString, -1, transient))
        }

        private func bind(_ data: Data, to query: OpaquePointer, column: Int32) throws {
            try data.withUnsafeBytes { bytes in
                try check(sqlite3_bind_blob(query, column, bytes.baseAddress, Int32(bytes.count), transient))
            }
        }

        private func blob(_ query: OpaquePointer) -> Data {
            guard let bytes = sqlite3_column_blob(query, 0) else { return Data() }
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(query, 0)))
        }

        private var transient: sqlite3_destructor_type { unsafeBitCast(-1, to: sqlite3_destructor_type.self) }

        private func check(_ status: Int32) throws {
            guard status == SQLITE_OK else {
                throw NSError(domain: "Zap.ClipboardHistoryDatabase", code: Int(status),
                              userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(handle))])
            }
        }
    }
}
