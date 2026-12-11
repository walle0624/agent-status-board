import Foundation
import Testing
@testable import AgentStatusBoard

// Grok Build: desktop sessions read from ~/.grok/agent-host-daemon/sessions and
// the weekly quota read from Grok Bot's cache / the grok CLI log. Every fixture
// lives in a fresh temp directory — nothing here touches the user's real files.

// MARK: fixtures

private func makeTempDir(_ tag: String) throws -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("asb-\(tag)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func ms(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }

private func iso(_ s: String) -> Date {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f.date(from: s)!
}

private func near(_ a: Date?, _ b: Date) -> Bool {
    guard let a else { return false }
    return abs(a.timeIntervalSince(b)) < 0.002
}

/// A meta.json shaped like Grok Build's (schemaVersion 1).
private func meta(_ id: String?, title: String? = "Untitled", workspaces: [String]? = ["/tmp/asb-grok/shop"],
                  updated: Date?, archived: Bool = false) -> [String: Any] {
    var m: [String: Any] = ["schemaVersion": 1, "origin": "host-native", "createdAtMs": 1, "isArchived": archived]
    if let id { m["sessionId"] = id }
    if let title { m["title"] = title }
    if let workspaces { m["workspacePaths"] = workspaces }
    if let updated { m["updatedAtMs"] = ms(updated) }
    return m
}

/// Writes `<root>/<dir>/meta.json` and returns its URL.
@discardableResult
private func writeMeta(_ root: URL, _ dir: String, _ fields: [String: Any]) throws -> URL {
    let folder = root.appendingPathComponent(dir)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appendingPathComponent("meta.json")
    try JSONSerialization.data(withJSONObject: fields).write(to: url)
    return url
}

private let noNames = SessionNames(url: URL(fileURLWithPath: "/no/such/names.json"))

/// Grok tasks keyed by session id, using the collector's real default constants.
private func grokTasks(_ root: URL, now: Date, names: SessionNames = noNames) -> [String: AgentTask] {
    let c = SessionEventCollector()
    let tasks = SessionEventCollector.grokDesktopTasks(
        in: root, now: now, names: names, idleAfter: c.idleAfter,
        staleAfter: c.staleAfter, keepCompletedAfter: c.keepCompletedAfter
    )
    return Dictionary(uniqueKeysWithValues: tasks.map { ($0.sessionId ?? $0.id, $0) })
}

// MARK: sessions (M1)

@Test func grokIsItsOwnSource() {
    #expect(AgentSource(rawValue: "grok") == .grok)
    #expect(AgentSource.grok.displayName == "Grok")
    func task(_ id: String, _ source: AgentSource, _ status: AgentTaskStatus) -> AgentTask {
        AgentTask(id: id, source: source, title: id, workspace: nil, status: status,
                  lastActivityAt: Date(), summary: "", evidence: "test")
    }
    let s = AgentSnapshot(tasks: [task("g1", .grok, .running), task("g2", .grok, .done),
                                  task("c1", .codex, .running)], refreshedAt: Date())
    #expect(s.toolSummary(for: .grok).count == 1)          // the menu-bar badge counts active only
    #expect(s.toolSummary(for: .grok).priority == .running)
    #expect(s.toolSummary(for: .codex).count == 1)         // other tools unaffected
}

@Test func grokDesktopSessionsBecomeTasks() throws {
    let root = try makeTempDir("grok-sessions")
    defer { try? FileManager.default.removeItem(at: root) }
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    let runMeta = try writeMeta(root, "run", meta("run", title: "Fix login", updated: now.addingTimeInterval(-10)))
    try writeMeta(root, "done", meta("done", title: "Identity inquiry", updated: now.addingTimeInterval(-600)))
    // Exactly idleAfter (60s) since the last update → no longer running.
    try writeMeta(root, "edge", meta("edge", title: "Edge", updated: now.addingTimeInterval(-60)))
    // No sessionId in meta.json → the folder name stands in.
    try writeMeta(root, "fallback-id", meta(nil, title: "No id", updated: now.addingTimeInterval(-120)))

    // Skipped: archived (even if fresh), past keepCompletedAfter (14 days), no
    // updatedAtMs, unparseable JSON, a field of the wrong type, a folder with no
    // meta.json, and a stray file at the root.
    try writeMeta(root, "archived", meta("archived", updated: now.addingTimeInterval(-5), archived: true))
    try writeMeta(root, "ancient", meta("ancient", updated: now.addingTimeInterval(-15 * 86_400)))
    try writeMeta(root, "no-time", meta("no-time", updated: nil))
    let bad = root.appendingPathComponent("bad")
    try FileManager.default.createDirectory(at: bad, withIntermediateDirectories: true)
    try "{not json".write(to: bad.appendingPathComponent("meta.json"), atomically: true, encoding: .utf8)
    try writeMeta(root, "typed", ["sessionId": "typed", "updatedAtMs": ms(now), "isArchived": "no"])
    try FileManager.default.createDirectory(at: root.appendingPathComponent("empty"), withIntermediateDirectories: true)
    try "x".write(to: root.appendingPathComponent("stray.txt"), atomically: true, encoding: .utf8)

    let tasks = grokTasks(root, now: now)
    #expect(Set(tasks.keys) == ["run", "done", "edge", "fallback-id"])

    let run = try #require(tasks["run"])
    #expect(run.id == "grok-run")
    #expect(run.source == .grok)
    #expect(run.status == .running)
    #expect(run.title == "Fix login")
    #expect(run.workspace == "/tmp/asb-grok/shop")
    #expect(URL(fileURLWithPath: run.evidence).resolvingSymlinksInPath() == runMeta.resolvingSymlinksInPath())
    #expect(near(run.lastActivityAt, now.addingTimeInterval(-10)))
    #expect(run.summary == "正在执行中")

    #expect(tasks["done"]?.status == .done)
    #expect(tasks["done"]?.summary == "本轮已完成，结果可查看")
    #expect(tasks["edge"]?.status == .done)
    #expect(tasks["fallback-id"]?.id == "grok-fallback-id")
    // Never red: a Grok session is only ever running or done.
    #expect(tasks.values.allSatisfy { $0.status == .running || $0.status == .done })
}

/// Launching Grok Build (or a DB checkpoint) touches session.sqlite / -wal of
/// every session. That must not make an old session look like it's running, nor
/// reset its age column — only meta.json's updatedAtMs counts.
@Test func grokFreshDatabaseFilesDoNotMakeASessionRun() throws {
    let root = try makeTempDir("grok-wal")
    defer { try? FileManager.default.removeItem(at: root) }
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let updated = now.addingTimeInterval(-3_600)
    try writeMeta(root, "s", meta("s", title: "Identity inquiry", updated: updated))
    for name in ["session.sqlite", "session.sqlite-wal", "session.sqlite-shm"] {
        let file = root.appendingPathComponent("s/\(name)")
        try Data().write(to: file)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-1)], ofItemAtPath: file.path)
    }
    let task = try #require(grokTasks(root, now: now)["s"])
    #expect(task.status == .done)
    #expect(near(task.lastActivityAt, updated))
}

