import Darwin
import Foundation
import Testing
@testable import AgentStatusBoard

// The 3-second refresh re-reads a file only when its stat stamp changed
// (FileStampCache). These pin the invalidation rules: a changed file is read
// again, an unchanged one is not, a deleted one disappears.

private func tempDir(_ label: String) throws -> URL {
    let dir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("asb-\(label)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

/// Replace a file the way the hooks do: write a temp file, then rename it over.
private func replace(_ url: URL, with text: String) throws {
    let tmp = url.appendingPathExtension("tmp")
    try Data(text.utf8).write(to: tmp)
    #expect(rename(tmp.path, url.path) == 0)
}

private func append(_ url: URL, _ text: String) throws {
    let h = try FileHandle(forWritingTo: url)
    try h.seekToEnd()
    try h.write(contentsOf: Data(text.utf8))
    try h.close()
}

private func lstatOf(_ path: String) -> stat {
    var st = stat()
    _ = lstat(path, &st)
    return st
}

private func readText(_ url: URL, count: inout Int) -> String? {
    count += 1
    return try? String(contentsOf: url, encoding: .utf8)
}

private func run(_ tool: String, _ args: [String]) throws -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: tool)
    p.arguments = args
    try p.run()
    p.waitUntilExit()
    return p.terminationStatus
}

@Test func stampCacheReloadsOnlyWhenTheFileChanges() throws {
    let dir = try tempDir("stamp")
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("a.json")
    try Data("one".utf8).write(to: file)

    let cache = FileStampCache<String>()
    var reads = 0
    #expect(cache.value(at: file.path) { readText(file, count: &reads) } == "one")
    #expect(reads == 1)

    // Unchanged → served from the cache, the file is not read again.
    #expect(cache.value(at: file.path) { readText(file, count: &reads) } == "one")
    #expect(cache.value(at: file.path) { readText(file, count: &reads) } == "one")
    #expect(reads == 1)
    #expect(cache.loadCount == 1)

    // Renamed over with same-length content (how record.sh writes) → re-read.
    try replace(file, with: "two")
    #expect(cache.value(at: file.path) { readText(file, count: &reads) } == "two")
    #expect(reads == 2)

    // Appended to (how activity.jsonl grows) → re-read.
    try append(file, "+")
    #expect(cache.value(at: file.path) { readText(file, count: &reads) } == "two+")
    #expect(reads == 3)

    // Same size, same inode, mtime restored to the nanosecond: only the
    // status-change time differs, and that alone triggers a re-read.
    let before = lstatOf(file.path)
    usleep(20_000)
    let h = try FileHandle(forWritingTo: file)
    try h.write(contentsOf: Data("TWO+".utf8))
    try h.close()
    var times = [timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)), before.st_mtimespec]
    #expect(utimensat(AT_FDCWD, file.path, &times, 0) == 0)
    let after = lstatOf(file.path)
    #expect(after.st_ino == before.st_ino && after.st_size == before.st_size)
    #expect(after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec
            && after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec)
    #expect(after.st_ctimespec.tv_sec != before.st_ctimespec.tv_sec
            || after.st_ctimespec.tv_nsec != before.st_ctimespec.tv_nsec)
    #expect(cache.value(at: file.path) { readText(file, count: &reads) } == "TWO+")
    #expect(reads == 4)
    #expect(cache.value(at: file.path) { readText(file, count: &reads) } == "TWO+")
    #expect(reads == 4)

    // Deleted → nil (the read fails), and the entry is forgotten.
    try FileManager.default.removeItem(at: file)
    #expect(cache.value(at: file.path) { readText(file, count: &reads) } == nil)
    #expect(cache.count == 0)
}

@Test func stampCacheDoesNotRememberFailedReads() throws {
    let dir = try tempDir("stamp-fail")
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("a.json")
    try Data("x".utf8).write(to: file)

    let cache = FileStampCache<String>()
    var loads = 0
    // A load that couldn't read the file (nil) is retried on the next pass…
    #expect(cache.value(at: file.path) { loads += 1; return nil } == nil)
    #expect(cache.value(at: file.path) { loads += 1; return nil } == nil)
    #expect(loads == 2)
    #expect(cache.count == 0)
    // …and a successful one is then kept.
    #expect(cache.value(at: file.path) { loads += 1; return "x" } == "x")
    #expect(cache.value(at: file.path) { loads += 1; return "x" } == "x")
    #expect(loads == 3)
}

