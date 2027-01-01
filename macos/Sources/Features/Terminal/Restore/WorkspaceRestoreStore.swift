import CryptoKit
import Foundation
import SQLite3
import os

/// One connection owned by the restoration queue. The process lock also
/// prevents a second app instance from executing actions from this manifest.
final class WorkspaceRestoreStore {
    struct Snapshot {
        var generation: Int64 = 0
        var manifest = WorkspaceManifest()
        var structureOnly = false
        var quarantinedCorruptStore = false
        var unconfirmed = Set<UUID>()
        var legacyPanes = Set<UUID>()

        /// Native archives without a group reference are migration input only.
        /// Once a manifest exists, even an empty one, it owns all membership.
        mutating func reserveLegacyWorkspace(_ ids: Set<UUID>) -> Bool {
            guard generation == 0, !ids.isEmpty, legacyPanes.isDisjoint(with: ids) else { return false }
            legacyPanes.formUnion(ids)
            return true
        }
    }

    private let database: OpaquePointer
    private let lock: FileHandle
    private let limit = 8 * 1024 * 1024

    convenience init(directory: URL) throws {
        let lock = try Self.acquireLock(directory)
        _ = try Self.inspect(directory, lock: lock)
        try self.init(directory: directory, lock: lock)
    }

    static func openStore(_ directory: URL) throws -> (WorkspaceRestoreStore, Snapshot) {
        let lock = try acquireLock(directory)
        var snapshot: Snapshot
        do {
            snapshot = try inspect(directory, lock: lock)
        } catch WorkspaceRestoreError.invalid {
            try quarantine(directory)
            snapshot = Snapshot(quarantinedCorruptStore: true)
        }
        return (try WorkspaceRestoreStore(directory: directory, lock: lock), snapshot)
    }

    // Opening a WAL database can change its sidecars even before the first
    // write. Inspect a private copy under the writer lock and rebuild its SHM.
    private static func inspect(_ directory: URL, lock: FileHandle) throws -> Snapshot {
        let files = FileManager.default
        let database = directory.appendingPathComponent("workspace.sqlite")
        guard files.fileExists(atPath: database.path) else { return Snapshot() }
        let temporary = directory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: temporary, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        defer {
            do { try files.removeItem(at: temporary) } catch {
                NSLog("Could not remove temporary workspace inspection files")
            }
        }
        for name in ["workspace.sqlite", "workspace.sqlite-wal", "workspace.sqlite-journal"] {
            let source = directory.appendingPathComponent(name)
            guard files.fileExists(atPath: source.path) else { continue }
            var info = stat()
            guard lstat(source.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                throw WorkspaceRestoreError.unavailable
            }
            try files.copyItem(at: source, to: temporary.appendingPathComponent(name))
        }
        let probe = try WorkspaceRestoreStore(directory: temporary, lock: lock, inspecting: true)
        var snapshot = try probe.read()
        snapshot.unconfirmed = try probe.outstandingBindings()
        return snapshot
    }

