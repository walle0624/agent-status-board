import Foundation
import Testing
@testable import AgentStatusBoard

private func task(_ id: String, _ source: AgentSource, _ status: AgentTaskStatus, at t: TimeInterval) -> AgentTask {
    AgentTask(
        id: id, source: source, title: id, workspace: "/Users/walle/Game",
        status: status, lastActivityAt: Date(timeIntervalSince1970: t),
        summary: "", evidence: "test"
    )
}

@Test func onlyRunningIsRunning() {
    let s = AgentSnapshot(tasks: [task("a", .codex, .running, at: 100)], refreshedAt: Date())
    #expect(s.overallStatus == .running)
    #expect(s.count(for: .running) == 1)
}

@Test func attentionWinsOverRunning() {
    // A session that needs the user is the most urgent → red, even while other work runs.
    let s = AgentSnapshot(tasks: [
        task("a", .codex, .waitingReview, at: 100),
        task("b", .claudeCode, .running, at: 120)
    ], refreshedAt: Date())
    #expect(s.overallStatus == .needsAttention)
    #expect(s.attentionCount == 1)
    #expect(s.liveCount() == 2)
}

@Test func thinkingState() {
    let s = AgentSnapshot(tasks: [task("a", .claudeCode, .thinking, at: 100)], refreshedAt: Date())
    #expect(s.overallStatus == .thinking)
}

@Test func doneAndEmpty() {
    let done = AgentSnapshot(tasks: [task("a", .claudeCode, .done, at: 300)], refreshedAt: Date())
    #expect(done.overallStatus == .done)
    #expect(AgentSnapshot(tasks: [], refreshedAt: Date()).overallStatus == .idle)
}

@Test func perSourceAggregate() {
    let s = AgentSnapshot(tasks: [
        task("a", .codex, .running, at: 100),
        task("b", .claudeCode, .waitingReview, at: 120)
    ], refreshedAt: Date())
    #expect(s.overallStatus(for: .codex) == .running)
    #expect(s.overallStatus(for: .claudeCode) == .needsAttention)
}

/// Writes a names.json with the given map to a temp file and returns a
/// SessionNames reading it.
private func sessionNames(_ map: [String: String]) throws -> SessionNames {
    let url = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("asb-names-\(UUID().uuidString).json")
    try JSONEncoder().encode(map).write(to: url)
    return SessionNames(url: url)
}

@Test func sessionIdPinWinsOverCwd() throws {
    // ~/LinkView hosts several CC sessions; a session-id key must name exactly
    // one of them and beat any folder-wide cwd mapping. This is the regression
    // the user kept hitting ("代码管理"/"会议纪要" shown as the verbose ai-title).
    let names = try sessionNames([
        "/Users/walle/LinkView": "folder-wide",
        "cb2a74a7-221a-46dc-ba57-2bd27c2733d5": "代码管理"
    ])
    #expect(names.name(forSessionId: "cb2a74a7-221a-46dc-ba57-2bd27c2733d5") == "代码管理")
    // A different session in the same folder still gets the cwd name, not the pin.
    #expect(names.name(forSessionId: "00000000-0000-0000-0000-000000000000") == nil)
    #expect(names.name(forCwd: "/Users/walle/LinkView") == "folder-wide")
}

@Test func pathAndIdKeysAreRoutedSeparately() throws {
    let names = try sessionNames([
        "~/Obsidian": "folder",
        "90625db1-5c6e-4fb8-9eb3-21e13cd5d102": "会议纪要"
    ])
    // A session-id key never matches as a path...
    #expect(names.name(forCwd: "90625db1-5c6e-4fb8-9eb3-21e13cd5d102") == nil)
    // ...and a path key never matches as a session id.
    #expect(names.name(forSessionId: "/Users/walle/Obsidian") == nil)
    // Tilde paths expand and match by prefix.
    #expect(names.name(forCwd: "/Users/walle/Obsidian/notes") == "folder")
    #expect(names.name(forSessionId: "90625db1-5c6e-4fb8-9eb3-21e13cd5d102") == "会议纪要")
}

@Test func emptyNameAndMissingFileIgnored() throws {
    let names = try sessionNames(["abc": "", "/x": "  keep  "])
    #expect(names.name(forSessionId: "abc") == nil)          // empty value dropped
    #expect(names.name(forCwd: "/x") == "  keep  ")
    // A missing file is fine — no overrides, never crashes.
    let none = SessionNames(url: URL(fileURLWithPath: "/no/such/names.json"))
    #expect(none.name(forSessionId: "abc") == nil)
    #expect(none.name(forCwd: "/Users/walle/Game") == nil)
}

