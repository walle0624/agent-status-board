import Darwin
import Foundation
import os
import SQLite3
import Testing
@testable import AgentStatusBoard

private let now = Date(timeIntervalSince1970: 1_796_958_000) // 2026-12-11 03:00 UTC
private let idle = "CASCADE_RUN_STATUS_IDLE"
private let running = "CASCADE_RUN_STATUS_RUNNING"
private let zeroTime = "0001-01-01 00:00:00+00:00"

private struct DesktopFixture {
    let home: URL
    let root: URL
    let collector: AntigravitySessions
    let namesURL: URL
    var summary: URL { root.appendingPathComponent("conversation_summaries.db") }

    init() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("asb-antigravity-test-\(UUID())")
        root = AntigravitySessions.desktopRoot(home: home)
        collector = AntigravitySessions(root: root)
        namesURL = home.appendingPathComponent("names.json")
        for subdir in ["daemon", "conversations", "annotations"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(subdir),
                                                    withIntermediateDirectories: true)
        }
    }

    func remove() { try? FileManager.default.removeItem(at: home) }

    func tasks(at time: Date = now) async -> [String: AgentTask] {
        let tasks = await collector.tasks(now: time, names: SessionNames(url: namesURL))
        return Dictionary(uniqueKeysWithValues: tasks.compactMap { task in task.sessionId.map { ($0, task) } })
    }

    func database(_ id: String) -> URL { root.appendingPathComponent("conversations/\(id).db") }

    func writeHub(_ pid: pid_t, name: String = "hub_12345.json") throws {
        try #"{"pid":\#(pid),"other":{"ignored":"value"}}"#.write(
            to: root.appendingPathComponent("daemon/\(name)"), atomically: true, encoding: .utf8
        )
    }

    func annotation(_ id: String, _ text: String) throws {
        try text.write(to: root.appendingPathComponent("annotations/\(id).pbtxt"), atomically: true, encoding: .utf8)
    }

    func writeSummaries(_ rows: SummaryRow...) throws {
        try withDatabase(summary) { db in
            try sql(db, summarySchema)
            for row in rows { try sql(db, row.insert) }
        }
    }

    func writeSteps(_ id: String, _ statuses: [Int], at: Date = now.addingTimeInterval(-10)) throws {
        try withDatabase(database(id)) { db in
            try sql(db, stepSchema)
            for (index, status) in statuses.enumerated() {
                try sql(db, "INSERT INTO steps VALUES (\(index), 0, \(status))")
            }
        }
        try setModificationDate(at, of: database(id))
    }

    /// Checkpoint the schema, then leave the row only in the WAL. The target
    /// intentionally has no -shm and has never been opened by SQLite.
    func walSnapshot(at target: URL, schema: String, insert: String) throws {
        let stage = home.appendingPathComponent("staging-\(UUID()).db")
        try withDatabase(stage) { db in
            try sql(db, "PRAGMA journal_mode=WAL")
            try sql(db, schema)
            try sql(db, "PRAGMA wal_checkpoint(TRUNCATE)")
            try sql(db, insert)
            let fm = FileManager.default
            try fm.copyItem(at: stage, to: target)
            try fm.copyItem(at: sidecar(stage, "-wal"), to: sidecar(target, "-wal"))
        }
    }
}

private let summarySchema = """
    CREATE TABLE conversation_summaries (
        conversation_id TEXT PRIMARY KEY, title TEXT, status TEXT, not_fully_idle INTEGER,
        parent_conversation_id TEXT, nesting_depth INTEGER, last_modified_time TEXT,
        last_user_input_time TEXT, workspace_uris TEXT
    )
    """
private let stepSchema = "CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER, status INTEGER)"

private struct SummaryRow {
    let id: String
    var title: String? = nil
    var status: String? = idle
    var notFullyIdle = false
    var parent: String? = nil
    var modified: String = "2026-12-11 02:45:21.212644+00:00"
    var input: String = zeroTime
    var workspaces = ""

