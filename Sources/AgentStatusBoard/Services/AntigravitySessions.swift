import Darwin
import Foundation
import SQLite3

/// The desktop app's summaries and step databases. Keep the last good reads
/// across refreshes, but always recheck daemon liveness and session age.
actor AntigravitySessions {
    static func desktopRoot(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent(".gemini/antigravity", isDirectory: true)
    }

    static func isAvailable(
        root: URL = desktopRoot(),
        app: URL = URL(fileURLWithPath: "/Applications/Antigravity.app", isDirectory: true)
    ) -> Bool {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        return (fm.fileExists(atPath: root.path, isDirectory: &isDirectory) && isDirectory.boolValue)
            || fm.fileExists(atPath: app.path)
    }

    private let root: URL
    private var summaries = DatabaseCache<[Conversation]>()
    private var pendingSteps: [String: DatabaseCache<Bool>] = [:]

    init(root: URL) {
        self.root = root
    }

    func tasks(now: Date, names: SessionNames) -> [AgentTask] {
        guard Self.isDirectory(root) else { return [] }
        let summaryURL = root.appendingPathComponent("conversation_summaries.db")
        guard let rows = summaries.read(at: summaryURL, files: DatabaseFiles(at: summaryURL),
                                        query: Self.readConversations) else { return [] }
        let byID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        pendingSteps = pendingSteps.filter { byID[$0.key] != nil }
        let families = Dictionary(grouping: byID.values) { Self.topLevelID(of: $0, in: byID) }
        let daemonAlive = Self.daemonIsAlive(in: root.appendingPathComponent("daemon"))
        let conversations = root.appendingPathComponent("conversations", isDirectory: true)
        let hasConversations = Self.isDirectory(conversations)
        let annotations = root.appendingPathComponent("annotations", isDirectory: true)
        let hasAnnotations = Self.isDirectory(annotations)

        return families.compactMap { id, family in
            guard let top = byID[id] else { return nil }
            var status: AgentTaskStatus = .done
            var lastModified: Date?
            var lastInput: Date?
            var lastDatabaseWrite: Date?

            for row in family {
                let url = conversations.appendingPathComponent("\(row.id).db")
                let files = hasConversations ? DatabaseFiles(at: url) : nil
                let databaseWrite = files?.modifiedAt
                lastModified = Self.latest(lastModified, row.modifiedAt)
                lastInput = Self.latest(lastInput, row.lastInputAt)
                lastDatabaseWrite = Self.latest(lastDatabaseWrite, databaseWrite)

                guard daemonAlive, row.isRunning(now: now) else { continue }
                if let databaseWrite, now.timeIntervalSince(databaseWrite) > 6 * 3600 { continue }
                let waiting = files.flatMap {
                    pendingSteps[row.id, default: DatabaseCache()].read(at: url, files: $0, query: Self.readWaiting)
                }
                if waiting == true {
                    status = .waitingReview
                } else if status == .done {
                    status = .running
                }
            }

            let lastActivity = status == .done
                ? lastModified ?? lastDatabaseWrite
                : Self.latest(Self.latest(lastModified, lastInput), lastDatabaseWrite)
            let workspace = top.workspace
            let title = names.name(forSessionId: id)
                ?? (hasAnnotations ? Self.annotationTitle(at: annotations.appendingPathComponent("\(id).pbtxt")) : nil)
                ?? Self.nonBlank(top.title)
                ?? SessionEventCollector.folderName(workspace)
                ?? AgentSource.antigravity.displayName
            return AgentTask(id: "antigravity-\(id)", source: .antigravity, title: title,
                             workspace: workspace, status: status, lastActivityAt: lastActivity ?? .distantPast,
                             summary: SessionEventCollector.summary(for: status), evidence: summaryURL.path,
                             note: status == .waitingReview ? "等待批准" : nil, sessionId: id)
        }
    }

    private struct Conversation {
        let id: String
        let title: String?
        let status: String?
        let notFullyIdle: Bool
        let parentID: String?
        let modifiedAt: Date?
        let lastInputAt: Date?
        let workspace: String?

        func isRunning(now: Date) -> Bool {
            if notFullyIdle { return true }
            switch status {
            case "CASCADE_RUN_STATUS_RUNNING", "CASCADE_RUN_STATUS_BUSY", "CASCADE_RUN_STATUS_CANCELING":
                return true
            case "CASCADE_RUN_STATUS_IDLE":
                return false
            default:
                return modifiedAt.map { now.timeIntervalSince($0) < 60 } ?? false
            }
        }
    }

    private static func topLevelID(of row: Conversation, in rows: [String: Conversation]) -> String {
        var current = row
        var seen: Set<String> = [row.id]
        while let parentID = current.parentID, let parent = rows[parentID] {
            // An orphan becomes the root of its subtree. If the chain loops,
            // keep this row visible rather than hiding it under an invalid parent.
            guard seen.insert(parentID).inserted else { return row.id }
            current = parent
        }
        return current.id
    }

    private struct HubProcess: Decodable {
        let pid: pid_t
    }

    private static func daemonIsAlive(in dir: URL) -> Bool {
        guard isDirectory(dir), let files = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return false }
        return files.contains { file in
            guard file.lastPathComponent.hasPrefix("hub_"), file.pathExtension == "json",
                  FileStamp(at: file) != nil, let data = try? Data(contentsOf: file),
                  let hub = try? JSONDecoder().decode(HubProcess.self, from: data),
                  hub.pid > 0 else { return false }
            return kill(hub.pid, 0) == 0 || errno == EPERM
        }
    }

    private static func isDirectory(_ url: URL) -> Bool {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return attrs?[.type] as? FileAttributeType == .typeDirectory
    }

    private static func readConversations(_ db: OpaquePointer) -> [Conversation]? {
        let sql = """
            SELECT conversation_id, title, status, not_fully_idle, parent_conversation_id,
                   last_modified_time, last_user_input_time, workspace_uris
              FROM conversation_summaries
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        func text(_ index: Int32) -> String? {
            sqlite3_column_text(statement, index).map { String(cString: $0) }
        }
        var rows: [Conversation] = []
        var result = sqlite3_step(statement)
        while result == SQLITE_ROW {
            // The ID is a filename stem in two other desktop directories.
            if let id = text(0), !id.isEmpty, id != ".", id != "..", !id.contains("/") {
                rows.append(Conversation(id: id, title: text(1), status: text(2),
                                         notFullyIdle: sqlite3_column_int(statement, 3) == 1,
                                         parentID: text(4), modifiedAt: timestamp(text(5)),
                                         lastInputAt: timestamp(text(6)), workspace: workspacePath(text(7))))
            }
            result = sqlite3_step(statement)
        }
        return result == SQLITE_DONE ? rows : nil
    }

    private static func readWaiting(_ db: OpaquePointer) -> Bool? {
        // Status 9 is WAITING. Its use for approval still needs a desktop repro.
        var statement: OpaquePointer?
        let sql = "SELECT EXISTS(SELECT 1 FROM steps WHERE status = 9)"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        let waiting = sqlite3_column_int(statement, 0) != 0
        return sqlite3_step(statement) == SQLITE_DONE ? waiting : nil
    }

    private static let summaryTime = Date.ISO8601FormatStyle(
        dateTimeSeparator: .space, timeZoneSeparator: .colon, includingFractionalSeconds: true
    )
    private static let summaryTimeWithoutFraction = Date.ISO8601FormatStyle(
        dateTimeSeparator: .space, timeZoneSeparator: .colon
    )

    private static func timestamp(_ value: String?) -> Date? {
        guard let value, !value.hasPrefix("0001-01-01") else { return nil }
        return (try? summaryTime.parse(value)) ?? (try? summaryTimeWithoutFraction.parse(value))
    }

    private static func workspacePath(_ value: String?) -> String? {
        guard let value, let uris = try? JSONDecoder().decode([String].self, from: Data(value.utf8)),
              let uri = uris.first, let url = URL(string: uri), url.isFileURL else { return nil }
        return url.path
    }

    private static func annotationTitle(at url: URL) -> String? {
        guard FileStamp(at: url) != nil, let text = try? String(contentsOf: url, encoding: .utf8),
              let match = text.firstMatch(of: /(?:^|\s)title\s*:\s*"((?:[^"\\]|\\.)*)"/) else { return nil }
        let title = match.1.replacingOccurrences(of: #"\\(["\\])"#, with: "$1", options: .regularExpression)
        return nonBlank(title) == nil ? nil : title
    }

    private static func nonBlank(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func latest(_ lhs: Date?, _ rhs: Date?) -> Date? {
        guard let lhs, let rhs else { return lhs ?? rhs }
        return max(lhs, rhs)
    }
}

private struct FileStamp: Equatable {
    let size: UInt64
    let modifiedAt: Date

    init?(at url: URL) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let size = attrs[.size] as? UInt64, let modifiedAt = attrs[.modificationDate] as? Date else { return nil }
        self.size = size
        self.modifiedAt = modifiedAt
    }
}

private struct DatabaseFiles: Equatable {
    let database: FileStamp?
    let wal: FileStamp?

    init(at url: URL) {
        database = FileStamp(at: url)
        wal = FileStamp(at: Self.walURL(for: url))
    }

    var modifiedAt: Date? {
        guard let database, let wal else { return database?.modifiedAt ?? wal?.modifiedAt }
        return max(database.modifiedAt, wal.modifiedAt)
    }

    private static func walURL(for url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + "-wal")
    }

    func queryCopy<Value>(of url: URL, query: (OpaquePointer) -> Value?) -> Value? {
        guard let database else { return nil }
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent("asb-antigravity-\(UUID())", isDirectory: true)
        guard (try? fm.createDirectory(at: temp, withIntermediateDirectories: false,
                                       attributes: [.posixPermissions: 0o700])) != nil else { return nil }
        defer { try? fm.removeItem(at: temp) }
        let copy = temp.appendingPathComponent("snapshot.db")
        do {
            try fm.copyItem(at: url, to: copy)
            guard FileStamp(at: copy)?.size == database.size else { return nil }
            if let wal {
                let walCopy = Self.walURL(for: copy)
                try fm.copyItem(at: Self.walURL(for: url), to: walCopy)
                guard FileStamp(at: walCopy)?.size == wal.size else { return nil }
            }
        } catch {
            return nil
        }
        // A checkpoint or commit between the copies may have mixed two versions.
        guard self == DatabaseFiles(at: url) else { return nil }

        // Open the private copy read-write. Antigravity's databases are in WAL
        // mode, and at rest (fully checkpointed) they have no -wal or -shm:
        // the system SQLite then refuses a read-only open (SQLITE_CANTOPEN,
        // seen on the real desktop data). Read-write lets SQLite create its
        // -shm/-wal beside the detached copy — never in the app's live
        // directory — and only SELECTs ever run on it.
        var db: OpaquePointer?
        let status = sqlite3_open_v2(copy.path, &db, SQLITE_OPEN_READWRITE, nil)
        defer { sqlite3_close(db) }
        guard status == SQLITE_OK, let db else { return nil }
        return query(db)
    }
}

private struct DatabaseCache<Value> {
    private var files: DatabaseFiles?
    private var value: Value?

    mutating func read(at url: URL, files: DatabaseFiles, query: (OpaquePointer) -> Value?) -> Value? {
        if self.files != files, let value = files.queryCopy(of: url, query: query) {
            self.files = files
            self.value = value
        }
        return value
    }
}