@Test func goalModeIdleSessionBecomesDone() {
    let now = Date(timeIntervalSince1970: 10_000)
    let old = Date(timeIntervalSince1970: 10_000 - 600)    // 10 min ago
    let fresh = Date(timeIntervalSince1970: 10_000 - 10)   // 10 s ago
    func refine(_ s: AgentTaskStatus, pending: Date? = nil, idle: Date? = nil) -> AgentTaskStatus {
        SessionEventCollector.refinedStatus(s, pendingSince: pending, idleSince: idle, now: now,
                                            pendingApprovalAfter: 90, idleAfter: 60)
    }
    // Goal/auto mode froze the hook record at "running"; the transcript shows a
    // finished turn idle 10 min → it's actually done (the user-reported bug).
    #expect(refine(.running, idle: old) == .done)
    // A turn that only just finished (<idleAfter) stays running — avoids flicker
    // between the assistant's text entry and a following tool-use, or a brief
    // pause between goal-mode steps.
    #expect(refine(.running, idle: fresh) == .running)
    // A tool-use pending past pendingApprovalAfter → waiting on you, and that
    // wins over idle (a pending call is not a finished turn).
    #expect(refine(.running, pending: old) == .waitingReview)
    #expect(refine(.running, pending: old, idle: old) == .waitingReview)
    // Mid-work (nothing pending, last turn not a completed answer) stays running.
    #expect(refine(.running) == .running)
    // Non-running statuses are never second-guessed.
    #expect(refine(.done, idle: old) == .done)
    #expect(refine(.waitingReview, idle: old) == .waitingReview)
    #expect(refine(.thinking, idle: old) == .thinking)
}

@Test func hidesBackgroundCodexSessions() {
    // Hidden: scheduled automation runs AND sub-agents spawned by the main planner.
    #expect(SessionEventCollector.isHiddenThreadMeta(#"{"payload":{"cwd":"/x","thread_source":"automation","model_provider":"openai"}}"#))
    #expect(SessionEventCollector.isHiddenThreadMeta(#""thread_source": "automation""#))   // pretty-printed spacing
    #expect(SessionEventCollector.isHiddenThreadMeta(#"{"thread_source":"subagent","parent_thread_id":"019f498c","agent_nickname":"Pascal"}"#))
    // Hidden: a headless `codex exec` run (e.g. Claude Code driving the codex
    // CLI) — thread_source is "user" but the originator gives it away.
    #expect(SessionEventCollector.isHiddenThreadMeta(#"{"originator":"codex_exec","source":"exec","thread_source":"user"}"#))
    // Shown: the user's main interactive session (Codex Desktop), and older
    // rollouts with no / unknown fields (fail-open, so we never hide real work).
    #expect(!SessionEventCollector.isHiddenThreadMeta(#"{"originator":"Codex Desktop","source":"vscode","thread_source":"user"}"#))
    #expect(!SessionEventCollector.isHiddenThreadMeta(#"{"thread_source":"user"}"#))
    #expect(!SessionEventCollector.isHiddenThreadMeta(#"{"thread_source":"vscode"}"#))
    #expect(!SessionEventCollector.isHiddenThreadMeta("{}"))
    // Those words appearing in free text (e.g. base_instructions) must not trigger it.
    #expect(!SessionEventCollector.isHiddenThreadMeta(#"{"base_instructions":{"text":"spawn a subagent for automation"},"thread_source":"user"}"#))
}

@Test func hidesHeadlessLaunchdClaudeSessions() {
    // A `claude -p` run started by a launchd timer inherits launchd's working
    // directory ("/"), so it lands on the board as a meaningless "CC 会话".
    // Hidden on purpose — same philosophy as the Codex automation hiding.
    #expect(SessionEventCollector.ccIsHidden(cwd: "/"))
    // Everything else is shown: the rule is deliberately narrow so a real
    // session is never hidden by mistake (fail-open).
    #expect(!SessionEventCollector.ccIsHidden(cwd: "/Users/walle/Game"))
    #expect(!SessionEventCollector.ccIsHidden(cwd: ""))      // older/partial hook write
    #expect(!SessionEventCollector.ccIsHidden(cwd: "/tmp"))
}

@Test func rowAgeLabelFormat() {
    // Fixed clock + fixed zone so the calendar branches are deterministic
    // regardless of the machine's timezone: "now" is 2026-06-23 09:00 local.
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
    func at(_ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        cal.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour, minute: minute))!
    }
    let now = at(6, 23, 9)
    func age(_ date: Date) -> String { DesktopWidgetView.relativeAge(date, now: now, calendar: cal) }

    // Under a day: 刚刚 → whole minutes → hours+minutes.
    #expect(age(now) == "刚刚")
    #expect(age(now.addingTimeInterval(30)) == "刚刚")        // clock skew → never negative
    #expect(age(now.addingTimeInterval(-59)) == "刚刚")
    #expect(age(now.addingTimeInterval(-60)) == "1m")
    #expect(age(now.addingTimeInterval(-3_599)) == "59m")
    #expect(age(now.addingTimeInterval(-3_600)) == "1h0m")
    #expect(age(now.addingTimeInterval(-5_040)) == "1h24m")
    #expect(age(now.addingTimeInterval(-86_399)) == "23h59m") // last moment before the switch

    // Yesterday, but still under 24h → stays relative (the <24h rule wins).
    #expect(age(at(6, 22, 23)) == "10h0m")
    // A day or more old → calendar wording instead of a huge hour count.
    #expect(age(at(6, 22, 8)) == "昨天")                       // 25h ago, calendar-yesterday
    #expect(age(at(6, 21, 10)) == "6-21")
    #expect(age(at(5, 3, 14)) == "5-3")                       // no zero padding
    #expect(age(at(1, 9, 12)) == "1-9")                       // months back, same year
}