@Test func stampCacheStillReadsAFileWhoseAttributesAreDenied() throws {
    // A file can be readable while stat(2) on it is refused (a `deny readattr`
    // ACL). Before caching it was shown; it must still be — read every pass.
    let dir = try tempDir("stamp-acl")
    defer {
        _ = try? run("/bin/chmod", ["-N", dir.appendingPathComponent("a.json").path])
        try? FileManager.default.removeItem(at: dir)
    }
    let file = dir.appendingPathComponent("a.json")
    try Data("visible".utf8).write(to: file)
    #expect(try run("/bin/chmod", ["+a", "\(NSUserName()) deny readattr", file.path]) == 0)
    #expect(StatStamp(path: file.path) == nil)

    let cache = FileStampCache<String>()
    var reads = 0
    #expect(cache.value(at: file.path) { readText(file, count: &reads) } == "visible")
    #expect(cache.value(at: file.path) { readText(file, count: &reads) } == "visible")
    #expect(reads == 2)                 // not cached: no stamp to vouch for it
    #expect(cache.count == 0)
}

@Test func stampCacheSeesASymlinkSwappedDuringARead() throws {
    let dir = try tempDir("stamp-link")
    defer { try? FileManager.default.removeItem(at: dir) }
    let a = dir.appendingPathComponent("a.json"), b = dir.appendingPathComponent("b.json")
    let link = dir.appendingPathComponent("link.json"), spare = dir.appendingPathComponent("spare.json")
    try Data("one".utf8).write(to: a)
    try Data("two".utf8).write(to: b)
    func pointLink(at target: URL) throws {          // ln -sfn, atomically
        let tmp = dir.appendingPathComponent("link.tmp")
        try FileManager.default.createSymbolicLink(at: tmp, withDestinationURL: target)
        #expect(rename(tmp.path, link.path) == 0)
    }
    try pointLink(at: a)

    let cache = FileStampCache<String>()
    var reads = 0
    // The stamp is taken while the link points at A; during the read it's
    // swapped to B, then pointed back at A. The raced read returns B's bytes…
    let raced = cache.value(at: link.path) {
        try? pointLink(at: b)
        let text = readText(link, count: &reads)
        try? pointLink(at: a)
        return text
    }
    #expect(raced == "two")
    // …but the link itself was replaced, so the next pass reads A again
    // instead of serving B's bytes under A's stamp.
    #expect(cache.value(at: link.path) { readText(link, count: &reads) } == "one")
    #expect(cache.value(at: link.path) { readText(link, count: &reads) } == "one")
    #expect(reads == 2)

    // Same with the very same link moved away and back during the read
    // (rename moves the link's status-change time). Replace the link first so
    // the next call is a miss and actually runs this racing load.
    try pointLink(at: a)
    let swappedBack = cache.value(at: link.path) {
        #expect(rename(link.path, spare.path) == 0)
        try? FileManager.default.createSymbolicLink(at: link, withDestinationURL: b)
        let text = readText(link, count: &reads)
        try? FileManager.default.removeItem(at: link)
        #expect(rename(spare.path, link.path) == 0)
        return text
    }
    #expect(swappedBack == "two")
    #expect(cache.value(at: link.path) { readText(link, count: &reads) } == "one")
}

@Test func stampCacheRetainDropsPathsNoLongerSeen() throws {
    let dir = try tempDir("stamp-retain")
    defer { try? FileManager.default.removeItem(at: dir) }
    let a = dir.appendingPathComponent("a.json"), b = dir.appendingPathComponent("b.json")
    try Data("a".utf8).write(to: a)
    try Data("b".utf8).write(to: b)

    let cache = FileStampCache<String>()
    var reads = 0
    _ = cache.value(at: a.path) { readText(a, count: &reads) }
    _ = cache.value(at: b.path) { readText(b, count: &reads) }
    #expect(cache.count == 2)
    cache.retain(only: [a.path])
    #expect(cache.count == 1)
    _ = cache.value(at: a.path) { readText(a, count: &reads) }   // still cached
    #expect(reads == 2)
    _ = cache.value(at: b.path) { readText(b, count: &reads) }   // forgotten → read again
    #expect(reads == 3)
}

