import Foundation

/// What Grok Build's agent-host daemon log (`~/.grok/agent-host-daemon/daemon.log`)
/// says about turns and tool calls. The desktop app fires no hooks, and its
/// meta.json isn't touched while a turn runs or waits for an approval, so this
/// log is the only live signal for "running" and "waiting for you".
///
/// Line shapes (verified 2026-12-08), matched by literal substrings. A line
/// without a leading UTC timestamp (`2026-12-08T01:15:36.780Z …`) takes the time
/// of the last line that has one.
///  • turn start — `turn-routing: Selected Agent Host turn runtime {…"conversationId":"S",…"generationUUID":"T"…}`
///  • turn end   — `Turn terminal blob reads {…"sessionId":"S","turnId":"T"…}`
///  • step       — `RunInference invocation=<T>-<n>-<suffix>` (T: a 36-char UUID)
///  • tool start — `nal.tool_call.start meta={… harnessToolName: "N", … toolCallId: "C" …}` (JS-object style)
///  • tool end   — `nal.tool_call.success meta={…}` / `nal.tool_call.failure meta={…}` with `toolCallId: "C"`
///  • shell gate — `Shell stream: approval gate reached {…"toolCallId":"C"…}` / `… approval gate allowed command {…}`
///  • classifier — `smart_mode.classifier_call meta={… toolId: "C", … decision: "allow" …}` (key `toolId`;
///    not the `.started` / `_rpc` lines). "block" is followed by a tool_call.failure, i.e. an end.
///  • daemon start — `agent-host-daemon entered at <n>ms`: the daemon process (re)started, so every
///    turn and tool call still open before it is over. The log keeps growing across restarts.
/// A tool call belongs to the turn of the latest step line before its start.
/// Tool-call ids hold a literal `\n` (backslash + n), so an id is the raw text
/// between its quotes, compared as-is.
struct GrokDaemonLog: Equatable, Sendable {
    struct Turn: Equatable, Sendable {
        var session: String
        var startedAt: Date?
        var endedAt: Date?
        var ended = false
        /// Latest start / tool / end event seen for this turn.
        var lastEventAt: Date?
    }

    struct ToolCall: Equatable, Sendable {
        let turn: String
        let name: String
        let startedAt: Date
        var ended = false
        var gateReachedAt: Date?
        var gateAllowed = false
    }

    var turns: [String: Turn] = [:]
    var calls: [String: ToolCall] = [:]
    /// Tool calls the smart-mode classifier allowed — already approved, so a
    /// long-running one is working, not waiting (a WebFetch took 136 s).
    var classifierAllowed: Set<String> = []

    /// Only the log's tail is parsed.
    static let maxBytes = 1 << 20
    /// An open turn that started longer ago than this is a leftover and is
    /// ignored — a second safety net behind the daemon-start marker, which
    /// already closes whatever a dead daemon left open.
    static let openTurnLimit: TimeInterval = 12 * 3600
    /// A shell command stopped at the approval gate this long → waiting for you.
    static let shellGateWait: TimeInterval = 3
    /// Any other tool (not Shell, not Task) unfinished this long, and not allowed
    /// by the classifier → waiting for you. Web search / fetch normally finish
    /// in 1–3 s, and their approval prompt leaves no line in the log, so a
    /// timeout is the only signal.
    static let toolApprovalWait: TimeInterval = 30
}

/// How a top-level Grok session stands, its subagents included.
enum GrokTurnState: Equatable, Sendable {
    /// A tool call is waiting for the user's approval (red).
    case awaitingApproval(lastEvent: Date?)
    /// A turn is open (working, incl. a subagent at work or a long shell command).
    case running(lastEvent: Date?)
    /// Every known turn has ended; `lastEnd` is the latest end.
    case finished(lastEnd: Date?)
}

// MARK: reading