    var insert: String {
        func literal(_ value: String?) -> String {
            value.map { "'\($0.replacingOccurrences(of: "'", with: "''"))'" } ?? "NULL"
        }
        return """
            INSERT INTO conversation_summaries VALUES (
                \(literal(id)), \(literal(title)), \(literal(status)), \(notFullyIdle ? 1 : 0),
                \(literal(parent)), \(parent == nil ? 0 : 1), \(literal(modified)), \(literal(input)),
                \(literal(workspaces))
            )
            """
    }
}

private func withDatabase(_ url: URL, _ body: (OpaquePointer) throws -> Void) throws {
    var handle: OpaquePointer?
    let result = sqlite3_open(url.path, &handle)
    defer { sqlite3_close(handle) }
    try #require(result == SQLITE_OK)
    try body(try #require(handle))
}

private func sql(_ db: OpaquePointer, _ statement: String) throws {
    let result = sqlite3_exec(db, statement, nil, nil, nil)
    try #require(result == SQLITE_OK, "\(String(cString: sqlite3_errmsg(db)))")
}

private func sidecar(_ url: URL, _ suffix: String) -> URL {
    url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + suffix)
}

private func setModificationDate(_ date: Date, of url: URL) throws {
    try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
}

@Test func antigravitySessionStatesAndApproval() async throws {
    let f = try DesktopFixture()
    defer { f.remove() }
    try f.writeHub(getpid())
    try f.writeSummaries(
        .init(id: "running", status: running), .init(id: "idle", modified: "2026-12-11 02:59:59+00:00"),
        .init(id: "busy", status: "CASCADE_RUN_STATUS_BUSY"),
        .init(id: "canceling", status: "CASCADE_RUN_STATUS_CANCELING"),
        .init(id: "background", notFullyIdle: true),
        .init(id: "waiting", status: running), .init(id: "idle-waiting"),
        .init(id: "stale", status: running), .init(id: "wal-fresh", status: running)
    )
    try f.writeSteps("running", [3, 8, 11])
    try f.writeSteps("waiting", [3, 9, 8])
    try f.writeSteps("idle-waiting", [9])
    let stale = now.addingTimeInterval(-6 * 3600 - 1)
    try f.writeSteps("stale", [9], at: stale)
    try f.walSnapshot(at: f.database("wal-fresh"), schema: stepSchema, insert: "INSERT INTO steps VALUES (0, 0, 8)")
    try setModificationDate(stale, of: f.database("wal-fresh"))
    try setModificationDate(now.addingTimeInterval(-1), of: sidecar(f.database("wal-fresh"), "-wal"))

    let tasks = await f.tasks()
    #expect(tasks.mapValues(\.status) == [
        "running": .running, "idle": .done, "busy": .running, "canceling": .running,
        "background": .running, "waiting": .waitingReview, "idle-waiting": .done,
        "stale": .done, "wal-fresh": .running
    ])
    #expect(tasks["waiting"]?.note == "等待批准")
    #expect(tasks["idle-waiting"]?.note == nil)
    #expect(tasks["wal-fresh"]?.lastActivityAt == now.addingTimeInterval(-1))
    #expect(tasks["running"]?.lastActivityAt == now.addingTimeInterval(-10))
    #expect(tasks["busy"]?.source == .antigravity)
    #expect(tasks["busy"]?.id == "antigravity-busy")
}

@Test func antigravityDaemonLivenessAndUnknownStatusFallback() async throws {
    let f = try DesktopFixture()
    defer { f.remove() }
    try f.writeSummaries(
        .init(id: "running", status: running), .init(id: "background", notFullyIdle: true),
        .init(id: "blank", status: "", modified: "2026-12-11 02:59:01+00:00"),
        .init(id: "edge", status: nil, modified: "2026-12-11 02:59:00+00:00"),
        .init(id: "unspecified", status: "CASCADE_RUN_STATUS_UNSPECIFIED", modified: "2026-12-11 02:59:01+00:00"),
        .init(id: "unknown", status: "NEW_STATUS", modified: zeroTime)
    )
    try f.writeSteps("running", [9])
    try f.writeHub(0)
    try f.writeHub(.max, name: "hub_dead.json")
    try f.writeHub(getpid(), name: "other.json")
    #expect(await f.tasks().values.allSatisfy { $0.status == .done })

    try f.writeHub(getpid(), name: "hub_live.json")
    let tasks = await f.tasks()
    #expect(tasks.mapValues(\.status) == [
        "running": .waitingReview, "background": .running, "blank": .running,
        "edge": .done, "unspecified": .running, "unknown": .done
    ])
    try FileManager.default.removeItem(at: f.root.appendingPathComponent("daemon/hub_live.json"))
    #expect(await f.tasks().values.allSatisfy { $0.status == .done })
}