@Test func stampCacheVariantIsPartOfTheKey() throws {
    let dir = try tempDir("stamp-variant")
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("log.jsonl")
    try Data("l".utf8).write(to: file)

    let cache = FileStampCache<Int>()
    var loads = 0
    #expect(cache.value(at: file.path, variant: 30) { loads += 1; return 30 } == 30)
    #expect(cache.value(at: file.path, variant: 30) { loads += 1; return 30 } == 30)
    #expect(cache.value(at: file.path, variant: 60) { loads += 1; return 60 } == 60)
    #expect(loads == 2)
}

// MARK: through the collector
//
// Assertions avoid row titles: those come from the runner's names.json (a
// cwd pin), which a test can't control. Status, note, time and row presence
// don't depend on it.

private let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)

private func stamp(_ offset: TimeInterval) -> String {
    ISO8601DateFormatter().string(from: fixedNow.addingTimeInterval(offset))
}

private func record(_ key: String, source: String, status: String, at offset: TimeInterval,
                    summary: String = "") -> String {
    """
    {"key":"\(key)","source":"\(source)","status":"\(status)","title":"t",
     "cwd":"/tmp/asb-cache-test","model":"","lastTool":"","summary":"\(summary)","updatedAt":"\(stamp(offset))"}
    """
}

private func collector(_ root: URL) -> SessionEventCollector {
    SessionEventCollector(
        dir: root.appendingPathComponent("sessions"),
        grokDaemonDir: root.appendingPathComponent("no-grok"),
        antigravityDir: AntigravitySessions.desktopRoot(home: root),
        claudeProjectsDir: root.appendingPathComponent("projects"),
        codexSessionsDir: root.appendingPathComponent("codex")
    )
}

private func rows(_ c: SessionEventCollector) async -> [String: AgentTask] {
    Dictionary(uniqueKeysWithValues: await c.collect(now: fixedNow).map { ($0.id, $0) })
}

@Test func collectorRereadsOnlyChangedRecordsAndDropsDeletedOnes() async throws {
    let root = try tempDir("collector-cache")
    defer { try? FileManager.default.removeItem(at: root) }
    let dir = root.appendingPathComponent("sessions")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let a = dir.appendingPathComponent("process-cache-a.json")
    let b = dir.appendingPathComponent("process-cache-b.json")
    let junk = dir.appendingPathComponent("process-cache-junk.json")
    // `process` records skip the CC / Codex liveness checks.
    try replace(a, with: record("process-cache-a", source: "process", status: "done", at: -120, summary: "first"))
    try replace(b, with: record("process-cache-b", source: "process", status: "waitingReview", at: -60))
    try replace(junk, with: "{ not a record")

    let c = collector(root)
    var tasks = await rows(c)
    #expect(Set(tasks.keys) == ["event-process-cache-a", "event-process-cache-b"])
    #expect(tasks["event-process-cache-a"]?.status == .done)
    #expect(tasks["event-process-cache-a"]?.note == "first")
    // evidence is the listed record path (the temp dir lists as /private/var/…)
    #expect(tasks["event-process-cache-b"].map { URL(fileURLWithPath: $0.evidence).resolvingSymlinksInPath() }
            == b.resolvingSymlinksInPath())
    #expect(c.recordLoadCount == 3)                  // a, b, and the junk file once

    // Nothing changed → nothing re-read (the junk file is remembered as junk too).
    let unchanged = await rows(c)
    #expect(unchanged == tasks)
    #expect(c.recordLoadCount == 3)

    // A hook rewrites `a` → only `a` is read again, and the board shows the new state.
    try replace(a, with: record("process-cache-a", source: "process", status: "waitingReview", at: -10, summary: "second"))
    tasks = await rows(c)
    #expect(c.recordLoadCount == 4)
    #expect(tasks["event-process-cache-a"]?.status == .waitingReview)
    #expect(tasks["event-process-cache-a"]?.note == "second")
    #expect(tasks["event-process-cache-a"]?.lastActivityAt == fixedNow.addingTimeInterval(-10))
    #expect(tasks["event-process-cache-b"] == unchanged["event-process-cache-b"])

    // A deleted record disappears from the board, without any re-reads.
    try FileManager.default.removeItem(at: b)
    tasks = await rows(c)
    #expect(Set(tasks.keys) == ["event-process-cache-a"])
    #expect(c.recordLoadCount == 4)

    // Fixing the junk file makes it show up — its stamp changed.
    try replace(junk, with: record("process-cache-junk", source: "process", status: "done", at: 0, summary: "fixed"))
    tasks = await rows(c)
    #expect(tasks["event-process-cache-junk"]?.note == "fixed")
    #expect(c.recordLoadCount == 5)
}

