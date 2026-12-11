import Foundation

/// Reads event-driven session state written by the hook scripts into
/// ~/.agent-status-board/sessions/*.json. This is the authoritative,
/// accurate signal: Claude Code emits running/waitingReview/done via hooks,
/// Codex emits done via the notify wrapper. Grok Build's desktop app fires no
/// hooks, so its sessions are read from Grok's own files (`grokDesktopTasks`).
/// Antigravity desktop is also read directly from its own files.
struct SessionEventCollector: TaskCollecting {
    let dir: URL
    /// Drop any unfinished entry not refreshed within this window (process likely died without cleanup).
    let staleAfter: TimeInterval
    /// A running/thinking session whose hook hasn't fired within this window is
    /// not actually running (finished without Stop, killed, or deleted) and is
    /// dropped from the board. Keyed on the hook's own timestamp — NOT the
    /// transcript file mtime, which background writes (title generation, a
    /// deletion touching the file) would otherwise make look like activity.
    let runningStaleAfter: TimeInterval
    /// Keep finished sessions this long so the most-recent few stay visible
    /// across restarts and overnight ("明早一眼看到昨天干了啥").
    let keepCompletedAfter: TimeInterval
    /// A "running" CC session whose latest transcript entry is a tool-use still
    /// awaiting its result for this long is treated as waiting on you (red).
    /// Claude Code doesn't reliably fire the permission Notification (especially
    /// for MCP tools), so such a session would otherwise sit amber.
    let pendingApprovalAfter: TimeInterval
    /// A "running" CC session whose latest transcript turn is a *completed*
    /// assistant answer (nothing pending) and has been idle this long is treated
    /// as finished. Goal / auto mode runs autonomously and often stops firing the
    /// CC hooks, so the event record freezes at "running" forever — the
    /// transcript, not the stale record, is the truth about whether it's done.
    let idleAfter: TimeInterval
    /// Grok Build's agent-host daemon directory (~/.grok/agent-host-daemon): its
    /// `sessions/<id>/meta.json`, `projects/*/agent-transcripts/` (subagent
    /// links) and `daemon.log` (turn state). The desktop app fires no hooks, so
    /// these are read straight from disk — read-only.
    let grokDaemonDir: URL
    /// Claude Code transcripts (`<project>/<session id>.jsonl`) and Codex
    /// rollouts (`YYYY/MM/DD/rollout-…-<uuid>.jsonl`): which sessions still
    /// exist, plus the transcript signals / rollout head. Injectable for tests.
    let claudeProjectsDir: URL
    let codexSessionsDir: URL
    private let grokLog = GrokDaemonLogCache()
    private let antigravitySessions: AntigravitySessions
    /// Per-file caches that keep the 3-second refresh cheap: a file is read
    /// and parsed again only when its stat stamp changes (see FileStampCache).
    /// Everything derived from `now`, names.json and the live-session listings
    /// is still recomputed every pass, so what the board shows is unchanged.
    /// Decoded hook records, by record path.
    private let records = FileStampCache<DecodedRecord>()
    /// `ccDetail` of a CC transcript, by transcript path.
    private let transcripts = FileStampCache<CCDetail>()
    /// `codexIsHidden` of a Codex rollout, by rollout path.
    private let rollouts = FileStampCache<Bool>()
    /// `ccHeadIsHeadless` of a CC transcript, by transcript path.
    private let launches = FileStampCache<Bool>()

    /// How many times a hook record / CC transcript / Codex rollout has been
    /// read, and how many transcripts are remembered (tests).
    var recordLoadCount: Int { records.loadCount }
    var transcriptLoadCount: Int { transcripts.loadCount }
    var rolloutLoadCount: Int { rollouts.loadCount }
    var cachedTranscriptCount: Int { transcripts.count }
    var launchLoadCount: Int { launches.loadCount }