@Test func antigravityFoldsDescendantsAndKeepsOrphansAndCyclesVisible() async throws {
    let f = try DesktopFixture()
    defer { f.remove() }
    try f.writeHub(getpid())
    try f.writeSummaries(
        .init(id: "top", title: "Main"),
        .init(id: "child", parent: "top", input: "2026-12-11 02:59:59+00:00"),
        .init(id: "grandchild", status: running, parent: "child", modified: "2026-12-11 02:53:00+00:00"),
        .init(id: "orphan", status: running, parent: "missing"),
        .init(id: "orphan-child", parent: "orphan"),
        .init(id: "cycle-a", parent: "cycle-b"), .init(id: "cycle-b", parent: "cycle-a")
    )
    try f.writeSteps("grandchild", [9])
    let active = await f.tasks()
    #expect(Set(active.keys) == ["top", "orphan", "cycle-a", "cycle-b"])
    #expect(active["top"]?.status == .waitingReview)
    #expect(active["top"]?.title == "Main")
    #expect(active["top"]?.note == "等待批准")
    #expect(active["top"]?.lastActivityAt == now.addingTimeInterval(-1))
    #expect(active["orphan"]?.status == .running)

    try f.writeHub(0)
    let finished = await f.tasks()
    #expect(finished["top"]?.status == .done)
    #expect(finished["top"]?.lastActivityAt == now.addingTimeInterval(-420))
}