@Test func collectorRereadsTranscriptsAndRolloutsOnlyWhenTheyChange() async throws {
    let root = try tempDir("collector-live")
    defer { try? FileManager.default.removeItem(at: root) }
    let fm = FileManager.default
    let sessions = root.appendingPathComponent("sessions")
    let project = root.appendingPathComponent("projects/-tmp-asb-cache-test")
    let day = root.appendingPathComponent("codex/2026/12/11")
    for d in [sessions, project, day] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
    let ccId = UUID().uuidString.lowercased()
    let codexId = UUID().uuidString.lowercased()
    let ccRow = "event-claudeCode-\(ccId)", codexRow = "event-codex-\(codexId)"

    // CC: the hook says running, but the transcript's last turn is a finished
    // answer 120 s ago → done (idle), dated by the hook's later write.
    try replace(sessions.appendingPathComponent("claudeCode-\(ccId).json"),
                with: record("claudeCode-\(ccId)", source: "claudeCode", status: "running", at: -30))
    let transcript = project.appendingPathComponent("\(ccId).jsonl")
    try replace(transcript, with: """
        {"type":"user","timestamp":"\(stamp(-200))","message":{"role":"user","content":"go"}}
        {"type":"assistant","timestamp":"\(stamp(-120))","message":{"content":[{"type":"text","text":"done"}]}}

        """)
    // A second transcript keeps the live list non-empty once the first is deleted.
    try replace(project.appendingPathComponent("\(UUID().uuidString.lowercased()).jsonl"), with: "")
    // Codex: a finished interactive session → shown.
    try replace(sessions.appendingPathComponent("codex-\(codexId).json"),
                with: record("codex-\(codexId)", source: "codex", status: "done", at: -60))
    let rollout = day.appendingPathComponent("rollout-2026-12-11T00-00-00-\(codexId).jsonl")
    try replace(rollout, with: #"{"type":"session_meta","payload":{"originator":"Codex Desktop","thread_source":"user"}}"# + "\n")

    let c = collector(root)
    var tasks = await rows(c)
    #expect(tasks[ccRow]?.status == .done)
    #expect(tasks[ccRow]?.lastActivityAt == fixedNow.addingTimeInterval(-30))
    #expect(tasks[codexRow]?.status == .done)
    #expect(c.transcriptLoadCount == 1)
    #expect(c.rolloutLoadCount == 1)

    // Nothing changed → neither file is read again, same rows.
    #expect(await rows(c) == tasks)
    #expect(c.transcriptLoadCount == 1)
    #expect(c.rolloutLoadCount == 1)

    // A new prompt lands in the transcript → re-read: running, dated by it.
    try append(transcript, #"{"type":"user","timestamp":"\#(stamp(-5))","message":{"role":"user","content":"more"}}"# + "\n")
    tasks = await rows(c)
    #expect(tasks[ccRow]?.status == .running)
    #expect(tasks[ccRow]?.lastActivityAt == fixedNow.addingTimeInterval(-5))
    #expect(c.transcriptLoadCount == 2)
    #expect(c.rolloutLoadCount == 1)

    // The rollout turns out to be an automation run → re-read, row hidden.
    try replace(rollout, with: #"{"type":"session_meta","payload":{"originator":"Codex Desktop","thread_source":"automation"}}"# + "\n")
    tasks = await rows(c)
    #expect(tasks[codexRow] == nil)
    #expect(c.rolloutLoadCount == 2)

    // The transcript is deleted (session deleted in CC) → row gone, cache entry gone.
    try fm.removeItem(at: transcript)
    tasks = await rows(c)
    #expect(tasks[ccRow] == nil)
    #expect(c.cachedTranscriptCount == 0)
    #expect(c.transcriptLoadCount == 2)
}

@Test func collectorHidesClaudeSessionsStartedByAProgram() async throws {
    let root = try tempDir("collector-headless")
    defer { try? FileManager.default.removeItem(at: root) }
    let fm = FileManager.default
    let sessions = root.appendingPathComponent("sessions")
    let project = root.appendingPathComponent("projects/-tmp-asb-headless-test")
    for d in [sessions, project] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }

    let queue = #"{"type":"queue-operation","operation":"enqueue","content":"go"}"#
    func prompt(_ origin: String?, entrypoint: String = "claude-desktop", inherited: Bool = false) -> String {
        let field = origin.map { #","turnOrigin":"\#($0)""# } ?? ""
        let inh = inherited ? #","entrypointInherited":true"# : ""
        return #"{"type":"user","promptSource":"sdk"\#(field),"entrypoint":"\#(entrypoint)"\#(inh),"timestamp":"\#(stamp(-100))","message":{"role":"user","content":"go"}}"#
    }
    let scripted = prompt("sdk", inherited: true)   // `claude -p` from a desktop session's shell
    func parent(via: String) -> String {
        #"{"type":"derived-from","v":1,"sessions":[{"type":"claude_code_session","id":"p","via":"\#(via)"}]}"#
    }
    // A prompt bigger than one 64 KB read, queued before the user record.
    let bigQueue = #"{"type":"queue-operation","operation":"enqueue","content":""# + String(repeating: "x", count: 100_000) + #""}"#

    // Transcript heads, as Claude Code writes them (see ccHeadIsHeadless).
    let heads: [String: String] = [
        "desktop": [queue, prompt("human")].joined(separator: "\n"),
        "older": [queue, prompt(nil)].joined(separator: "\n"),
        "spawned": [parent(via: "launch"), queue, prompt("host_synthetic")].joined(separator: "\n"),
        // The desktop opens a linked / worktree session with an "sdk" first
        // prompt, but its own entrypoint — a real session, shown.
        "linked": [parent(via: "launch"), queue, prompt("sdk")].joined(separator: "\n"),
        "scripted": [queue, scripted].joined(separator: "\n"),
        "terminal": [queue, prompt("sdk", entrypoint: "sdk-cli")].joined(separator: "\n"),
        "bigPrompt": [bigQueue, scripted].joined(separator: "\n"),
        "subprocess": [parent(via: "subprocess"), queue].joined(separator: "\n"),   // decided before the prompt
        "starting": queue,                                                             // no prompt yet
    ]
    var ids: [String: String] = [:]
    for (name, head) in heads {
        let id = UUID().uuidString.lowercased()
        ids[name] = id
        try replace(sessions.appendingPathComponent("claudeCode-\(id).json"),
                    with: record("claudeCode-\(id)", source: "claudeCode", status: "done", at: -60))
        try replace(project.appendingPathComponent("\(id).jsonl"), with: head + "\n")
    }
    func shown(_ tasks: [String: AgentTask]) -> Set<String> {
        Set(ids.compactMap { name, id in tasks["event-claudeCode-\(id)"] == nil ? nil : name })
    }

    let real: Set<String> = ["desktop", "older", "spawned", "linked"]
    let c = collector(root)
    #expect(shown(await rows(c)) == real.union(["starting"]))
    #expect(c.launchLoadCount == 9)

    // Decided heads are cached; the undecided one is looked at again.
    #expect(shown(await rows(c)) == real.union(["starting"]))
    #expect(c.launchLoadCount == 10)

    // Its prompt is being written (no newline yet) → still undecided, shown.
    let starting = project.appendingPathComponent("\(ids["starting"]!).jsonl")
    try append(starting, scripted)
    #expect(shown(await rows(c)) == real.union(["starting"]))
    #expect(c.launchLoadCount == 11)

    // The line is complete → a scripted run, hidden from now on, without re-reads.
    try append(starting, "\n")
    #expect(shown(await rows(c)) == real)
    #expect(c.launchLoadCount == 12)
    #expect(shown(await rows(c)) == real)
    #expect(c.launchLoadCount == 12)
}

@Test func activityLogRereadsOnlyWhenTheFileChanges() throws {
    let dir = try tempDir("activity-cache")
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("activity.jsonl")
    func line(_ id: String, _ status: String, _ offset: TimeInterval) -> String {
        #"{"at":"\#(stamp(offset))","key":"process-\#(id)","source":"process","status":"\#(status)","title":"T","cwd":"/tmp/asb-cache-test"}"# + "\n"
    }
    let t = fixedNow.timeIntervalSince1970
    try Data((line("x", "running", -3) + "not json\n" + line("y", "done", -2)).utf8).write(to: file)

    let log = ActivityLog(url: file)
    let first = log.recent(limit: 30)
    #expect(first.map(\.sessionKey) == ["process-y", "process-x"])
    // Ids keep the line's position in the tail window, junk lines included.
    #expect(first.map(\.id) == ["\(t - 2)-2", "\(t - 3)-0"])
    #expect(log.loadCount == 1)

    #expect(log.recent(limit: 30) == first)          // unchanged → not read again
    #expect(log.loadCount == 1)

    // An append (how record.sh / classify.py log) is read on the next call.
    try append(file, line("x", "done", -1))
    let second = log.recent(limit: 30)
    #expect(log.loadCount == 2)
    #expect(second.map(\.sessionKey) == ["process-x", "process-y"])
    #expect(second.first?.status == .done)
    #expect(second.map(\.id) == ["\(t - 1)-3", "\(t - 2)-2"])

    // The hook's trim (write a shorter file, rename it over) → re-read, new positions.
    try replace(file, with: line("y", "done", -2) + line("x", "done", -1))
    let trimmed = log.recent(limit: 30)
    #expect(log.loadCount == 3)
    #expect(trimmed.map(\.id) == ["\(t - 1)-1", "\(t - 2)-0"])

    // A smaller window is a different computation, not a stale hit.
    #expect(log.recent(limit: 1).map(\.sessionKey) == ["process-x"])
    #expect(log.loadCount == 4)

    try FileManager.default.removeItem(at: file)
    #expect(log.recent(limit: 30).isEmpty)
}

// MARK: date parsing

@Test func sharedISO8601ParsingMatchesFreshFormatters() {
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let plain = ISO8601DateFormatter()
    plain.formatOptions = [.withInternetDateTime]
    let inputs = [
        "2026-12-11T05:00:00Z", "2026-12-11T05:00:00.123Z", "2026-12-11T05:00:00.123456Z",
        "2026-12-11T13:00:00+08:00", "2026-12-11T13:00:00.5+08:00",
        "2026-12-11", "not a date", "",
    ]
    for s in inputs {
        #expect(ISO8601Parsing.date(from: s) == (fractional.date(from: s) ?? plain.date(from: s)), "\(s)")
    }
    #expect(ISO8601Parsing.date(from: "2026-12-11T05:00:00Z") != nil)
    #expect(ISO8601Parsing.date(from: "not a date") == nil)

    // Safe to share across threads (the refresh decodes off the main thread
    // while ActivityLog decodes on it).
    let expected = plain.date(from: "2026-12-11T05:00:00Z")
    let mismatches = Counter()
    DispatchQueue.concurrentPerform(iterations: 2_000) { i in
        let s = i.isMultiple(of: 2) ? "2026-12-11T05:00:00Z" : "2026-12-11T05:00:00.000Z"
        if ISO8601Parsing.date(from: s) != expected { mismatches.increment() }
    }
    #expect(mismatches.value == 0)
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func increment() { lock.withLock { n += 1 } }
    var value: Int { lock.withLock { n } }
}