extension GrokDaemonLog {
    /// The tail (≤ `maxBytes`) of the log at `url`, parsed; nil when it can't be read.
    static func read(_ url: URL, maxBytes: Int = maxBytes) -> GrokDaemonLog? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        guard let size = try? h.seekToEnd() else { return nil }
        let start = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        guard (try? h.seek(toOffset: start)) != nil else { return nil }
        let data = (try? h.readToEnd()) ?? Data()
        var text = String(decoding: data, as: UTF8.self)
        // Mid-file start: the first line is partial — drop it.
        if start > 0, let newline = text.firstIndex(of: "\n") {
            text = String(text[text.index(after: newline)...])
        }
        return parse(text)
    }

    static func parse(_ text: String) -> GrokDaemonLog {
        var log = GrokDaemonLog()
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoWhole = ISO8601DateFormatter()
        isoWhole.formatOptions = [.withInternetDateTime]

        var clock: Date?        // time of the last timestamped line
        var stepTurn: String?   // turn of the last `RunInference invocation=`

        func touch(_ turn: String) {
            guard let clock, var t = log.turns[turn] else { return }
            t.lastEventAt = max(t.lastEventAt ?? clock, clock)
            log.turns[turn] = t
        }

        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            if let t = timestamp(line, iso, isoWhole) { clock = t }

            if line.contains("agent-host-daemon entered at ") {
                // The daemon process (re)started: whatever was still open belonged
                // to the process that exited, so none of it can still be running.
                // Ended at the last known time (or ended without a time).
                for id in Array(log.turns.keys) where log.turns[id]?.ended == false {
                    log.turns[id]?.ended = true
                    log.turns[id]?.endedAt = clock
                }
                for id in Array(log.calls.keys) where log.calls[id]?.ended == false {
                    log.calls[id]?.ended = true
                }
                stepTurn = nil
                continue
            }

            if line.contains("nal.tool_call.") {
                guard let id = value(of: "toolCallId", in: line) else { continue }
                if line.contains("nal.tool_call.start") {
                    guard log.calls[id] == nil, let turn = stepTurn, let at = clock,
                          let name = value(of: "harnessToolName", in: line) else { continue }
                    log.calls[id] = ToolCall(turn: turn, name: name, startedAt: at)
                    touch(turn)
                } else if line.contains("nal.tool_call.success") || line.contains("nal.tool_call.failure") {
                    guard var call = log.calls[id] else { continue }
                    call.ended = true
                    log.calls[id] = call
                    touch(call.turn)
                }
            } else if let r = line.range(of: "RunInference invocation=") {
                let turn = String(line[r.upperBound...].prefix(36))
                if isUUID(turn) { stepTurn = turn }
            } else if line.contains("Selected Agent Host turn runtime ") {
                guard let session = value(of: "conversationId", in: line),
                      let turn = value(of: "generationUUID", in: line) else { continue }
                var t = log.turns[turn] ?? Turn(session: session)
                if t.startedAt == nil { t.startedAt = clock }
                log.turns[turn] = t
                touch(turn)
            } else if line.contains("Turn terminal blob reads ") {
                guard let session = value(of: "sessionId", in: line),
                      let turn = value(of: "turnId", in: line) else { continue }
                var t = log.turns[turn] ?? Turn(session: session)
                if !t.ended {                       // keep the first end
                    t.ended = true
                    t.endedAt = clock
                }
                log.turns[turn] = t
                touch(turn)
            } else if line.contains("Shell stream: approval gate ") {
                guard let id = value(of: "toolCallId", in: line), var call = log.calls[id] else { continue }
                if line.contains("approval gate allowed command") {
                    call.gateAllowed = true
                } else if line.contains("approval gate reached"), call.gateReachedAt == nil {
                    call.gateReachedAt = clock
                }
                log.calls[id] = call
            } else if line.contains("smart_mode.classifier_call ") {
                guard let id = value(of: "toolId", in: line),
                      value(of: "decision", in: line) == "allow" else { continue }
                log.classifierAllowed.insert(id)
            }
        }
        return log
    }

    /// The leading `YYYY-MM-DDTHH:MM:SS(.fff)Z` of a line, if it has one.
    private static func timestamp(_ line: Substring, _ iso: ISO8601DateFormatter,
                                  _ isoWhole: ISO8601DateFormatter) -> Date? {
        guard line.count >= 20, let first = line.first, first.isASCII, first.isNumber,
              line[line.index(line.startIndex, offsetBy: 10)] == "T" else { return nil }
        let token = String(line.prefix { $0 != " " })
        return iso.date(from: token) ?? isoWhole.date(from: token)
    }

    /// The quoted value of `key` in either the JSON (`"key":"v"`) or the JS-object
    /// (`, key: "v"`) style — the raw text up to the next unescaped quote. The
    /// leading quote / space / brace keeps `key` from matching inside a longer key.
    static func value(of key: String, in line: Substring) -> String? {
        for marker in ["\"\(key)\":\"", "\"\(key)\": \"", " \(key): \"", "{\(key): \""] {
            guard let r = line.range(of: marker) else { continue }
            var out = ""
            var escaped = false
            for c in line[r.upperBound...] {
                if escaped { escaped = false } else if c == "\\" { escaped = true } else if c == "\"" { return out }
                out.append(c)
            }
            return nil                                   // unterminated
        }
        return nil
    }

    private static func isUUID(_ s: String) -> Bool {
        let chars = Array(s.utf8)
        guard chars.count == 36 else { return false }
        for (i, c) in chars.enumerated() {
            if [8, 13, 18, 23].contains(i) {
                if c != UInt8(ascii: "-") { return false }
            } else if !(UInt8(ascii: "0")...UInt8(ascii: "9")).contains(c),
                      !(UInt8(ascii: "a")...UInt8(ascii: "f")).contains(c),
                      !(UInt8(ascii: "A")...UInt8(ascii: "F")).contains(c) {
                return false
            }
        }
        return true
    }
}