    private static func quarantine(_ directory: URL) throws {
        let files = FileManager.default
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let parent = directory.appendingPathComponent("Quarantine")
        let destination = parent.appendingPathComponent("\(formatter.string(from: Date()))-\(UUID())")
        try files.createDirectory(at: parent, withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        try checkDirectory(parent)
        try files.createDirectory(at: destination, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        var moved = [String]()
        do {
            for name in ["workspace.sqlite-shm", "workspace.sqlite-wal", "workspace.sqlite-journal", "workspace.sqlite"] {
                let source = directory.appendingPathComponent(name)
                guard files.fileExists(atPath: source.path) else { continue }
                try files.moveItem(at: source, to: destination.appendingPathComponent(name))
                moved.append(name)
            }
        } catch {
            for name in moved.reversed() {
                try files.moveItem(at: destination.appendingPathComponent(name), to: directory.appendingPathComponent(name))
            }
            throw error
        }
    }

    private static func acquireLock(_ directory: URL) throws -> FileHandle {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try checkDirectory(directory)
        let descriptor = open(directory.appendingPathComponent("writer").path,
                              O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw WorkspaceRestoreError.unavailable }
        let lock = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw WorkspaceRestoreError.unavailable }
        return lock
    }

    private static func checkDirectory(_ directory: URL) throws {
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o077 == 0 else {
            throw WorkspaceRestoreError.unavailable
        }
    }

    private init(directory: URL, lock: FileHandle, inspecting: Bool = false) throws {
        self.lock = lock
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW
        // Foundation maps /private/var and /private/tmp back to their symlinks.
        // SQLite NOFOLLOW needs the physical parent, including in a test home.
        guard let physical = realpath(directory.path, nil) else { throw WorkspaceRestoreError.unavailable }
        defer { free(physical) }
        let path = String(cString: physical) + "/workspace.sqlite"
        let result = sqlite3_open_v2(path, &handle, flags, nil)
        guard result == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw Self.sqliteError(result)
        }
        guard chmod(path, 0o600) == 0 else {
            sqlite3_close(handle)
            throw WorkspaceRestoreError.unavailable
        }
        database = handle
        sqlite3_limit(database, SQLITE_LIMIT_LENGTH, Int32(limit * 2))
        guard try integer("PRAGMA user_version") <= 1 else { throw WorkspaceRestoreError.incompatible }
        if inspecting {
            guard try integer("SELECT count(*) FROM sqlite_master WHERE type='table' AND name='layouts'") == 1 else {
                throw WorkspaceRestoreError.invalid
            }
            return
        }
        try execute("PRAGMA journal_mode=WAL")
        try execute("PRAGMA synchronous=FULL")
        try execute("PRAGMA fullfsync=ON")
        try execute("""
            CREATE TABLE IF NOT EXISTS layouts (
              generation INTEGER PRIMARY KEY, version INTEGER NOT NULL,
              payload BLOB NOT NULL, digest BLOB NOT NULL,
              ownership BLOB NOT NULL, ownershipDigest BLOB NOT NULL
            );
            CREATE TABLE IF NOT EXISTS restoring (id BLOB PRIMARY KEY, attempts INTEGER NOT NULL);
            CREATE TABLE IF NOT EXISTS pending (binding BLOB PRIMARY KEY, request BLOB NOT NULL);
            """)
        if try integer("PRAGMA user_version") == 0 { try execute("PRAGMA user_version=1") }
    }

    deinit { sqlite3_close(database) }

    // v3 keeps the same checksummed binary plists. Each ownership entry
    // stores the raw UUIDs for pane, group, tab, binding and optional project
    // together, avoiding a second set of long UUID strings on every save.
    private struct CompactOwnership: Codable {
        let locations: [Data]
        let parked: Set<UUID>
        let parkedPanes: Set<UUID>?
        let eligible: Bool

        init(_ index: WorkspaceManifest.Ownership) {
            parked = index.parked
            parkedPanes = index.parkedPanes
            eligible = index.eligible
            locations = index.locations.map { pane, location in
                var bytes = Data(capacity: 80)
                for id in [pane, location.group, location.tab, location.binding, location.project].compactMap({ $0 }) {
                    withUnsafeBytes(of: id.uuid) { bytes.append(contentsOf: $0) }
                }
                return bytes
            }
        }

        func expanded() throws -> WorkspaceManifest.Ownership {
            var index = WorkspaceManifest.Ownership(parked: parked, parkedPanes: parkedPanes, eligible: eligible)
            for entry in locations {
                guard entry.count == 64 || entry.count == 80 else { throw WorkspaceRestoreError.invalid }
                try entry.withUnsafeBytes { bytes in
                    func uuid(_ offset: Int) -> UUID {
                        UUID(uuid: bytes.loadUnaligned(fromByteOffset: offset, as: uuid_t.self))
                    }
                    let pane = uuid(0)
                    guard index.locations[pane] == nil else { throw WorkspaceRestoreError.invalid }
                    index.locations[pane] = .init(group: uuid(16), tab: uuid(32), binding: uuid(48),
                                                  project: bytes.count == 80 ? uuid(64) : nil)
                }
            }
            return index
        }
    }