@Test func headerDigestWording() {
    func text(_ a: Int, _ r: Int) -> String {
        DesktopWidgetView.digestRuns(attention: a, running: r).map(\.text).joined()
    }
    func tones(_ a: Int, _ r: Int) -> [DesktopWidgetView.DigestTone] {
        DesktopWidgetView.digestRuns(attention: a, running: r).map(\.tone)
    }
    // Needs-you wins the headline, and carries the running count alongside it.
    #expect(text(2, 3) == "2 待处理 · 3 运行中")
    #expect(tones(2, 3) == [.attention, .plain, .plain, .running, .plain])
    // Nothing running → no dangling "· 0 运行中".
    #expect(text(1, 0) == "1 待处理")
    #expect(tones(1, 0) == [.attention, .plain])
    // Work in flight, nothing blocked.
    #expect(text(0, 4) == "4 个任务执行中")
    #expect(tones(0, 4) == [.running, .plain])
    // Fully settled.
    #expect(text(0, 0) == "一切就绪")
    #expect(tones(0, 0) == [.calm])
}

/// 右击「忽略，标为完成」：把 hook 写的 session 记录改成 done，其余字段一字不动。
@Test func dismissRewritesOnlyStatusAndTimestamp() throws {
    let dir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("asb-dismiss-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    // A record shaped exactly like record.sh writes (whole-second timestamp),
    // plus the `summary` classify.py adds and an unknown key a future hook might.
    let file = dir.appendingPathComponent("claudeCode-abc.json")
    let before = """
    {"key":"claudeCode-abc","source":"claudeCode","status":"waitingReview",\
    "title":"AI 工具指示灯","cwd":"/Users/walle/Game","model":"","lastTool":"Bash",\
    "summary":"收尾时给了几条建议","updatedAt":"2026-08-01T04:00:00Z","futureField":42}
    """
    try before.write(to: file, atomically: true, encoding: .utf8)

    let now = Date(timeIntervalSince1970: 1_787_000_000)
    #expect(SessionDismiss.dismiss(recordPath: file.path, now: now, sessionsDir: dir))

    let after = try #require(
        try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
    )
    #expect(after["status"] as? String == "done")                     // the one flip
    #expect(after["key"] as? String == "claudeCode-abc")              // …everything else intact
    #expect(after["source"] as? String == "claudeCode")
    #expect(after["title"] as? String == "AI 工具指示灯")
    #expect(after["cwd"] as? String == "/Users/walle/Game")           // not slash-escaped
    #expect(after["model"] as? String == "")
    #expect(after["lastTool"] as? String == "Bash")
    #expect(after["summary"] as? String == "收尾时给了几条建议")
    #expect(after["futureField"] as? Int == 42)                       // unknown key survives

    // updatedAt is now, and still parses with the collector's own strategy.
    let stamp = try #require(after["updatedAt"] as? String)
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601WithFractionalSeconds
    let parsed = try decoder.decode(
        [String: Date].self, from: Data(#"{"at":"\#(stamp)"}"#.utf8)
    )["at"]
    #expect(parsed.map { abs($0.timeIntervalSince(now)) < 0.01 } == true)
    #expect(parsed! > ISO8601DateFormatter().date(from: "2026-08-01T04:00:00Z")!)
}

@Test func dismissFailsQuietlyOnBadPaths() throws {
    let dir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("asb-dismiss-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    #expect(!SessionDismiss.dismiss(recordPath: "", sessionsDir: dir))         // no evidence path
    #expect(!SessionDismiss.dismiss(recordPath: dir.appendingPathComponent("nope.json").path, sessionsDir: dir))
    #expect(!SessionDismiss.dismiss(recordPath: dir.path, sessionsDir: dir))   // a directory

    // Unparseable content is left exactly as it was rather than clobbered.
    let junk = dir.appendingPathComponent("junk.json")
    try "not json at all".write(to: junk, atomically: true, encoding: .utf8)
    #expect(!SessionDismiss.dismiss(recordPath: junk.path, sessionsDir: dir))
    #expect(try String(contentsOf: junk, encoding: .utf8) == "not json at all")
    // …and no temp file is left behind next to it.
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == 1)
}

@Test func updateVersionCompare() {
    #expect(UpdateChecker.isNewer("1.12", than: "1.11"))
    #expect(UpdateChecker.isNewer("1.11", than: "1.2"))   // numeric, not lexical
    #expect(UpdateChecker.isNewer("2.0", than: "1.99"))
    #expect(!UpdateChecker.isNewer("1.11", than: "1.11"))
    #expect(!UpdateChecker.isNewer("1.10", than: "1.11"))
}