// MARK: judging

extension GrokDaemonLog {
    /// The state of a top-level session together with its subagents (`family`:
    /// their session ids), or nil when the log knows nothing about them (the
    /// caller then falls back to meta.json's `updatedAtMs`).
    ///  • a tool call waiting for approval in an open turn → awaitingApproval;
    ///  • else an open turn → running;
    ///  • else → finished, dated by the latest turn end.
    /// An open turn started more than `openTurnLimit` ago is ignored.
    func state(of family: Set<String>, now: Date) -> GrokTurnState? {
        var open: Set<String> = []
        var known: [Turn] = []
        for (id, turn) in turns where family.contains(turn.session) {
            if turn.ended {
                known.append(turn)
            } else if let started = turn.startedAt, now.timeIntervalSince(started) <= Self.openTurnLimit {
                open.insert(id)
                known.append(turn)
            }
        }
        guard !known.isEmpty else { return nil }
        let lastEvent = known.compactMap(\.lastEventAt).max()
        let waiting = calls.contains { id, call in
            open.contains(call.turn) && !call.ended
                && Self.awaitsApproval(call, allowed: classifierAllowed.contains(id), now: now)
        }
        if waiting { return .awaitingApproval(lastEvent: lastEvent) }
        if !open.isEmpty { return .running(lastEvent: lastEvent) }
        return .finished(lastEnd: known.compactMap(\.endedAt).max())
    }

    /// Whether an unfinished tool call is waiting for the user's approval.
    /// `allowed`: the smart-mode classifier already let this call through.
    static func awaitsApproval(_ call: ToolCall, allowed: Bool = false, now: Date) -> Bool {
        switch call.name {
        case "Task":
            return false                                 // a subagent at work
        case "Shell":
            // Allowed but unfinished = a long command running, not a wait.
            guard let gate = call.gateReachedAt, !call.gateAllowed else { return false }
            return now.timeIntervalSince(gate) >= shellGateWait
        default:
            // Classifier-allowed = approved and working (e.g. a slow fetch).
            return !allowed && now.timeIntervalSince(call.startedAt) >= toolApprovalWait
        }
    }
}

// MARK: subagents + cache

enum GrokDaemon {
    /// Subagent session id → parent session id, from
    /// `<projects>/*/agent-transcripts/<parent>/subagents/<child>.jsonl`.
    /// Missing or unreadable directories give an empty map (nothing hidden).
    static func subagentParents(projectsDir: URL) -> [String: String] {
        let fm = FileManager.default
        func list(_ url: URL) -> [URL] {
            (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil,
                                         options: [.skipsHiddenFiles])) ?? []
        }
        var parents: [String: String] = [:]
        for project in list(projectsDir) {
            for parentDir in list(project.appendingPathComponent("agent-transcripts")) {
                let parent = parentDir.lastPathComponent
                for file in list(parentDir.appendingPathComponent("subagents")) where file.pathExtension == "jsonl" {
                    let child = file.deletingPathExtension().lastPathComponent
                    if !child.isEmpty, child != parent { parents[child] = parent }
                }
            }
        }
        return parents
    }

    /// Top-level session id → its whole family (itself + subagents at any depth).
    static func families(_ parents: [String: String]) -> [String: Set<String>] {
        var out: [String: Set<String>] = [:]
        for child in parents.keys {
            var root = child
            var hops = 0
            while let up = parents[root], hops < 32 { root = up; hops += 1 }   // cycle-safe
            out[root, default: [root]].insert(child)
        }
        return out
    }
}

/// Re-parses daemon.log only when its size or modification time changed.
final class GrokDaemonLogCache: @unchecked Sendable {
    private let lock = NSLock()
    private var stamp: (size: UInt64, modified: Date)?
    private var cached: GrokDaemonLog?

    /// The parsed log, or nil when it doesn't exist / can't be read.
    func log(at url: URL) -> GrokDaemonLog? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.uint64Value,
              let modified = attrs[.modificationDate] as? Date else {
            lock.lock(); stamp = nil; cached = nil; lock.unlock()
            return nil
        }
        lock.lock()
        if let s = stamp, s.size == size, s.modified == modified {
            defer { lock.unlock() }
            return cached
        }
        lock.unlock()
        let parsed = GrokDaemonLog.read(url)
        lock.lock()
        stamp = parsed == nil ? nil : (size, modified)
        cached = parsed
        lock.unlock()
        return parsed
    }
}