    func read() throws -> Snapshot {
        // Even a readable latest layout must not displace a newer-format backup.
        guard try integer("SELECT EXISTS(SELECT 1 FROM layouts WHERE version NOT IN (1,2,3))") == 0 else {
            throw WorkspaceRestoreError.incompatible
        }
        return try query("SELECT generation,version,payload,digest,ownership,ownershipDigest FROM layouts ORDER BY generation DESC LIMIT 2") { row in
            guard try step(row) else { return Snapshot() }
            let generation = sqlite3_column_int64(row, 0)
            guard generation > 0 else { throw WorkspaceRestoreError.invalid }
            let ownership: WorkspaceManifest.Ownership
            if sqlite3_column_int(row, 1) == 3 {
                ownership = try decode(CompactOwnership.self, row: row, column: 4).expanded()
            } else {
                ownership = try decode(WorkspaceManifest.Ownership.self, row: row, column: 4)
            }
            if let manifest = try? decode(WorkspaceManifest.self, row: row, column: 2),
               (try? manifest.ownership()) == ownership {
                return Snapshot(generation: generation, manifest: manifest)
            }
            guard try step(row) else { throw WorkspaceRestoreError.invalid }
            guard sqlite3_column_int64(row, 0) == generation - 1 else { throw WorkspaceRestoreError.invalid }
            let previous = try decode(WorkspaceManifest.self, row: row, column: 2)
            guard let fallback = try? previous.fallback(to: ownership) else { throw WorkspaceRestoreError.invalid }
            return Snapshot(generation: generation, manifest: fallback, structureOnly: true)
        }
    }

    @discardableResult
    func commit(_ manifest: WorkspaceManifest, replacing generation: Int64) throws -> Int64 {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let ownership = try encoder.encode(CompactOwnership(manifest.ownership()))
        let data = try encoder.encode(manifest)
        guard data.count <= limit, ownership.count <= limit, generation < Int64.max else {
            throw WorkspaceRestoreError.invalid
        }
        return try transaction {
            let latest = try read()
            guard latest.generation == generation else { throw WorkspaceRestoreError.stale }
            if generation > 0, !latest.structureOnly,
               try manifest.matches(latest.manifest, encoded: data, using: encoder) { return generation }
            let next = generation + 1
            if latest.structureOnly {
                // Replace the corrupt generation with the validated, restricted
                // fallback in this transaction before pruning its predecessor.
                try execute("DELETE FROM layouts WHERE generation = \(generation)")
                try insert(encoder.encode(latest.manifest), ownership: encoder.encode(CompactOwnership(latest.manifest.ownership())),
                           generation: generation)
            }
            try insert(data, ownership: ownership, generation: next)
            try execute("DELETE FROM layouts WHERE generation < \(generation)")
            return next
        }
    }

    private func insert(_ data: Data, ownership: Data, generation: Int64) throws {
        guard data.count <= limit, ownership.count <= limit else { throw WorkspaceRestoreError.invalid }
        let payload = try (data as NSData).compressed(using: .lzfse) as Data
        let index = try (ownership as NSData).compressed(using: .lzfse) as Data
        guard payload.count <= limit, index.count <= limit else { throw WorkspaceRestoreError.invalid }
        try run("INSERT INTO layouts VALUES (\(generation),3,?,?,?,?)",
                [payload, digest(payload, generation), index, digest(index, generation)])
    }