@Test func grokTitleFallbacks() throws {
    let root = try makeTempDir("grok-titles")
    let namesDir = try makeTempDir("grok-names")
    defer {
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.removeItem(at: namesDir)
    }
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let at = now.addingTimeInterval(-600)

    try writeMeta(root, "pinned", meta("pinned", title: "Real title", workspaces: ["/tmp/asb-grok/ws"], updated: at))
    try writeMeta(root, "titled", meta("titled", title: "  Identity inquiry ", workspaces: ["/tmp/asb-grok/ws"], updated: at))
    try writeMeta(root, "untitled", meta("untitled", title: "", workspaces: ["/tmp/asb-grok/shop", "/tmp/other"], updated: at))
    try writeMeta(root, "blank-root", meta("blank-root", title: "   ", workspaces: ["/"], updated: at))
    try writeMeta(root, "bare", meta("bare", title: nil, workspaces: nil, updated: at))
    try writeMeta(root, "no-ws", meta("no-ws", title: nil, workspaces: [], updated: at))
    let nullTitle = root.appendingPathComponent("null-title")
    try FileManager.default.createDirectory(at: nullTitle, withIntermediateDirectories: true)
    try #"{"sessionId":"null-title","title":null,"workspacePaths":["/tmp/asb-grok/zoo"],"updatedAtMs":\#(ms(at)),"isArchived":false}"#
        .write(to: nullTitle.appendingPathComponent("meta.json"), atomically: true, encoding: .utf8)

    // A session-id pin wins over Grok's own title. A path pin does NOT apply to
    // Grok (its order is id pin → title → folder → "Grok 会话").
    let namesURL = namesDir.appendingPathComponent("names.json")
    try JSONEncoder().encode(["pinned": "我的置顶名", "/tmp/asb-grok/ws": "folder pin"]).write(to: namesURL)
    let tasks = grokTasks(root, now: now, names: SessionNames(url: namesURL))

    #expect(tasks["pinned"]?.title == "我的置顶名")
    #expect(tasks["titled"]?.title == "Identity inquiry")
    #expect(tasks["untitled"]?.title == "shop")                 // workspacePaths[0]'s folder
    #expect(tasks["untitled"]?.workspace == "/tmp/asb-grok/shop")
    #expect(tasks["null-title"]?.title == "zoo")
    #expect(tasks["blank-root"]?.title == "Grok 会话")           // "/" is not a folder name
    #expect(tasks["bare"]?.title == "Grok 会话")
    #expect(tasks["bare"]?.workspace == nil)
    #expect(tasks["no-ws"]?.title == "Grok 会话")
}

/// End to end through collect(): Grok rows appear even when there are no hook
/// records at all (the hook pass bails out early on a missing directory). No
/// daemon.log here, so the updatedAtMs fallback decides.
@Test func collectorAddsGrokSessionsWithoutHookRecords() async throws {
    let root = try makeTempDir("grok-collect")
    defer { try? FileManager.default.removeItem(at: root) }
    let now = Date()
    let id = UUID().uuidString
    try writeMeta(root.appendingPathComponent("sessions"), id,
                  meta(id, title: "Live one", updated: now.addingTimeInterval(-5)))
    let collector = SessionEventCollector(dir: root.appendingPathComponent("no-hook-records"),
                                          grokDaemonDir: root,
                                          antigravityDir: root.appendingPathComponent("no-antigravity"))
    let tasks = await collector.collect(now: now)
    #expect(tasks.map(\.id) == ["grok-\(id)"])
    #expect(tasks.first?.status == .running)
    #expect(tasks.first?.source == .grok)
}

// MARK: weekly usage (M3)

/// RFC 4648 base32, lowercase, unpadded — how Grok Bot names its files.
private func base32(_ s: String) -> String {
    let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567")
    var out = ""
    var buffer: UInt32 = 0
    var bits = 0
    for byte in s.utf8 {
        buffer = (buffer << 8) | UInt32(byte)
        bits += 8
        while bits >= 5 {
            bits -= 5
            out.append(alphabet[Int((buffer >> UInt32(bits)) & 31)])
        }
        buffer &= (1 << UInt32(bits)) - 1
    }
    if bits > 0 { out.append(alphabet[Int((buffer << UInt32(5 - bits)) & 31)]) }
    return out
}

private let weeklyKey = "sand.client.slice.account.google-oauth2%7Cuser_TEST.weekly-usage.cache"

/// A Grok Bot weekly-usage cache blob (schemaVersion 3).
private func botCache(percent: Double, reset: Date, readAt: Date, plan: String = "Super") throws -> Data {
    let usage: [String: Any] = ["percentUsed": percent, "nextResetMs": ms(reset), "isSandTrial": false,
                                "hasNonZeroIncludedLimit": true, "wouldRefuseSend": false,
                                "grokPlanLabel": "Grok Bot Plan", "unifiedPlanName": plan]
    let value: [String: Any] = ["kind": "present", "selectedTeamId": NSNull(),
                                "reading": ["usage": usage, "readAtMs": ms(readAt)],
                                "expiresAtMs": ms(readAt) + 86_400_000]
    return try JSONSerialization.data(withJSONObject: ["schemaVersion": 3, "value": value])
}