@Test func antigravityTitlePriorityAndZeroDates() async throws {
    let f = try DesktopFixture()
    defer { f.remove() }
    let workspace = #"["file:///tmp/test%20folder","file:///tmp/ignored"]"#
    try f.writeSummaries(
        .init(id: "pinned", title: "Summary", workspaces: workspace),
        .init(id: "annotation", title: "Summary", workspaces: workspace),
        .init(id: "summary", title: "Summary", workspaces: workspace),
        .init(id: "folder", title: " ", modified: zeroTime, workspaces: workspace),
        .init(id: "dubious", modified: zeroTime, workspaces: #"["", "file:///tmp/ignored"]"#),
        .init(id: "bare", modified: zeroTime)
    )
    try JSONEncoder().encode(["pinned": "置顶", "/tmp/test folder": "Path pin"]).write(to: f.namesURL)
    try f.annotation("pinned", #"title:"Annotation""#)
    try f.annotation("annotation", #"permission_preset:FAST title:"Gemini \"模型\" \\ GPT" last_user_view_time:{seconds:2}"#)
    try f.annotation("summary", #"title:"  ""#)
    try f.writeSteps("folder", [3], at: now.addingTimeInterval(-30))
    let tasks = await f.tasks()
    #expect(tasks.mapValues(\.title) == [
        "pinned": "置顶", "annotation": #"Gemini "模型" \ GPT"#, "summary": "Summary",
        "folder": "test folder", "dubious": "Antigravity", "bare": "Antigravity"
    ])
    #expect(tasks["folder"]?.workspace == "/tmp/test folder")
    #expect(tasks["folder"]?.lastActivityAt == now.addingTimeInterval(-30))
    #expect(tasks["bare"]?.lastActivityAt == .distantPast)
    let modified = try #require(tasks["summary"]?.lastActivityAt)
    #expect(abs(modified.timeIntervalSince1970 - 1_796_957_121.212644) < 0.001)
}

@Test func antigravityReadsWALWithoutTouchingSourceAndKeepsLastGoodFiles() async throws {
    let f = try DesktopFixture()
    defer { f.remove() }
    try f.writeHub(getpid())
    let row = SummaryRow(id: "waiting", status: running)
    let steps = f.database(row.id)
    try f.walSnapshot(at: f.summary, schema: summarySchema, insert: row.insert)
    try f.walSnapshot(at: steps, schema: stepSchema, insert: "INSERT INTO steps VALUES (0, 0, 9)")
    let sources = [f.summary, steps].flatMap { [$0, sidecar($0, "-wal")] }
    let originals = try sources.map { try Data(contentsOf: $0) }

    #expect(await f.tasks()["waiting"]?.status == .waitingReview)
    #expect(await f.tasks()["waiting"]?.status == .waitingReview)
    for url in [f.summary, steps] {
        #expect(!FileManager.default.fileExists(atPath: sidecar(url, "-shm").path))
    }
    #expect(try sources.map { try Data(contentsOf: $0) } == originals)

    for url in [f.summary, steps] {
        try FileManager.default.removeItem(at: sidecar(url, "-wal"))
        try Data("not SQLite".utf8).write(to: url)
    }
    #expect(await f.tasks()["waiting"]?.status == .waitingReview)

    try FileManager.default.removeItem(at: f.summary)
    try FileManager.default.removeItem(at: steps)
    try f.writeSummaries(row)
    try f.writeSteps(row.id, [3])
    #expect(await f.tasks()["waiting"]?.status == .running)
}

/// The real desktop databases at rest: WAL mode, fully checkpointed, no -wal
/// and no -shm. The system SQLite refuses a READ-ONLY open of such a file
/// (SQLITE_CANTOPEN) — the v1.36 draft read zero rows from real data this way.
@Test func antigravityReadsCheckpointedWALDatabasesAtRest() async throws {
    let f = try DesktopFixture()
    defer { f.remove() }
    try f.writeHub(getpid())
    let row = SummaryRow(id: "at-rest", title: "At rest", status: running)
    for (url, schema, insert) in [(f.summary, summarySchema, row.insert),
                                  (f.database(row.id), stepSchema, "INSERT INTO steps VALUES (0, 0, 9)")] {
        try withDatabase(url) { db in
            try sql(db, "PRAGMA journal_mode=WAL")
            try sql(db, schema)
            try sql(db, insert)
            try sql(db, "PRAGMA wal_checkpoint(TRUNCATE)")
        }
        // Everything is in the main file now. Apple's SQLite may keep empty
        // sidecars after close; drop them to match the real files at rest.
        for suffix in ["-wal", "-shm"] {
            try? FileManager.default.removeItem(at: sidecar(url, suffix))
        }
    }
    let originals = try [f.summary, f.database(row.id)].map { try Data(contentsOf: $0) }

    let task = await f.tasks()["at-rest"]
    #expect(task?.title == "At rest")
    #expect(task?.status == .waitingReview)
    for url in [f.summary, f.database(row.id)] {
        for suffix in ["-wal", "-shm"] {
            #expect(!FileManager.default.fileExists(atPath: sidecar(url, suffix).path))
        }
    }
    #expect(try [f.summary, f.database(row.id)].map { try Data(contentsOf: $0) } == originals)
}

@Test func antigravityCollectorIgnoresCLIIDEAndHookRecords() async throws {
    let f = try DesktopFixture()
    defer { f.remove() }
    try f.writeSummaries(.init(id: "desktop"))
    for sibling in ["antigravity-cli", "antigravity-ide"] {
        let dir = f.root.deletingLastPathComponent().appendingPathComponent(sibling)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        try withDatabase(dir.appendingPathComponent(f.summary.lastPathComponent)) { db in
            try sql(db, summarySchema)
            try sql(db, SummaryRow(id: sibling).insert)
        }
    }
    let hooks = f.home.appendingPathComponent("hooks")
    try FileManager.default.createDirectory(at: hooks, withIntermediateDirectories: false)
    let hook = """
        {"key":"antigravity-hook","source":"antigravity","status":"running","title":"Hook",
         "cwd":"/tmp","updatedAt":"2026-12-11T02:59:59Z"}
        """
    try hook.write(to: hooks.appendingPathComponent("antigravity-hook.json"), atomically: true, encoding: .utf8)
    let collector = SessionEventCollector(dir: hooks, grokDaemonDir: f.home.appendingPathComponent("no-grok"),
                                          antigravityDir: AntigravitySessions.desktopRoot(home: f.home))
    #expect(await collector.collect(now: now).map(\.id) == ["antigravity-desktop"])

    // A symlink named like the desktop directory must not expose CLI data.
    try FileManager.default.removeItem(at: f.root)
    try FileManager.default.createSymbolicLink(
        at: f.root, withDestinationURL: f.root.deletingLastPathComponent().appendingPathComponent("antigravity-cli")
    )
    #expect(await collector.collect(now: now).isEmpty)
}

@Test @MainActor func antigravityAvailabilityAndDismissMenu() throws {
    let f = try DesktopFixture()
    defer { f.remove() }
    let app = f.home.appendingPathComponent("Antigravity.app")
    let absentRoot = f.home.appendingPathComponent("absent")
    #expect(AntigravitySessions.isAvailable(root: f.root, app: app))
    #expect(!AntigravitySessions.isAvailable(root: absentRoot, app: app))
    try FileManager.default.createDirectory(at: app, withIntermediateDirectories: false)
    #expect(AntigravitySessions.isAvailable(root: absentRoot, app: app))
    let row = AgentTask(id: "antigravity-approval", source: .antigravity, title: "Approval", workspace: nil,
                        status: .waitingReview, lastActivityAt: now, summary: "", evidence: f.summary.path)
    #expect(!DesktopWidgetView.offersDismiss(row))
}

private let weeklyOnly = "Gemini Models\tWeekly Limit Remaining\t83%\t"

@Test func antigravityUsageCommandRunsOnlyAFixtureExecutable() throws {
    let f = try DesktopFixture()
    defer { f.remove() }
    let bin = f.home.appendingPathComponent(".local/bin")
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    let stub = bin.appendingPathComponent("agy")
    func writeStub(_ script: String) throws {
        try ("#!/bin/sh\n" + script).write(to: stub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stub.path)
    }
    try writeStub("""
        [ "$#" = '1' ] && [ "$1" = 'usage' ] && [ "$AGY_CLI_DISABLE_AUTO_UPDATE" = '1' ] || exit 1
        [ -d .gemini/antigravity ] || exit 2
        if read -r input; then exit 3; fi
        printf 'ignored stderr\\n' >&2
        printf '%s\\n' '\(weeklyOnly)'
        """)
    let result = AntigravityUsageReader.runUsageCommand(home: f.home, timeout: 3)
    guard case let .exited(status, output) = result else {
        Issue.record("Fixture usage command did not complete")
        return
    }
    #expect(status == 0)
    #expect(output == weeklyOnly + "\n")

    try writeStub("exec /bin/sleep 30\n")
    guard case .timedOut = AntigravityUsageReader.runUsageCommand(home: f.home, timeout: 0.1) else {
        Issue.record("Fixture usage command did not time out")
        return
    }
}

@Test func antigravityUsageParsesRecognizedWindowsAndBallFallback() throws {
    let lines = [
        "Gemini Models\tWeekly Limit Remaining\t83%\t2026-12-17T03:08:34Z",
        "Gemini Models\tFive Hour Limit Remaining\t95.25%\t2026-12-11T06:27:23.125Z",
        "Claude and GPT models\tWeekly Limit Remaining\t96%\t2026-12-17T05:49:46Z",
        "Claude and GPT models\tFive Hour Limit Remaining\t100%\t",
        "Gemini Models\tMonthly Limit Remaining\t60%\t",
        "Gemini Models\tFive Hour Limit Remaining\tNaN%\t",
        "Gemini Models\tFive Hour Limit Remaining\t-10%\t",
        "Gemini Models\tFive Hour Limit Remaining\t100.1%\t",
        "Gemini Models\tFive Hour Limit Remaining\t99%\tbad date",
        "Unknown model\tFive Hour Limit Remaining\t8%\t", "stray noise"
    ]
    let usage = try #require(AntigravityUsage.parse(lines.joined(separator: "\r\n"), now: now))
    #expect(usage.gemini.weekly?.remainingPercent == 83)
    #expect(usage.ballWindow?.usedPercent == 4.75)
    #expect(usage.ballWindow?.resetsAt?.timeIntervalSince(now) == 12_443.125)
    #expect(usage.claudeGPT.weekly?.remainingPercent == 96)
    #expect(usage.claudeGPT.fiveHour?.remainingPercent == 100)
    #expect(usage.claudeGPT.fiveHour?.resetsAt == nil)
    #expect(usage.readAt == now)
    #expect(AntigravityUsage.parse(weeklyOnly, now: now)?.ballWindow?.remainingPercent == 83)
    let claudeOnly = try #require(AntigravityUsage.parse(lines[3], now: now))
    #expect(claudeOnly.ballWindow == nil)
    #expect(AntigravityUsage.parse("", now: now) == nil)
    #expect(AntigravityUsage.parse(lines.dropFirst(4).joined(separator: "\n"), now: now) == nil)
}

@Test @MainActor func antigravityUsagePollingRetainsSnapshotOnTimeoutFailureAndEmptyOutput() async throws {
    let results = OSAllocatedUnfairLock<[AntigravityUsageReader.CommandResult]>(initialState: [
        .exited(status: 0, output: weeklyOnly),
        .timedOut,
        .exited(status: 1, output: "Gemini Models\tWeekly Limit Remaining\t10%\t"),
        .exited(status: 0, output: ""),
        .exited(status: 0, output: "Gemini Models\tWeekly Limit Remaining\t6%\t")
    ])
    let reader = AntigravityUsageReader { results.withLock { $0.removeFirst() } }
    let store = BoardStore(collectors: [], antigravityUsageReader: reader)
    await store.refreshAntigravityUsageIfDue(now: now)
    let good = try #require(store.antigravityUsage)
    #expect(good.ballWindow?.remainingPercent == 83)

    await store.refreshAntigravityUsageIfDue(now: now.addingTimeInterval(59), force: true)
    await store.refreshAntigravityUsageIfDue(now: now.addingTimeInterval(299))
    #expect(results.withLock { $0.count } == 4)
    await store.refreshAntigravityUsageIfDue(now: now.addingTimeInterval(300))
    #expect(store.antigravityUsage == good)
    await store.refreshAntigravityUsageIfDue(now: now.addingTimeInterval(360), force: true)
    #expect(store.antigravityUsage == good)
    await store.refreshAntigravityUsageIfDue(now: now.addingTimeInterval(420), force: true)
    #expect(store.antigravityUsage == good)

    await store.refreshAntigravityUsageIfDue(now: now.addingTimeInterval(720))
    #expect(store.antigravityUsage?.ballWindow?.remainingPercent == 6)
    #expect(store.antigravityUsage?.readAt == now.addingTimeInterval(720))
    #expect(results.withLock { $0.isEmpty })
}

@Test @MainActor func antigravityUsagePollingNeverOverlaps() async {
    let release = DispatchSemaphore(value: 0)
    let calls = OSAllocatedUnfairLock(initialState: 0)
    let (started, notify) = AsyncStream<Void>.makeStream()
    let reader = AntigravityUsageReader {
        let first = calls.withLock {
            $0 += 1
            return $0 == 1
        }
        if first {
            notify.yield(())
            _ = release.wait(timeout: .now() + 5)
        }
        return .exited(status: 0, output: weeklyOnly)
    }
    let store = BoardStore(collectors: [], antigravityUsageReader: reader)
    let first = Task { await store.refreshAntigravityUsageIfDue(now: now) }
    var starts = started.makeAsyncIterator()
    _ = await starts.next()
    await store.refreshAntigravityUsageIfDue(now: now.addingTimeInterval(300), force: true)
    #expect(calls.withLock { $0 } == 1)
    release.signal()
    await first.value
    notify.finish()
    #expect(store.antigravityUsage != nil)
}