    func outstandingBindings() throws -> Set<UUID> {
        try query("SELECT binding FROM pending") { row in
            var bindings = Set<UUID>()
            while try step(row) {
                guard sqlite3_column_bytes(row, 0) == 36, let bytes = sqlite3_column_text(row, 0),
                      let id = UUID(uuidString: String(cString: bytes)) else { throw WorkspaceRestoreError.invalid }
                bindings.insert(id)
            }
            return bindings
        }
    }

    func beginRestore(_ group: UUID) throws -> Int {
        let key = Data(group.uuidString.utf8)
        return try transaction {
            try run("INSERT INTO restoring VALUES (?,1) ON CONFLICT(id) DO UPDATE SET attempts=attempts+1", [key])
            return try query("SELECT attempts FROM restoring WHERE id=?", [key]) { row in
                guard try step(row) else { throw WorkspaceRestoreError.invalid }
                return Int(sqlite3_column_int(row, 0))
            }
        }
    }

    // AppKit can request other groups between construction and presentation.
    // Only an attempt actively constructing or presenting counts as a crash.
    func pauseRestore(_ group: UUID) throws {
        try run("UPDATE restoring SET attempts=attempts-1 WHERE id=? AND attempts>0",
                [Data(group.uuidString.utf8)])
    }

    func finishRestore(_ group: UUID) throws {
        try run("DELETE FROM restoring WHERE id=?", [Data(group.uuidString.utf8)])
    }

    func claim(pane: UUID, binding: UUID, request: UUID) throws {
        try transaction {
            let current = try read()
            guard current.manifest.eligible,
                  let owner = try current.manifest.ownership().locations[pane], owner.binding == binding,
                  !current.manifest.parkedPositions.contains(pane),
                  let group = current.manifest.groups.first(where: { $0.id == owner.group }),
                  let tab = group.tabs.first(where: { $0.id == owner.tab }),
                  let record = tab.state.surfaceTree.first(where: { $0.id == pane }),
                  (record.kind == .shell && record.directory != nil) || (record.kind == .persistent && record.persistentProof != nil) else {
                throw WorkspaceRestoreError.stale
            }
            try run("INSERT OR IGNORE INTO pending VALUES (?,?)",
                    [Data(binding.uuidString.utf8), Data(request.uuidString.utf8)])
            guard sqlite3_changes(database) == 1 else { throw WorkspaceRestoreError.uncertain }
        }
    }

    func clearUnconfirmed(binding: UUID) throws {
        try run("DELETE FROM pending WHERE binding=?", [Data(binding.uuidString.utf8)])
    }

    func confirm(binding: UUID, request: UUID) throws {
        try run("DELETE FROM pending WHERE binding=? AND request=?",
                [Data(binding.uuidString.utf8), Data(request.uuidString.utf8)])
        guard sqlite3_changes(database) == 1 else { throw WorkspaceRestoreError.stale }
    }

    private func digest(_ data: Data, _ generation: Int64) -> Data {
        var hash = SHA256()
        hash.update(data: Data(String(generation).utf8))
        hash.update(data: data)
        return Data(hash.finalize())
    }

    private func decode<Value: Decodable>(_ type: Value.Type, row: OpaquePointer, column: Int32) throws -> Value {
        func blob(_ index: Int32) throws -> Data {
            let count = Int(sqlite3_column_bytes(row, index))
            guard count > 0, count <= limit, let bytes = sqlite3_column_blob(row, index) else {
                throw WorkspaceRestoreError.invalid
            }
            return Data(bytes: bytes, count: count)
        }
        let data = try blob(column)
        guard try digest(data, sqlite3_column_int64(row, 0)) == blob(column + 1) else {
            throw WorkspaceRestoreError.invalid
        }
        // Version 1 stored the same binary plists verbatim.
        do {
            let bytes = sqlite3_column_int(row, 1) >= 2 ? try (data as NSData).decompressed(using: .lzfse) as Data : data
            guard bytes.count <= limit else { throw WorkspaceRestoreError.invalid }
            return try PropertyListDecoder().decode(type, from: bytes)
        } catch {
            throw WorkspaceRestoreError.invalid
        }
    }