private func writeBotCache(_ dir: URL, _ data: Data, key: String = weeklyKey) throws {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try data.write(to: dir.appendingPathComponent(base32(key) + ".blob"))
}

/// A `billing: fetched credits config` line as the grok CLI logs it.
/// `percent: nil` reproduces the CLI omitting the field at 0% usage;
/// `tier: nil` a line without `subscriptionTier`.
private func billingLine(_ ts: String, percent: Double?, end: String = "2026-12-14T06:55:42.046+00:00",
                         tier: String? = "SuperGrok Plus") throws -> String {
    var config: [String: Any] = [
        "currentPeriod": ["type": "USAGE_PERIOD_TYPE_WEEKLY", "start": "2026-12-07T06:55:42.046+00:00", "end": end],
        "prepaidBalance": ["val": 0], "historyLen": 0,
        "billingPeriodStart": "2026-12-07T06:55:42.046+00:00", "billingPeriodEnd": end
    ]
    if let percent { config["creditUsagePercent"] = percent }
    var ctx: [String: Any] = ["config": config, "onDemandEnabled": NSNull()]
    if let tier { ctx["subscriptionTier"] = tier }
    let line: [String: Any] = ["ts": ts, "src": "shell", "pid": 1, "ver": "1.0.104", "lvl": "info",
                               "msg": "billing: fetched credits config", "ctx": ctx]
    return String(decoding: try JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]), as: UTF8.self)
}

private func plainLine(_ ts: String, _ msg: String) -> String {
    #"{"ts":"\#(ts)","src":"shell","lvl":"info","msg":"\#(msg)","ctx":{}}"#
}

private func writeLog(_ url: URL, _ lines: [String], trailingNewline: Bool = true) throws {
    try (lines.joined(separator: "\n") + (trailingNewline ? "\n" : "")).write(to: url, atomically: true, encoding: .utf8)
}

@Test func grokBotFileNamesDecodeToKeys() {
    // A real file name from Grok Bot's sand-client-persistence directory.
    let real = "onqw4zbomnwgszlooqxhg3djmnss45ljfvwgc6lpov2a"
    #expect(UsageCollector.grokBotKey(fromFileName: real + ".blob") == "sand.client.slice.ui-layout")
    #expect(UsageCollector.grokBotKey(fromFileName: real) == "sand.client.slice.ui-layout")
    #expect(UsageCollector.grokBotKey(fromFileName: real.uppercased() + ".blob") == "sand.client.slice.ui-layout")
    #expect(UsageCollector.grokBotKey(fromFileName: ".migrated-from-local-storage") == nil)
    #expect(UsageCollector.grokBotKey(fromFileName: "") == nil)
    #expect(base32("sand.client.slice.ui-layout") == real)      // the fixture encoder agrees
    #expect(UsageCollector.grokBotKey(fromFileName: base32(weeklyKey) + ".blob") == weeklyKey)
}

@Test func grokBotCacheIsReadByDecodedKey() throws {
    let dir = try makeTempDir("grok-bot")
    defer { try? FileManager.default.removeItem(at: dir) }
    let readAt = Date(timeIntervalSince1970: 1_796_660_085.336)     // 2026-12-07T16:14:45.336Z
    let reset = Date(timeIntervalSince1970: 1_797_231_342.046)      // 2026-12-14T06:55:42.046Z
    try writeBotCache(dir, try botCache(percent: 0.31561358994987315, reset: reset, readAt: readAt))
    // Decoys: a different key holding usage-shaped JSON (newer, so it would win
    // if keys weren't checked), and a file whose name isn't base32 at all.
    try writeBotCache(dir, try botCache(percent: 55, reset: reset, readAt: readAt.addingTimeInterval(999)),
                      key: "sand.client.slice.account.google-oauth2%7Cuser_TEST.usage.section-offer")
    try "{}".write(to: dir.appendingPathComponent(".migrated-from-local-storage"), atomically: true, encoding: .utf8)

    let u = try #require(UsageCollector.grokBotCacheReading(in: dir))
    #expect(u.usedPercent == 0.31561358994987315)
    #expect(u.plan == "Super")
    #expect(near(u.readAt, readAt))
    #expect(near(u.resetsAt, reset))

    // A corrupt cache is a parse failure (nil), not 0% usage.
    try writeBotCache(dir, Data("{\"schemaVersion\":3,\"value\":{\"kind\":\"present\"".utf8))
    #expect(UsageCollector.grokBotCacheReading(in: dir) == nil)
    #expect(UsageCollector.grokBotCacheReading(in: dir.appendingPathComponent("missing")) == nil)
}

@Test func grokLogUsesTheLastBillingLine() throws {
    let dir = try makeTempDir("grok-log")
    defer { try? FileManager.default.removeItem(at: dir) }
    let log = dir.appendingPathComponent("unified.jsonl")
    try writeLog(log, [
        plainLine("2026-12-04T08:36:20.000Z", "shell started"),
        try billingLine("2026-12-04T08:36:20.544Z", percent: 7, end: "2026-12-07T06:55:42.046+00:00"),
        plainLine("2026-12-07T16:26:40.000Z", "session resumed"),
        try billingLine("2026-12-07T16:26:42.549Z", percent: 1),
        // The message text inside ctx of another entry is not a billing line.
        #"{"ts":"2026-12-07T16:27:00.000Z","msg":"debug","ctx":{"echo":"billing: fetched credits config"}}"#,
        plainLine("2026-12-07T16:28:00.000Z", "shell exited"),
    ])

    let u = try #require(UsageCollector.grokLogReading(at: log))
    #expect(u.usedPercent == 1)
    #expect(u.plan == "SuperGrok Plus")
    #expect(near(u.readAt, iso("2026-12-07T16:26:42.549Z")))
    #expect(near(u.resetsAt, iso("2026-12-14T06:55:42.046Z")))

    // Read backwards in tiny chunks (lines straddle every chunk edge): same answer.
    let tiny = UsageCollector.lastLine(in: log, containing: UsageCollector.grokBillingMessage,
                                       chunkSize: 7, parse: UsageCollector.parseGrokBillingLine)
    #expect(tiny == u)
    // The scan is bounded: too small a budget to reach the line finds nothing.
    let capped = UsageCollector.lastLine(in: log, containing: UsageCollector.grokBillingMessage,
                                         chunkSize: 16, maxBytes: 32, parse: UsageCollector.parseGrokBillingLine)
    #expect(capped == nil)
    #expect(UsageCollector.grokLogReading(at: dir.appendingPathComponent("missing.jsonl")) == nil)
}