    init(
        dir: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".agent-status-board/sessions"),
        staleAfter: TimeInterval = 60 * 60 * 12,
        runningStaleAfter: TimeInterval = 60 * 15,
        keepCompletedAfter: TimeInterval = 60 * 60 * 24 * 14,
        pendingApprovalAfter: TimeInterval = 90,
        idleAfter: TimeInterval = 60,
        grokDaemonDir: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".grok/agent-host-daemon"),
        antigravityDir: URL = AntigravitySessions.desktopRoot(),
        claudeProjectsDir: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/projects"),
        codexSessionsDir: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/sessions")
    ) {
        self.dir = dir
        self.staleAfter = staleAfter
        self.runningStaleAfter = runningStaleAfter
        self.keepCompletedAfter = keepCompletedAfter
        self.pendingApprovalAfter = pendingApprovalAfter
        self.idleAfter = idleAfter
        self.grokDaemonDir = grokDaemonDir
        self.antigravitySessions = AntigravitySessions(root: antigravityDir)
        self.claudeProjectsDir = claudeProjectsDir
        self.codexSessionsDir = codexSessionsDir
    }

    func collect(now: Date) async -> [AgentTask] {
        let names = SessionNames()
        return eventRecordTasks(now: now, names: names)
            + grokTasks(now: now, names: names)
            + (await antigravitySessions.tasks(now: now, names: names))
    }

    /// Grok Build desktop rows: sessions from meta.json, subagents folded into
    /// their parent, state from daemon.log (parsed again only when it changed).
    func grokTasks(now: Date, names: SessionNames) -> [AgentTask] {
        Self.grokDesktopTasks(
            in: grokDaemonDir.appendingPathComponent("sessions"), now: now, names: names,
            idleAfter: idleAfter, staleAfter: staleAfter, keepCompletedAfter: keepCompletedAfter,
            subagentParents: GrokDaemon.subagentParents(projectsDir: grokDaemonDir.appendingPathComponent("projects")),
            log: grokLog.log(at: grokDaemonDir.appendingPathComponent("daemon.log"))
        )
    }

    /// Codex / Claude Code sessions, from the hook-written state records.
    private func eventRecordTasks(now: Date, names: SessionNames) -> [AgentTask] {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601WithFractionalSeconds

        // Hide sessions whose underlying artifact is gone — a CC session the
        // user deleted (its transcript removed) or a Codex session they archived
        // (its rollout moved out of ~/.codex/sessions/). Built once per pass;
        // an empty set means the listing failed, so we fail open (show).
        let liveCC = Self.liveClaudeSessions(in: claudeProjectsDir)
        let liveCodex = Self.liveCodexRollouts(in: codexSessionsDir)

        // Paths this pass touched; cache entries for anything else (a deleted
        // record, a transcript / rollout no longer consulted) are dropped.
        var recordPaths = Set<String>()
        var transcriptPaths = Set<String>()
        var rolloutPaths = Set<String>()
        var launchPaths = Set<String>()
        defer {
            records.retain(only: recordPaths)
            transcripts.retain(only: transcriptPaths)
            rollouts.retain(only: rolloutPaths)
            launches.retain(only: launchPaths)
        }

        var tasks: [AgentTask] = []
        for file in files where file.pathExtension == "json" {
            // Re-read and decode only when the file changed since last pass.
            // An undecodable file is remembered as such (until it changes); an
            // unreadable one is retried next pass, as before.
            recordPaths.insert(file.path)
            guard let record = records.value(at: file.path, load: {
                guard let data = try? Data(contentsOf: file) else { return nil }
                return DecodedRecord(record: try? decoder.decode(SessionEventRecord.self, from: data))
            })?.record else {
                continue
            }

            guard let source = AgentSource(rawValue: record.source),
                  var status = AgentTaskStatus(rawValue: record.status) else {
                continue
            }

            // key is "<source>-<id>"; recover the raw provider session id.
            let prefix = record.source + "-"
            let rawId = record.key.hasPrefix(prefix)
                ? String(record.key.dropFirst(prefix.count))
                : record.key

            // Drop sessions the user deleted (CC transcript removed) or archived
            // (Codex rollout moved out of ~/.codex/sessions/). An empty map means
            // the listing failed, so we fail open (show).
            switch source {
            case .claudeCode:
                // Hide headless `claude -p` runs started by launchd (scheduled
                // jobs, not sessions the user is sitting in) — same philosophy
                // as the Codex automation hiding below.
                if Self.ccIsHidden(cwd: record.cwd) { continue }
                if !liveCC.isEmpty, rawId.isEmpty || liveCC[rawId] == nil { continue }
            case .codex:
                if !liveCodex.isEmpty {
                    // Hide a Codex session that's archived (rollout gone) or is a
                    // background/derived thread: a scheduled automation run, or a
                    // sub-agent spawned by the main planner (multi-agent). Only the
                    // user's main interactive session shows.
                    guard !rawId.isEmpty, let url = liveCodex[rawId] else { continue }
                    rolloutPaths.insert(url.path)
                    let hidden = rollouts.value(at: url.path) { Self.codexHeadIsHidden(url) } ?? false
                    if hidden { continue }
                }
            case .grok:
                // Grok comes only from its own session files (grokDesktopTasks).
                // No hook writes a grok record (cc-hook.sh skips GROK_HOOK_EVENT);
                // skipping one here keeps a stray record from doubling a row.
                continue
            case .antigravity:
                // Only the desktop database can contribute Antigravity rows.
                continue
            default:
                break
            }

            // For an ACTIVE Claude Code session, read its transcript directly:
            //  • the live title (the ai/custom title is often generated AFTER the
            //    last hook fired, so the hook-captured title is stale — folder name);
            //  • the last REAL turn's time, so a long-running session whose hooks
            //    went quiet isn't wrongly dropped (while title-generation writes,
            //    which bump the file mtime, are ignored);
            //  • a tool-use pending past pendingApprovalAfter ⇒ waiting on you (CC
            //    often doesn't fire the permission Notification, esp. for MCP).
            var liveTitle: String?
            var lastActivity = record.updatedAt
            if source == .claudeCode, status == .running || status == .thinking,
               let url = liveCC[rawId] {
                transcriptPaths.insert(url.path)
                let d = transcripts.value(at: url.path) { Self.ccDetail(url) } ?? CCDetail()
                liveTitle = d.title
                if let real = d.lastReal { lastActivity = max(lastActivity, real) }
                status = Self.refinedStatus(
                    status, pendingSince: d.pendingSince, idleSince: d.idleSince,
                    now: now, pendingApprovalAfter: pendingApprovalAfter, idleAfter: idleAfter
                )
            }

            // A running/thinking session with no recent REAL activity is not
            // actually running (finished without Stop, killed, or deleted) — drop
            // it, so a dead/deleted session never lingers as "正在执行".
            if (status == .running || status == .thinking),
               now.timeIntervalSince(lastActivity) > runningStaleAfter {
                continue
            }

            // Retention: keep finished work for keepCompletedAfter (recent ones
            // survive restarts / overnight); drop anything else past staleAfter.
            // Measure from lastActivity (transcript-derived for live CC), not the
            // hook record's time, so a goal-mode session whose hooks froze isn't
            // aged out while it's still active (and a finished one is dated by its
            // real last turn, not a stale hook write).
            let age = now.timeIntervalSince(lastActivity)
            if status == .done {
                if age > keepCompletedAfter { continue }
            } else if age > staleAfter {
                continue
            }

            // Hide CC sessions a program started rather than a person — `claude -p`
            // from a script (e.g. the model benchmark's throwaway ws.* temp dirs).
            // The transcript's first records say so (ccHeadIsHeadless); checked
            // only for rows that would otherwise show, and cached by stat stamp.
            if source == .claudeCode, let url = liveCC[rawId] {
                launchPaths.insert(url.path)
                if launches.value(at: url.path, load: { Self.ccHeadIsHeadless(url) }) == true { continue }
            }

            // A session-id pin in names.json wins over everything (it's the only
            // place a session's short human name may exist — CC stores none for
            // un-renamed sessions, and one folder can host several sessions). Then
            // a cwd pin, then the live custom/ai title, then the hook's fallback.
            let title = names.name(forSessionId: rawId)
                ?? names.name(forCwd: record.cwd)
                ?? liveTitle
                ?? (record.title.isEmpty ? "\(source.displayName) 会话" : record.title)

            tasks.append(
                AgentTask(
                    id: "event-\(record.key)",
                    source: source,
                    title: title,
                    workspace: record.cwd.isEmpty ? nil : record.cwd,
                    status: status,
                    lastActivityAt: lastActivity,
                    summary: Self.summary(for: status),
                    evidence: file.path,
                    model: (record.model?.isEmpty == false) ? record.model : nil,
                    lastTool: (record.lastTool?.isEmpty == false) ? record.lastTool : nil,
                    note: (record.summary?.isEmpty == false) ? record.summary : nil,
                    sessionId: rawId.isEmpty ? nil : rawId
                )
            )
        }
        return tasks
    }

    /// Grok Build desktop sessions, one per `<id>/meta.json` under `dir`.
    ///
    /// Subagents (`subagentParents`, from the agent-transcripts tree) get no row
    /// of their own: their turns count toward their top-level parent's row —
    /// same call as hiding CC sub-agents (v1.26).
    /// State comes from `log` (daemon.log) for the session and its subagents:
    /// a tool call waiting for approval → needs you (red, "等待批准"); an open
    /// turn → running; else done, dated max(updatedAtMs, latest turn end). When
    /// the log knows nothing about the session (or there is no log), fall back
    /// to `updatedAtMs` alone: within `idleAfter` → running, else done — never
    /// the mtimes of `session.sqlite` / `-wal`, which launching the app or a DB
    /// checkpoint touches for every session.
    /// Archived sessions and unreadable / unparseable meta.json are skipped (never
    /// throws). Retention reuses the hook sessions' constants.
    /// Title: names.json session-id pin → meta title → workspace folder → "Grok 会话".
    static func grokDesktopTasks(
        in dir: URL, now: Date, names: SessionNames, idleAfter: TimeInterval,
        staleAfter: TimeInterval, keepCompletedAfter: TimeInterval,
        subagentParents: [String: String] = [:], log: GrokDaemonLog? = nil
    ) -> [AgentTask] {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return [] }
        let families = GrokDaemon.families(subagentParents)

        var tasks: [AgentTask] = []
        for entry in entries {
            let metaURL = entry.appendingPathComponent("meta.json")
            guard let data = try? Data(contentsOf: metaURL),
                  let meta = try? JSONDecoder().decode(GrokSessionMeta.self, from: data),
                  meta.isArchived != true,
                  let updatedMs = meta.updatedAtMs, updatedMs.isFinite, updatedMs > 0 else { continue }

            let sessionId = Self.nonBlank(meta.sessionId) ?? entry.lastPathComponent
            if subagentParents[sessionId] != nil { continue }     // folded into its parent's row
            let updatedAt = Date(timeIntervalSince1970: updatedMs / 1000)
            var lastActivity = updatedAt
            var note: String?
            let status: AgentTaskStatus
            switch log?.state(of: families[sessionId] ?? [sessionId], now: now) {
            case .awaitingApproval(let last)?:
                status = .waitingReview
                note = "等待批准"
                lastActivity = max(updatedAt, last ?? updatedAt)
            case .running(let last)?:
                status = .running
                lastActivity = max(updatedAt, last ?? updatedAt)
            case .finished(let lastEnd)?:
                status = .done
                lastActivity = max(updatedAt, lastEnd ?? updatedAt)
            case nil:
                status = now.timeIntervalSince(updatedAt) < idleAfter ? .running : .done
            }
            let age = now.timeIntervalSince(lastActivity)

            // Same retention as the hook sessions: finished work stays for
            // keepCompletedAfter; anything else ages out past staleAfter.
            if status == .done {
                if age > keepCompletedAfter { continue }
            } else if age > staleAfter {
                continue
            }

            let workspace = meta.workspacePaths?.first.flatMap { $0.isEmpty ? nil : $0 }
            let title = names.name(forSessionId: sessionId)
                ?? Self.nonBlank(meta.title)
                ?? Self.folderName(workspace)
                ?? "\(AgentSource.grok.displayName) 会话"

            tasks.append(
                AgentTask(
                    id: "grok-\(sessionId)",
                    source: .grok,
                    title: title,
                    workspace: workspace,
                    status: status,
                    lastActivityAt: lastActivity,
                    summary: Self.summary(for: status),
                    evidence: metaURL.path,
                    note: note,
                    sessionId: sessionId
                )
            )
        }
        return tasks
    }

    /// The string trimmed of surrounding whitespace, or nil when nothing is left.
    private static func nonBlank(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }

    /// A workspace's folder name, or nil for no path / the filesystem root.
    static func folderName(_ path: String?) -> String? {
        guard let path, !path.isEmpty else { return nil }
        let name = (path as NSString).lastPathComponent
        return (name.isEmpty || name == "/" || name == ".") ? nil : name
    }

    /// Claude Code session ids that still have a transcript on disk
    /// (~/.claude/projects/<cwd>/<id>.jsonl), mapped to its URL. A deleted
    /// session loses its file (and drops out).
    private static func liveClaudeSessions(in projects: URL) -> [String: URL] {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(
            at: projects, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return [:] }
        var ids: [String: URL] = [:]
        for dir in dirs {
            guard let files = try? fm.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            ) else { continue }
            for f in files where f.pathExtension == "jsonl" {
                ids[f.deletingPathExtension().lastPathComponent] = f
            }
        }
        return ids
    }

    /// Reads the tail of a Claude Code transcript and extracts: the live title
    /// (user-set custom-title preferred, else the auto ai-title); the timestamp
    /// of the last REAL turn (user/assistant — not title-generation metadata, so
    /// it reflects actual work); when the latest turn is an assistant tool-use
    /// still awaiting its result, when that tool-use was emitted (a "waiting on
    /// you / running a tool" signal); and `idleSince` — set when the last
    /// conversational turn is a *completed* assistant answer (Claude replied and
    /// nothing is pending), i.e. the turn ended and the session is idle.
    /// Nil when the file can't be opened or read (the caller treats that as
    /// "no signals"; it isn't cached, so it's retried next pass).
    private static func ccDetail(_ url: URL) -> CCDetail? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let window: UInt64 = 262_144
        let start = size > window ? size - window : 0
        guard (try? handle.seek(toOffset: start)) != nil else { return nil }
        let data: Data
        do { data = try handle.readToEnd() ?? Data() } catch { return nil }   // nil = at EOF (empty)
        var lines = data.split(separator: 0x0a, omittingEmptySubsequences: true)
        if start > 0, !lines.isEmpty { lines.removeFirst() }   // drop the partial first line

        func date(_ v: Any?) -> Date? { (v as? String).flatMap(ISO8601Parsing.date(from:)) }

        var customTitle: String?; var aiTitle: String?
        var lastReal: Date?; var pendingSince: Date?; var lastWasAssistant = false
        for line in lines {
            guard let obj = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                  let type = obj["type"] as? String else { continue }
            switch type {
            case "custom-title": if let t = obj["customTitle"] as? String, !t.isEmpty { customTitle = t }
            case "ai-title": if let t = obj["aiTitle"] as? String, !t.isEmpty { aiTitle = t }
            case "user", "assistant":
                let ts = date(obj["timestamp"])
                if let ts { lastReal = ts }
                let hasToolUse = (obj["message"] as? [String: Any])
                    .flatMap { $0["content"] as? [[String: Any]] }?
                    .contains { ($0["type"] as? String) == "tool_use" } ?? false
                pendingSince = (type == "assistant" && hasToolUse) ? (ts ?? pendingSince) : nil
                lastWasAssistant = (type == "assistant")
            default:
                break
            }
        }
        // The turn has ended (session idle) when the last conversational entry is
        // an assistant message with no tool-use awaiting a result — Claude gave
        // its answer and is waiting. A trailing `user` entry (a fresh prompt or a
        // tool_result) instead means Claude is about to work → not idle.
        let idleSince = (lastWasAssistant && pendingSince == nil) ? lastReal : nil
        return CCDetail(title: customTitle ?? aiTitle, lastReal: lastReal,
                        pendingSince: pendingSince, idleSince: idleSince)
    }

    /// Refines a CC session's hook-reported status using transcript signals.
    /// Goal / auto mode runs autonomously and often stops firing the CC hooks, so
    /// the event record freezes — the transcript decides the truth. Only a
    /// `.running` record is refined: a tool-use pending past `pendingApprovalAfter`
    /// ⇒ waiting on you (red); a finished turn (completed assistant answer) idle
    /// past `idleAfter` ⇒ done. Anything else stays as reported.
    static func refinedStatus(
        _ status: AgentTaskStatus, pendingSince: Date?, idleSince: Date?, now: Date,
        pendingApprovalAfter: TimeInterval, idleAfter: TimeInterval
    ) -> AgentTaskStatus {
        guard status == .running else { return status }
        if let p = pendingSince, now.timeIntervalSince(p) > pendingApprovalAfter { return .waitingReview }
        if let idle = idleSince, now.timeIntervalSince(idle) > idleAfter { return .done }
        return status
    }

    /// Whether a Claude Code session is a background / scheduled run the user
    /// doesn't want on the board. A headless `claude -p` launched by a launchd
    /// timer inherits launchd's working directory — `/` — which no interactive
    /// session ever has (you start CC inside a project). That single, narrow
    /// signal is the whole cwd rule: anything else (a real path, or an empty cwd
    /// from an older/partial hook write) fails open and is shown, so a real
    /// session is never hidden by mistake. Headless runs in other directories
    /// are recognised from their transcript instead (`ccHeadIsHeadless`).
    static func ccIsHidden(cwd: String) -> Bool {
        cwd == "/"
    }

    /// Whether a CC transcript was started by a program rather than a person,
    /// judged from its first records (append-only, so they never change):
    ///  • a `derived-from` record naming a parent session `via: "subprocess"`:
    ///    `claude` run from inside another CC session's shell — no terminal
    ///    there, so never interactive. Written before the first prompt.
    ///  • else the first `user` record: `entrypoint` "sdk-cli" (`claude -p` from
    ///    a terminal / launchd), or `turnOrigin` "sdk" with
    ///    `entrypointInherited` true (`claude -p` from a desktop session's shell,
    ///    inheriting its entrypoint).
    /// `turnOrigin` "sdk" alone is NOT enough: the desktop app marks the first
    /// prompt of a session it opens from another session (linked / worktree
    /// sessions) "sdk" too — real sessions, with a non-inherited
    /// "claude-desktop" entrypoint. Seen on real transcripts (v1.37).
    /// false once the first user record shows none of these, or when nothing
    /// decides within the first 1 MB — shown (fail open). nil while undecided
    /// (prompt not written yet) or unreadable: not cached, re-checked next
    /// pass, shown meanwhile.
    static func ccHeadIsHeadless(_ url: URL) -> Bool? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let chunk = 65_536, cap = 1_048_576
        var pending = Data(), read = 0
        while read < cap {
            let piece: Data
            do { piece = try handle.read(upToCount: chunk) ?? Data() } catch { return nil }
            if piece.isEmpty { return nil }   // end of file: not decided yet
            read += piece.count
            pending.append(piece)
            var lines = pending.split(separator: 0x0a, omittingEmptySubsequences: false)
            pending = Data(lines.removeLast())   // the unfinished last line, if any
            for line in lines where !line.isEmpty {
                if let verdict = ccHeadVerdict(Data(line)) { return verdict }
            }
        }
        return false
    }

    /// One transcript line's say on `ccHeadIsHeadless`; nil = not decisive.
    private static func ccHeadVerdict(_ line: Data) -> Bool? {
        guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let type = obj["type"] as? String else { return nil }
        switch type {
        case "derived-from":
            let parents = obj["sessions"] as? [[String: Any]] ?? []
            return parents.contains { ($0["via"] as? String) == "subprocess" } ? true : nil
        case "user":
            if (obj["entrypoint"] as? String) == "sdk-cli" { return true }
            return (obj["turnOrigin"] as? String) == "sdk" && (obj["entrypointInherited"] as? Bool) == true
        default:
            return nil
        }
    }

    /// Rollout URLs of Codex sessions still under ~/.codex/sessions/, keyed by
    /// the trailing UUID. Archiving moves the rollout to
    /// ~/.codex/archived_sessions/, so it drops out (session hidden). The URL
    /// also lets us read the rollout's session_meta (e.g. thread_source).
    private static func liveCodexRollouts(in base: URL) -> [String: URL] {
        guard let en = FileManager.default.enumerator(
            at: base, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return [:] }
        var ids: [String: URL] = [:]
        for case let url as URL in en {
            let name = url.lastPathComponent
            guard name.hasPrefix("rollout-"), name.hasSuffix(".jsonl") else { continue }
            let stem = name.dropLast(6)                 // strip ".jsonl"
            guard stem.count >= 36 else { continue }
            ids[String(stem.suffix(36))] = url          // trailing uuid → rollout
        }
        return ids
    }

    /// Whether a Codex rollout is a background / derived session the user doesn't
    /// want on the board — i.e. NOT an interactive session they're working in.
    /// Read from the first-line session_meta:
    ///   • interactive (`originator "Codex Desktop"`, `thread_source "user"`) → shown;
    ///   • `thread_source "automation"` → scheduled / cron `codex exec` — hidden;
    ///   • `thread_source "subagent"`   → a child spawned by the main planner
    ///     (multi-agent: `parent_thread_id`, `agent_nickname`, …) — hidden;
    ///   • `originator "codex_exec"` (`source "exec"`) → a headless `codex exec`
    ///     run, e.g. Claude Code driving the codex CLI (untitled) — hidden.
    /// These fields sit before the large base_instructions blob, so a bounded
    /// head read finds them. Unknown / older rollouts fail open (shown).
    static func codexIsHidden(_ url: URL) -> Bool {
        codexHeadIsHidden(url) ?? false
    }

    /// `codexIsHidden`, but nil when the rollout can't be opened or read (so
    /// the cached path doesn't remember a transient failure).
    private static func codexHeadIsHidden(_ url: URL) -> Bool? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        let data: Data
        do { data = try h.read(upToCount: 65_536) ?? Data() } catch { return nil }   // nil = at EOF (empty)
        return isHiddenThreadMeta(String(decoding: data, as: UTF8.self))
    }

    /// True when a rollout head marks a session as background / derived, so it's
    /// hidden: `thread_source` of `automation` (scheduled cron) or `subagent`
    /// (spawned child), OR `originator` of `codex_exec` (a headless `codex exec`
    /// run — e.g. Claude Code driving the codex CLI; these are untitled). Anchored
    /// to the keys so the words appearing in free text (e.g. base_instructions)
    /// can't false-trigger; an interactive session (`Codex Desktop` originator,
    /// `user` thread_source) or an older rollout with unknown fields is shown.
    static func isHiddenThreadMeta(_ head: String) -> Bool {
        head.range(of: "\"thread_source\"\\s*:\\s*\"(automation|subagent)\"",
                   options: .regularExpression) != nil
        || head.range(of: "\"originator\"\\s*:\\s*\"codex_exec\"",
                      options: .regularExpression) != nil
    }

    static func summary(for status: AgentTaskStatus) -> String {
        switch status {
        case .running: "正在执行中"
        case .thinking: "正在思考（压缩上下文）"
        case .waitingReview: "已停下，等待你的输入或授权"
        case .done: "本轮已完成，结果可查看"
        default: status.displayName
        }
    }
}

private struct SessionEventRecord: Decodable, Sendable {
    let key: String
    let source: String
    let status: String
    let title: String
    let cwd: String
    let updatedAt: Date
    let model: String?
    let lastTool: String?
    let summary: String?
}

/// A record file's decode result; `record` is nil when the file isn't a valid
/// record (remembered as such until the file changes).
private struct DecodedRecord: Sendable {
    let record: SessionEventRecord?
}

/// What `ccDetail` reads from the tail of a CC transcript.
private struct CCDetail: Sendable {
    var title: String?
    var lastReal: Date?
    var pendingSince: Date?
    var idleSince: Date?
}

/// The fields read from a Grok Build desktop session's meta.json (schemaVersion
/// 1). All optional so a missing field degrades instead of failing the whole
/// file; a field of the wrong type still fails the decode → the session is skipped.
private struct GrokSessionMeta: Decodable, Sendable {
    let sessionId: String?
    let title: String?
    let workspacePaths: [String]?
    let updatedAtMs: Double?
    let isArchived: Bool?
}