    private func transaction<Value>(_ body: () throws -> Value) throws -> Value {
        try execute("BEGIN IMMEDIATE")
        do {
            let value = try body()
            try execute("COMMIT")
            return value
        } catch {
            if sqlite3_get_autocommit(database) == 0 { try execute("ROLLBACK") }
            throw error
        }
    }

    private static func sqliteError(_ code: Int32) -> WorkspaceRestoreError {
        switch code & 0xff {
        case SQLITE_CORRUPT, SQLITE_NOTADB: return .invalid
        default: return .unavailable
        }
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw WorkspaceRestoreError.unavailable }
    }

    private func integer(_ sql: String) throws -> Int64 {
        try query(sql) { row in
            guard try step(row) else { throw WorkspaceRestoreError.invalid }
            return sqlite3_column_int64(row, 0)
        }
    }

    private func run(_ sql: String, _ values: [Data]) throws {
        try query(sql, values) { row in
            guard try !step(row) else { throw WorkspaceRestoreError.invalid }
        }
    }

    private func step(_ row: OpaquePointer) throws -> Bool {
        let result = sqlite3_step(row)
        switch result {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw Self.sqliteError(result)
        }
    }

    private func query<Value>(_ sql: String, _ values: [Data] = [], _ body: (OpaquePointer) throws -> Value) throws -> Value {
        var statement: OpaquePointer?
        let result = sqlite3_prepare_v2(database, sql, -1, &statement, nil)
        guard result == SQLITE_OK, let statement else { throw Self.sqliteError(result) }
        defer { sqlite3_finalize(statement) }
        for (index, data) in values.enumerated() {
            let result = data.withUnsafeBytes {
                sqlite3_bind_blob(statement, Int32(index + 1), $0.baseAddress, Int32($0.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            guard result == SQLITE_OK else { throw WorkspaceRestoreError.unavailable }
        }
        return try body(statement)
    }
}

/// Mutable state is confined to this queue, including the expected generation.
/// A failed operation never advances the writer's base version.
final class WorkspaceRestoreWriter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.ghostty.workspace.restore", qos: .userInitiated)
    private var store: WorkspaceRestoreStore?
    // Encoding AppKit references must not wait for an in-flight full disk sync.
    private let published = OSAllocatedUnfairLock(initialState: Int64(0))
    private var generation: Int64 = 0 {
        didSet { published.withLock { $0 = generation } }
    }

    func open(_ directory: URL) throws -> WorkspaceRestoreStore.Snapshot {
        try queue.sync {
            let (database, snapshot) = try WorkspaceRestoreStore.openStore(directory)
            store = database
            generation = snapshot.generation
            return snapshot
        }
    }

    var committedGeneration: Int64 { published.withLock { $0 } }

    func sync<Value>(_ action: (WorkspaceRestoreStore) throws -> Value) throws -> Value {
        try queue.sync {
            guard let store else { throw WorkspaceRestoreError.unavailable }
            return try action(store)
        }
    }

    func commit(_ manifest: WorkspaceManifest) throws {
        try sync { generation = try $0.commit(manifest, replacing: generation) }
    }

    func save(_ manifest: WorkspaceManifest, flush: Bool, success: @escaping @MainActor () -> Void = {},
              failure: @escaping @MainActor () -> Void) {
        let operation = DispatchWorkItem { [self] in
            do {
                guard let store else { throw WorkspaceRestoreError.unavailable }
                generation = try store.commit(manifest, replacing: generation)
                DispatchQueue.main.async { success() }
            } catch {
                DispatchQueue.main.async { failure() }
            }
        }
        if flush { queue.sync(execute: operation) } else { queue.async(execute: operation) }
    }
}