@Test func grokLogWithoutTheUsageFieldMeansZeroUsed() throws {
    let dir = try makeTempDir("grok-log0")
    defer { try? FileManager.default.removeItem(at: dir) }
    let log = dir.appendingPathComponent("unified.jsonl")
    // The CLI omits creditUsagePercent when usage is 0 (seen 2026-12-07 07:09Z).
    try writeLog(log, [try billingLine("2026-12-07T07:09:38.940Z", percent: nil)])
    let u = try #require(UsageCollector.grokLogReading(at: log))
    #expect(u.usedPercent == 0)
    #expect(near(u.resetsAt, iso("2026-12-14T06:55:42.046Z")))
}

@Test func grokLogSkipsAHalfWrittenLastLine() throws {
    let dir = try makeTempDir("grok-log-partial")
    defer { try? FileManager.default.removeItem(at: dir) }
    let log = dir.appendingPathComponent("unified.jsonl")
    let newer = try billingLine("2026-12-07T16:26:42.549Z", percent: 1)
    // The newest billing line is still being written (cut right after its msg,
    // so it matches the search but isn't valid JSON): fall back to the one before.
    let cut = try #require(newer.range(of: UsageCollector.grokBillingMessage)).upperBound
    try writeLog(log, [try billingLine("2026-12-07T16:25:03.935Z", percent: 2),
                       String(newer[..<cut])], trailingNewline: false)
    let u = try #require(UsageCollector.grokLogReading(at: log))
    #expect(u.usedPercent == 2)
    #expect(near(u.readAt, iso("2026-12-07T16:25:03.935Z")))
}

/// Fixture pair for the "which reading" rules: a Grok Bot cache dir and a CLI
/// log under one temp dir, evaluated at 2026-12-08 00:00Z (before the 12-14 reset).
private struct UsagePair {
    let dir: URL
    let botDir: URL
    let logURL: URL
    let reset = iso("2026-12-14T06:55:42.046Z")
    let earlier = iso("2026-12-07T16:14:45.336Z")     // Grok Bot's read
    let later = "2026-12-07T16:26:42.549Z"             // the CLI's log line
    init(_ tag: String) throws {
        dir = try makeTempDir(tag)
        botDir = dir.appendingPathComponent("bot")
        logURL = dir.appendingPathComponent("unified.jsonl")
    }
    func usage() -> GrokUsage? {
        UsageCollector.grokUsage(botCacheDir: botDir, logURL: logURL, now: iso("2026-12-08T00:00:00.000Z"))
    }
    func setBot(_ percent: Double, readAt: Date? = nil, reset: Date? = nil) throws {
        try writeBotCache(botDir, try botCache(percent: percent, reset: reset ?? self.reset, readAt: readAt ?? earlier))
    }
    func setLog(_ percent: Double?, ts: String? = nil, tier: String? = "SuperGrok Plus") throws {
        try writeLog(logURL, [try billingLine(ts ?? later, percent: percent, tier: tier)])
    }
}

@Test func grokUsageKeepsGrokBotPrecisionWhenTheLogAgrees() throws {
    let p = try UsagePair("grok-agree")
    defer { try? FileManager.default.removeItem(at: p.dir) }

    // The real 12-08 data: Grok Bot read 0.3156%; the CLI logged 1% later in the
    // same week. ceil(0.3156) == 1 → the log only rounded Grok Bot's figure up:
    // keep the precise 0.3156%, dated by the newer log reading.
    try p.setBot(0.31561358994987315)
    try p.setLog(1)
    let u = try #require(p.usage())
    #expect(u.usedPercent == 0.31561358994987315)
    #expect(near(u.readAt, iso(p.later)))
    #expect(near(u.resetsAt, p.reset))
    #expect(u.plan == "SuperGrok Plus")

    // The log omits the field (0%) and Grok Bot also says 0 → agree → Grok Bot's 0.
    try p.setBot(0)
    try p.setLog(nil)
    #expect(p.usage()?.usedPercent == 0)
    #expect(near(p.usage()?.readAt, iso(p.later)))
}

@Test func grokUsageTakesTheNewerReadingWhenTheyDisagree() throws {
    let p = try UsagePair("grok-disagree")
    defer { try? FileManager.default.removeItem(at: p.dir) }

    // Grok Bot's 0.3% is stale: the newer log says 37% → 37.
    try p.setBot(0.3)
    try p.setLog(37)
    #expect(p.usage()?.usedPercent == 37)
    #expect(near(p.usage()?.readAt, iso(p.later)))

    // The newer log says 0% (field omitted) but Grok Bot had 0.3%: ceil(0.3) = 1
    // ≠ 0 → not the same figure → the newer log's 0, not Grok Bot's 0.3.
    try p.setLog(nil)
    #expect(p.usage()?.usedPercent == 0)

    // Agreeing numbers but different weeks (resets 7 days apart) → the newer log.
    try p.setBot(0.3, readAt: iso("2026-12-06T10:00:00.000Z"), reset: iso("2026-12-07T06:55:42.046Z"))
    try p.setLog(1)
    #expect(p.usage()?.usedPercent == 1)
    #expect(near(p.usage()?.resetsAt, p.reset))
}

