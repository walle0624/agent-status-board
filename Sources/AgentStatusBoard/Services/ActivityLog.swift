import Foundation

/// One line in the activity timeline, written by the hook scripts to
/// ~/.agent-status-board/activity.jsonl (one JSON object per line).
struct ActivityEntry: Identifiable, Equatable, Sendable {
    let id: String
    let at: Date
    let sessionKey: String
    let source: AgentSource
    let status: AgentTaskStatus
    let title: String
}

/// Tails the activity.jsonl file and returns the most recent entries, newest first.
struct ActivityLog: Sendable {
    let url: URL
    /// The decoded tail, reused while the file is unchanged (BoardStore asks
    /// every 3 seconds; the hooks append only when something happens).
    private let tail = FileStampCache<DecodedTail>()
    /// How many times the file has been read and decoded (tests).
    var loadCount: Int { tail.loadCount }

    init(url: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".agent-status-board/activity.jsonl")) {
        self.url = url
    }

    func recent(limit: Int) -> [ActivityEntry] {
        // Walk the tail of the file; cap work regardless of total size.
        let window = limit * 6
        guard let lines = tail.value(at: url.path, variant: window, load: {
            Self.decodeTail(of: url, window: window)
        })?.lines else { return [] }

        let names = SessionNames()

        var entries: [ActivityEntry] = []
        for (i, raw) in lines {
            guard let source = AgentSource(rawValue: raw.source),
                  let status = AgentTaskStatus(rawValue: raw.status) else {
                continue
            }
            // key is "<source>-<id>"; recover the raw id so a session-id pin in
            // names.json (highest priority) can name this entry — same rule as
            // SessionEventCollector.
            let prefix = raw.source + "-"
            let rawId = (raw.key ?? "").hasPrefix(prefix)
                ? String((raw.key ?? "").dropFirst(prefix.count))
                : (raw.key ?? "")
            let title = names.name(forSessionId: rawId)
                ?? names.name(forCwd: raw.cwd)
                ?? (raw.title.isEmpty ? status.displayName : raw.title)
            entries.append(
                ActivityEntry(
                    id: "\(raw.at.timeIntervalSince1970)-\(i)",
                    at: raw.at,
                    sessionKey: raw.key ?? title,
                    source: source,
                    status: status,
                    title: title
                )
            )
        }

        // Newest first, then keep only the most recent entry per session so the
        // same session does not appear multiple times.
        var seen = Set<String>()
        var deduped: [ActivityEntry] = []
        for entry in entries.reversed() {
            guard !seen.contains(entry.sessionKey) else { continue }
            seen.insert(entry.sessionKey)
            deduped.append(entry)
            if deduped.count >= limit { break }
        }
        return deduped
    }

    /// The last `window` lines of the file, decoded, each with its position in
    /// that window (part of the entry id). Lines that don't decode are left
    /// out. Nil when the file can't be read.
    private static func decodeTail(of url: URL, window: Int) -> DecodedTail? {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601WithFractionalSeconds
        var lines: [(index: Int, raw: RawActivity)] = []
        for (i, line) in content.split(separator: "\n").suffix(window).enumerated() {
            guard let data = String(line).data(using: .utf8),
                  let raw = try? decoder.decode(RawActivity.self, from: data) else { continue }
            lines.append((i, raw))
        }
        return DecodedTail(lines: lines)
    }
}

private struct DecodedTail: Sendable {
    let lines: [(index: Int, raw: RawActivity)]
}

private struct RawActivity: Decodable, Sendable {
    let at: Date
    let key: String?
    let source: String
    let status: String
    let title: String
    let cwd: String?
}