@Test func grokUsageFallsBackBetweenSources() throws {
    let p = try UsagePair("grok-fallback")
    defer { try? FileManager.default.removeItem(at: p.dir) }

    // Grok Bot newer than the log → Grok Bot, whatever the log says.
    try p.setBot(0.5, readAt: iso("2026-12-07T16:30:00.000Z"))
    try p.setLog(37)
    #expect(p.usage()?.usedPercent == 0.5)
    // Same instant → Grok Bot's precise value.
    try p.setBot(0.75, readAt: iso(p.later))
    #expect(p.usage()?.usedPercent == 0.75)

    // Grok Bot cache unparseable → the log; then no log either → no data (nil, not 0%).
    try writeBotCache(p.botDir, Data("garbage".utf8))
    #expect(p.usage()?.usedPercent == 37)
    try FileManager.default.removeItem(at: p.logURL)
    #expect(p.usage() == nil)

    // Only Grok Bot → Grok Bot.
    try p.setBot(0.31561358994987315)
    #expect(p.usage()?.usedPercent == 0.31561358994987315)
    #expect(near(p.usage()?.resetsAt, p.reset))
}

@Test func grokPlanIsTheLogTierWhicheverSourceWins() throws {
    let p = try UsagePair("grok-plan")
    defer { try? FileManager.default.removeItem(at: p.dir) }

    // Grok Bot supplies the number (it's newer), the label is still the log's full tier name.
    try p.setBot(0.5, readAt: iso("2026-12-07T16:30:00.000Z"))
    try p.setLog(1)
    #expect(p.usage()?.usedPercent == 0.5)
    #expect(p.usage()?.plan == "SuperGrok Plus")
    // The log has no tier → Grok Bot's plan name.
    try p.setLog(1, tier: nil)
    #expect(p.usage()?.plan == "Super")
    // Only the log → its tier; only Grok Bot → its plan name.
    try p.setLog(1)
    try FileManager.default.removeItem(at: p.botDir)
    #expect(p.usage()?.plan == "SuperGrok Plus")
    try p.setBot(0.5)
    try FileManager.default.removeItem(at: p.logURL)
    #expect(p.usage()?.plan == "Super")
}

@Test func grokUsageAfterTheResetIsANewPeriod() throws {
    let dir = try makeTempDir("grok-reset")
    defer { try? FileManager.default.removeItem(at: dir) }
    let botDir = dir.appendingPathComponent("bot")
    let log = dir.appendingPathComponent("unified.jsonl")      // absent
    let reset = iso("2026-12-14T06:55:42.046Z")
    let readAt = iso("2026-12-10T09:00:00.000Z")
    try writeBotCache(botDir, try botCache(percent: 37, reset: reset, readAt: readAt))

    let before = try #require(UsageCollector.grokUsage(botCacheDir: botDir, logURL: log,
                                                       now: reset.addingTimeInterval(-1)))
    #expect(before.usedPercent == 37)
    #expect(near(before.resetsAt, reset))

    // The reading's week is over: a fresh week has started, nothing used yet,
    // next reset unknown. Plan and reading time are kept (the UI ages the reading).
    let after = try #require(UsageCollector.grokUsage(botCacheDir: botDir, logURL: log,
                                                      now: reset.addingTimeInterval(1)))
    #expect(after.usedPercent == 0)
    #expect(after.resetsAt == nil)
    #expect(after.plan == "Super")
    #expect(near(after.readAt, readAt))

    // Same rule for a log-only reading.
    try FileManager.default.removeItem(at: botDir)
    try writeLog(log, [try billingLine("2026-12-10T09:00:00.000Z", percent: 40)])
    let logAfter = try #require(UsageCollector.grokUsage(botCacheDir: botDir, logURL: log,
                                                         now: reset.addingTimeInterval(60)))
    #expect(logAfter.usedPercent == 0)
    #expect(logAfter.resetsAt == nil)
}

// MARK: daemon.log turn state, subagents, dismiss guard (round 2)

/// A fake ~/.grok/agent-host-daemon in a temp dir: sessions/<id>/meta.json,
/// projects/…/agent-transcripts/<parent>/subagents/<child>.jsonl, daemon.log.
private struct FakeDaemon {
    let root: URL
    init(_ tag: String) throws { root = try makeTempDir(tag) }

    func session(_ id: String, title: String? = "A session", updated: Date) throws {
        try writeMeta(root.appendingPathComponent("sessions"), id,
                      meta(id, title: title, workspaces: ["/tmp/asb-grok/ws"], updated: updated))
    }
    func subagent(_ child: String, of parent: String) throws {
        let dir = root.appendingPathComponent("projects/Users-x/agent-transcripts/\(parent)/subagents")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data().write(to: dir.appendingPathComponent("\(child).jsonl"))
    }
    func daemonLog(_ lines: [String]) throws {
        try (lines.joined(separator: "\n") + "\n")
            .write(to: root.appendingPathComponent("daemon.log"), atomically: true, encoding: .utf8)
    }
    /// The Grok rows the collector builds from this directory, keyed by session id.
    func rows(at now: Date) -> [String: AgentTask] {
        let tasks = SessionEventCollector(grokDaemonDir: root).grokTasks(now: now, names: noNames)
        return Dictionary(uniqueKeysWithValues: tasks.map { ($0.sessionId ?? $0.id, $0) })
    }
}

// Line builders in the shapes daemon.log really uses (2026-12-08). Only lines
// built with `tick` / tool events carry a timestamp; the rest inherit it.
private func stamp(_ d: Date) -> String {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f.string(from: d)
}
private func tick(_ at: Date) -> String {
    "\(stamp(at)) INFO  requestContext.prewarm meta={workspaces: 1, cachedWorkspaces: 1, hasGlobalCache: true}"
}
private func turnStart(_ session: String, _ turn: String) -> String {
    #"@anysphere/agent-host:turn-routing: Selected Agent Host turn runtime {"module_version":"f2566e10579b","loop":"local_loop","runtime":"managed-local","disposition":"expected","reason":"eligible","conversationId":"\#(session)","generationUUID":"\#(turn)","actionCase":"userMessageAction","modelId":"grok-4.7"}"#
}
private func step(_ turn: String, _ n: Int) -> String {
    "[agent-harness] gen f2566e10579b (0ec0251c0c40 from 08b6af4f4fe5): RunInference invocation=\(turn)-\(n)-aw0h"
}
private func toolStart(_ at: Date, _ name: String, _ id: String) -> String {
    #"\#(stamp(at)) INFO  nal.tool_call.start meta={module_version: "f2566e10579b", loop: "local_loop", action: "userMessageAction", modelName: "grok-4.7", harnessToolName: "\#(name)", toolCallId: "\#(id)", isDynamicToolCall: false}"#
}
private func toolEnd(_ at: Date, _ name: String, _ id: String, failed: Bool = false) -> String {
    #"\#(stamp(at)) \#(failed ? "ERROR" : "INFO ") nal.tool_call.\#(failed ? "failure" : "success") meta={module_version: "f2566e10579b", loop: "local_loop", harnessToolName: "\#(name)", argsChars: 120, toolCallId: "\#(id)", durationMs: 31}"#
}
private func gate(_ id: String, allowed: Bool) -> String {
    #"local-exec:shell-stream: Shell stream: approval gate \#(allowed ? "allowed command" : "reached") {"module_version":"f2566e10579b","loop":"local_loop","toolCallId":"\#(id)"}"#
}
private func classifier(_ at: Date, _ id: String, _ decision: String) -> String {
    #"\#(stamp(at)) INFO  smart_mode.classifier_call meta={module_version: "f2566e10579b", toolName: "WEB_FETCH", toolId: "\#(id)", decision: "\#(decision)", latencyMs: 1185}"#
}
private func turnEnd(_ session: String, _ turn: String) -> String {
    #"agent-host:storage: Turn terminal blob reads {"component":"storage","sessionId":"\#(session)","turnId":"\#(turn)","source":"host_sqlite","count":7,"hits":7,"misses":0,"errors":0}"#
}

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
private let turnA = "11111111-aaaa-4aaa-8aaa-111111111111"
private let turnB = "22222222-bbbb-4bbb-8bbb-222222222222"
/// Real tool-call ids contain a literal backslash + n.
private func callId(_ n: Int) -> String { "call-0000000\(n)-1224-4c69-99e4-aac0092a3c2e-1\\nfc_4b7a6da8_\(n)" }

@Test func grokOpenTurnRunsAndAnEndedTurnIsDoneAtItsEnd() throws {
    let d = try FakeDaemon("grok-turns")
    defer { try? FileManager.default.removeItem(at: d.root) }
    // meta.json last touched an hour earlier: the old 60 s rule would say done.
    try d.session("s1", title: "Identity inquiry", updated: t0.addingTimeInterval(-3_600))
    var lines = [tick(t0), turnStart("s1", turnA), step(turnA, 0),
                 toolStart(t0.addingTimeInterval(1), "Read", callId(1)),
                 toolEnd(t0.addingTimeInterval(2), "Read", callId(1))]
    try d.daemonLog(lines)
    let running = try #require(d.rows(at: t0.addingTimeInterval(120))["s1"])
    #expect(running.status == .running)
    #expect(near(running.lastActivityAt, t0.addingTimeInterval(2)))      // last log event, not meta.json

    // The turn ends (no timestamp on that line: it takes the previous line's).
    lines += [tick(t0.addingTimeInterval(200)), turnEnd("s1", turnA)]
    try d.daemonLog(lines)
    let done = try #require(d.rows(at: t0.addingTimeInterval(400))["s1"])
    #expect(done.status == .done)
    #expect(near(done.lastActivityAt, t0.addingTimeInterval(200)))        // the turn's end
    #expect(done.title == "Identity inquiry")
}

@Test func grokShellAtTheApprovalGateIsRedAnAllowedLongCommandRuns() throws {
    let d = try FakeDaemon("grok-shell")
    defer { try? FileManager.default.removeItem(at: d.root) }
    try d.session("s1", updated: t0)
    let head = [tick(t0), turnStart("s1", turnA), step(turnA, 0),
                toolStart(t0.addingTimeInterval(1), "Shell", callId(1))]
    // Gate reached, not allowed: red once it has waited 3 s.
    try d.daemonLog(head + [gate(callId(1), allowed: false)])
    #expect(d.rows(at: t0.addingTimeInterval(3))["s1"]?.status == .running)        // 2 s at the gate
    let waiting = try #require(d.rows(at: t0.addingTimeInterval(5))["s1"])
    #expect(waiting.status == .waitingReview)
    #expect(waiting.note == "等待批准")
    // Allowed (milliseconds later when auto-approved) and still going = a long command.
    try d.daemonLog(head + [gate(callId(1), allowed: false), gate(callId(1), allowed: true)])
    #expect(d.rows(at: t0.addingTimeInterval(600))["s1"]?.status == .running)
}

@Test func grokOtherToolsGoRedAfter30sUnlessTaskOrClassifierAllowed() throws {
    let d = try FakeDaemon("grok-tools")
    defer { try? FileManager.default.removeItem(at: d.root) }
    try d.session("s1", updated: t0)
    let head = [tick(t0), turnStart("s1", turnA), step(turnA, 0)]

    // A web search with no end: its approval prompt leaves no line, only time tells.
    try d.daemonLog(head + [toolStart(t0.addingTimeInterval(1), "WebSearch", callId(1))])
    #expect(d.rows(at: t0.addingTimeInterval(11))["s1"]?.status == .running)        // 10 s
    #expect(d.rows(at: t0.addingTimeInterval(32))["s1"]?.status == .waitingReview)  // 31 s
    #expect(d.rows(at: t0.addingTimeInterval(32))["s1"]?.note == "等待批准")

    // Task = a subagent at work, however long.
    try d.daemonLog(head + [toolStart(t0.addingTimeInterval(1), "Task", callId(2))])
    #expect(d.rows(at: t0.addingTimeInterval(600))["s1"]?.status == .running)

    // Classifier allowed it: approved and just slow (a WebFetch once took 136 s).
    try d.daemonLog(head + [toolStart(t0.addingTimeInterval(1), "WebFetch", callId(3)),
                            classifier(t0.addingTimeInterval(2), callId(3), "allow")])
    #expect(d.rows(at: t0.addingTimeInterval(61))["s1"]?.status == .running)        // 60 s

    // Classifier blocked it: a failure line follows → ended, not waiting.
    try d.daemonLog(head + [toolStart(t0.addingTimeInterval(1), "WebFetch", callId(4)),
                            classifier(t0.addingTimeInterval(2), callId(4), "block"),
                            toolEnd(t0.addingTimeInterval(2), "WebFetch", callId(4), failed: true)])
    #expect(d.rows(at: t0.addingTimeInterval(61))["s1"]?.status == .running)        // turn still open
}

@Test func grokSubagentIsHiddenAndItsApprovalWaitTurnsTheParentRed() throws {
    let d = try FakeDaemon("grok-subagent")
    defer { try? FileManager.default.removeItem(at: d.root) }
    try d.session("parent", title: "Identity inquiry", updated: t0)
    try d.session("child", title: nil, updated: t0)                 // untitled → would show as "ws"
    try d.subagent("child", of: "parent")
    let lines = [tick(t0), turnStart("parent", turnA), step(turnA, 0),
                 toolStart(t0.addingTimeInterval(1), "Task", callId(1)),
                 tick(t0.addingTimeInterval(2)), turnStart("child", turnB), step(turnB, 0),
                 toolStart(t0.addingTimeInterval(3), "WebSearch", callId(2))]
    try d.daemonLog(lines)

    let rows = d.rows(at: t0.addingTimeInterval(60))
    #expect(Set(rows.keys) == ["parent"])                            // the subagent has no row of its own
    #expect(rows["parent"]?.status == .waitingReview)                // its approval wait shows on the parent
    #expect(rows["parent"]?.note == "等待批准")
    #expect(d.rows(at: t0.addingTimeInterval(20))["parent"]?.status == .running)   // 17 s: still working

    // No transcript link (unreadable / missing) → nothing hidden (fail-open).
    try FileManager.default.removeItem(at: d.root.appendingPathComponent("projects"))
    let open = d.rows(at: t0.addingTimeInterval(60))
    #expect(Set(open.keys) == ["parent", "child"])
    #expect(open["parent"]?.status == .running)                      // only the Task is open there
    #expect(open["child"]?.status == .waitingReview)
}

@Test func grokToolCallIdsWithALiteralBackslashN() {
    let id = callId(7)
    #expect(id.contains("\\n"))                                      // backslash + n, two characters
    #expect(!id.contains("\n"))
    let log = GrokDaemonLog.parse([tick(t0), turnStart("s1", turnA), step(turnA, 0),
                                   toolStart(t0.addingTimeInterval(1), "Shell", id),
                                   gate(id, allowed: false), gate(id, allowed: true),
                                   toolEnd(t0.addingTimeInterval(9), "Shell", id)].joined(separator: "\n"))
    // JS-style (start / end) and JSON-style (gate) lines resolve to the same call.
    let call = log.calls[id]
    #expect(log.calls.count == 1)
    #expect(call?.name == "Shell")
    #expect(call?.turn == turnA)
    #expect(call?.gateReachedAt != nil)
    #expect(call?.gateAllowed == true)
    #expect(call?.ended == true)
    #expect(log.turns[turnA]?.session == "s1")
    #expect(near(log.turns[turnA]?.startedAt, t0))                    // inherited from the tick before it
}

@Test func grokWithoutLogInformationFallsBackToUpdatedAt() throws {
    let d = try FakeDaemon("grok-nolog")
    defer { try? FileManager.default.removeItem(at: d.root) }
    try d.session("fresh", updated: t0.addingTimeInterval(-10))
    try d.session("old", updated: t0.addingTimeInterval(-600))
    // No daemon.log at all → the old updatedAtMs rule, never an error.
    #expect(d.rows(at: t0)["fresh"]?.status == .running)
    #expect(d.rows(at: t0)["old"]?.status == .done)
    // A log that only knows other sessions → the same fallback for these two.
    try d.daemonLog([tick(t0), turnStart("someone-else", turnA), step(turnA, 0)])
    #expect(d.rows(at: t0)["fresh"]?.status == .running)
    #expect(d.rows(at: t0)["old"]?.status == .done)
}

@Test func grokOpenTurnOlderThan12HoursIsIgnored() throws {
    let d = try FakeDaemon("grok-stale")
    defer { try? FileManager.default.removeItem(at: d.root) }
    try d.session("s1", updated: t0)
    // A turn that never logged its end (e.g. the daemon restarted mid-turn).
    try d.daemonLog([tick(t0), turnStart("s1", turnA), step(turnA, 0)])
    #expect(d.rows(at: t0.addingTimeInterval(11 * 3_600))["s1"]?.status == .running)
    let later = try #require(d.rows(at: t0.addingTimeInterval(13 * 3_600))["s1"])
    #expect(later.status == .done)                                   // leftover ignored → updatedAtMs rule
    #expect(near(later.lastActivityAt, t0))
}

@Test func grokDaemonLogIsParsedAgainOnlyWhenItChanges() throws {
    let dir = try makeTempDir("grok-cache")
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("daemon.log")
    let pinned = Date(timeIntervalSince1970: 1_700_000_000)
    func write(_ session: String) throws {
        try ([tick(t0), turnStart(session, turnA)].joined(separator: "\n") + "\n")
            .write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: pinned], ofItemAtPath: url.path)
    }
    let cache = GrokDaemonLogCache()
    try write("aaaa")
    #expect(cache.log(at: url)?.turns[turnA]?.session == "aaaa")
    // Same size, same mtime → the cached parse is reused (the file isn't read again).
    try write("bbbb")
    #expect(cache.log(at: url)?.turns[turnA]?.session == "aaaa")
    // The mtime moves → parsed again.
    try FileManager.default.setAttributes([.modificationDate: pinned.addingTimeInterval(1)], ofItemAtPath: url.path)
    #expect(cache.log(at: url)?.turns[turnA]?.session == "bbbb")
    // Gone → nil (callers fall back), never a stale parse.
    try FileManager.default.removeItem(at: url)
    #expect(cache.log(at: url) == nil)
}

@Test func dismissOnlyRewritesRecordsInTheSessionsDirectory() throws {
    let root = try makeTempDir("asb-dismiss-guard")
    defer { try? FileManager.default.removeItem(at: root) }
    let sessions = root.appendingPathComponent("sessions")
    let elsewhere = root.appendingPathComponent("elsewhere")
    let grokMeta = root.appendingPathComponent(".grok/agent-host-daemon/sessions/b34e6e68")
    for dir in [sessions, elsewhere, grokMeta] {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    let record = #"{"key":"claudeCode-x","source":"claudeCode","status":"waitingReview","title":"t","cwd":"/x","updatedAt":"2026-08-01T04:00:00Z"}"#
    let outside = elsewhere.appendingPathComponent("claudeCode-x.json")
    let meta = grokMeta.appendingPathComponent("meta.json")
    try record.write(to: outside, atomically: true, encoding: .utf8)
    try #"{"sessionId":"b34e6e68","title":"Identity inquiry","updatedAtMs":1}"#.write(to: meta, atomically: true, encoding: .utf8)

    // Valid JSON, but not the board's own record → refused, untouched.
    #expect(!SessionDismiss.dismiss(recordPath: outside.path, sessionsDir: sessions))
    #expect(!SessionDismiss.dismiss(recordPath: meta.path, sessionsDir: sessions))
    #expect(!SessionDismiss.dismiss(recordPath: sessions.path + "/../elsewhere/claudeCode-x.json", sessionsDir: sessions))
    #expect(try String(contentsOf: outside, encoding: .utf8) == record)
    #expect(try String(contentsOf: meta, encoding: .utf8).contains("Identity inquiry"))
    // The same record inside the sessions directory is dismissed.
    let inside = sessions.appendingPathComponent("claudeCode-x.json")
    try record.write(to: inside, atomically: true, encoding: .utf8)
    #expect(SessionDismiss.dismiss(recordPath: inside.path, sessionsDir: sessions))
}

@Test func grokRowsNeverOfferTheDismissMenu() {
    func task(_ source: AgentSource, _ status: AgentTaskStatus) -> AgentTask {
        AgentTask(id: "x", source: source, title: "x", workspace: nil, status: status,
                  lastActivityAt: Date(), summary: "", evidence: "/somewhere/meta.json")
    }
    #expect(!DesktopWidgetView.offersDismiss(task(.grok, .waitingReview)))   // Grok's red is a fact
    #expect(DesktopWidgetView.offersDismiss(task(.claudeCode, .waitingReview)))
    #expect(DesktopWidgetView.offersDismiss(task(.codex, .waitingReview)))
    #expect(!DesktopWidgetView.offersDismiss(task(.claudeCode, .running)))   // only red rows
}

/// Real daemon lines (2026-12-07): the old process says it's exiting, the new
/// one that it has started (no timestamps on either).
private let daemonExit = "agent-host-daemon: the last client quit and nothing is running; exiting"
private let daemonStart = "agent-host-daemon entered at 337.6ms"

@Test func grokDaemonRestartClosesWhatWasStillOpen() throws {
    let d = try FakeDaemon("grok-restart")
    defer { try? FileManager.default.removeItem(at: d.root) }
    try d.session("s1", updated: t0.addingTimeInterval(-3_600))
    // A turn with an unanswered web search, then the daemon restarts.
    var lines = [tick(t0), turnStart("s1", turnA), step(turnA, 0),
                 toolStart(t0.addingTimeInterval(1), "WebSearch", callId(1)),
                 tick(t0.addingTimeInterval(5)), daemonExit, daemonStart]
    try d.daemonLog(lines)
    // 10 min later: not running (the turn is closed) and not red (the search is closed).
    let after = try #require(d.rows(at: t0.addingTimeInterval(600))["s1"])
    #expect(after.status == .done)
    #expect(near(after.lastActivityAt, t0.addingTimeInterval(5)))   // closed at the restart's inherited time

    // A new turn after the restart is judged as usual.
    lines += [tick(t0.addingTimeInterval(700)), turnStart("s1", turnB), step(turnB, 0)]
    try d.daemonLog(lines)
    #expect(d.rows(at: t0.addingTimeInterval(760))["s1"]?.status == .running)
}

@Test func grokDaemonRestartParsing() {
    // No timestamp anywhere before the restart → ended, without a time.
    let bare = GrokDaemonLog.parse([turnStart("s1", turnA), daemonStart].joined(separator: "\n"))
    #expect(bare.turns[turnA]?.ended == true)
    #expect(bare.turns[turnA]?.endedAt == nil)
    // Open calls close too, and the step pointer is cleared: a tool start after
    // the restart (without a new step line) can't attach to the dead turn.
    let log = GrokDaemonLog.parse([tick(t0), turnStart("s1", turnA), step(turnA, 0),
                                   toolStart(t0.addingTimeInterval(1), "Shell", callId(1)), daemonStart,
                                   toolStart(t0.addingTimeInterval(2), "WebSearch", callId(2))]
        .joined(separator: "\n"))
    #expect(log.calls[callId(1)]?.ended == true)
    #expect(log.calls[callId(2)] == nil)
    #expect(near(log.turns[turnA]?.endedAt, t0.addingTimeInterval(1)))   // last timestamp before the restart
}
