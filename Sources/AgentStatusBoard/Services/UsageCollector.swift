import Foundation
import os

/// One rate-limit window (e.g. the 5-hour or weekly bucket).
struct UsageWindow: Equatable, Sendable {
    let usedPercent: Double
    let windowMinutes: Int
    let resetsAt: Date
}

/// A provider's current usage snapshot. `short` is the rolling 5-hour window
/// (Codex "primary"), `long` the weekly window (Codex "secondary").
struct ProviderUsage: Equatable, Sendable {
    let source: AgentSource
    let plan: String?
    let short: UsageWindow?
    let long: UsageWindow?
    /// When this reading was recorded (token_count event time) — lets the UI
    /// flag stale data if the provider hasn't run recently.
    let snapshotAt: Date
}

/// Grok's weekly quota — one pool shared by Grok Build and Grok Bot. Read
/// passively from local files (see `UsageCollector.grokUsage`).
struct GrokUsage: Equatable, Sendable {
    /// 0…100 — how much of this week's quota is used.
    let usedPercent: Double
    /// When the weekly window resets; nil once the reading's period has ended
    /// (a new period has begun whose reset time isn't known yet).
    let resetsAt: Date?
    /// Plan label. From `UsageCollector.grokUsage` it's fixed: the CLI log's
    /// `subscriptionTier` ("SuperGrok Plus") when present, else Grok Bot's
    /// `unifiedPlanName` ("Super"). A single-source parse carries its own.
    let plan: String?
    /// When the reading was taken — not when we read the file.
    let readAt: Date
}

enum ClaudeUsageError: Error, Equatable, Sendable {
    case missingToken, invalidToken, permissionDenied, rateLimited, missingWindows, network
    case httpStatus(Int)

    var message: String {
        switch self {
        case .missingToken: "CC · 尚未授权，请重新登录"
        case .invalidToken: "CC · 授权已失效，请重新登录"
        case .permissionDenied: "CC · 当前凭证无访问权限，请用新账号重新授权"
        case .rateLimited: "CC · 用量查询受限，稍后自动重试"
        case .missingWindows: "CC · 服务未返回用量数据，稍后重试"
        case .network: "CC · 暂时无法连接，稍后自动重试"
        case .httpStatus(let code): "CC · 用量请求失败（HTTP \(code)）"
        }
    }

    var invalidatesPreviousUsage: Bool {
        switch self {
        case .missingToken, .invalidToken, .permissionDenied: true
        default: false
        }
    }
}

/// Reads Codex's rate-limit usage from the newest rollout file. Codex logs a
/// `token_count` event whose `payload.rate_limits` carries the 5-hour
/// (`primary`) and weekly (`secondary`) windows with `used_percent` +
/// `resets_at`, plus `plan_type`. Claude Code keeps no equivalent local data.
struct UsageCollector: Sendable {
    let sessionsDir: URL

    static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "AgentStatusBoard", category: "usage")

    init(sessionsDir: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".codex/sessions")) {
        self.sessionsDir = sessionsDir
    }

    func codexUsage() -> ProviderUsage? {
        guard let rollout = latestRollout() else { return nil }
        return lastRateLimits(in: rollout)
    }

    // MARK: newest rollout

    /// The most-recently-modified rollout anywhere under sessions/. Picking by
    /// mtime (not folder date) correctly follows a long-running session whose
    /// file lives in an older day folder but is still being appended to.
    private func latestRollout() -> URL? {
        let fm = FileManager.default
        guard let en = fm.enumerator(
            at: sessionsDir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]) else { return nil }

        var best: (url: URL, date: Date)?
        for case let url as URL in en {
            let name = url.lastPathComponent
            guard name.hasPrefix("rollout-"), url.pathExtension == "jsonl" else { continue }
            let m = (try? url.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate) ?? .distantPast
            if best == nil || m > best!.date { best = (url, m) }
        }
        return best?.url
    }

    // MARK: parse

    private func lastRateLimits(in url: URL) -> ProviderUsage? {
        guard let data = readTail(url, maxBytes: 512 * 1024),
              let text = String(data: data, encoding: .utf8) else { return nil }

        for line in text.split(separator: "\n").reversed() {
            guard line.contains("rate_limits"), line.contains("used_percent"),
                  let d = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let payload = obj["payload"] as? [String: Any],
                  (payload["type"] as? String) == "token_count",
                  let rl = payload["rate_limits"] as? [String: Any] else { continue }

            func window(_ key: String) -> UsageWindow? {
                guard let w = rl[key] as? [String: Any],
                      let pct = (w["used_percent"] as? NSNumber)?.doubleValue,
                      let mins = (w["window_minutes"] as? NSNumber)?.intValue,
                      let reset = (w["resets_at"] as? NSNumber)?.doubleValue else { return nil }
                return UsageWindow(usedPercent: pct, windowMinutes: mins,
                                   resetsAt: Date(timeIntervalSince1970: reset))
            }

            let ts = (obj["timestamp"] as? String).flatMap(Self.parseTimestamp) ?? Date()
            return ProviderUsage(
                source: .codex,
                plan: rl["plan_type"] as? String,
                short: window("primary"),
                long: window("secondary"),
                snapshotAt: ts
            )
        }
        return nil
    }

    private func readTail(_ url: URL, maxBytes: Int) -> Data? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        let start = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        try? h.seek(toOffset: start)
        return try? h.readToEnd()
    }

    private static func parseTimestamp(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime]
        return f2.date(from: s)
    }

    // MARK: Claude Code (live, via unified rate-limit response headers)

    /// Claude Code keeps no local usage cache, and its /api/oauth/usage needs a
    /// broader scope than a setup-token grants. But the 5-hour and weekly
    /// utilization come back as `anthropic-ratelimit-unified-*` headers on any
    /// inference call — which an inference-scoped token CAN make. So we send a
    /// max_tokens:1 ping to /v1/messages (negligible cost) and read the headers.
    /// Token: ~/.agent-status-board/cc-token.json (from `claude setup-token`).
    func claudeUsage() async -> Result<ProviderUsage, ClaudeUsageError> {
        guard let token = claudeToken() else { return .failure(.missingToken) }
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = Data(#"{"model":"claude-haiku-4-5-20251001","max_tokens":1,"messages":[{"role":"user","content":"."}]}"#.utf8)

        guard let (_, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse else {
            Self.log.error("CC usage: network request failed")
            return .failure(.network)
        }
        let result = Self.claudeUsageResponse(http, plan: claudePlan())
        if case .failure = result {
            Self.log.error("CC usage: HTTP \(http.statusCode, privacy: .public), usage unavailable")
        }
        return result
    }

    static func claudeUsageResponse(_ http: HTTPURLResponse, plan: String? = nil,
                                    now: Date = Date()) -> Result<ProviderUsage, ClaudeUsageError> {
        if http.statusCode == 401 { return .failure(.invalidToken) }
        if http.statusCode == 403 { return .failure(.permissionDenied) }
        guard (200..<300).contains(http.statusCode) || http.statusCode == 429 else {
            return .failure(.httpStatus(http.statusCode))
        }

        func window(_ tag: String, _ minutes: Int) -> UsageWindow? {
            guard let util = http.value(forHTTPHeaderField: "anthropic-ratelimit-unified-\(tag)-utilization").flatMap(Double.init),
                  let reset = http.value(forHTTPHeaderField: "anthropic-ratelimit-unified-\(tag)-reset").flatMap(Double.init),
                  util.isFinite, util >= 0, reset.isFinite, reset > 0
            else { return nil }
            return UsageWindow(usedPercent: util * 100, windowMinutes: minutes,
                               resetsAt: Date(timeIntervalSince1970: reset))
        }

        let short = window("5h", 300)
        let long = window("7d", 10080)
        guard short != nil || long != nil else {
            return .failure(http.statusCode == 429 ? .rateLimited : .missingWindows)
        }
        return .success(ProviderUsage(source: .claudeCode, plan: plan,
                                      short: short, long: long, snapshotAt: now))
    }

    private func claudeToken() -> String? {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".agent-status-board/cc-token.json")
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let t = (obj["token"] as? String) ?? (obj["access_token"] as? String)
        return (t?.isEmpty == false) ? t : nil
    }

    /// Best-effort plan label from Claude Code's own config (e.g. "claude_max").
    private func claudePlan() -> String? {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude.json")
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oa = obj["oauthAccount"] as? [String: Any] else { return nil }
        return oa["organizationType"] as? String
    }

    // MARK: Codex (live, via the ChatGPT backend usage endpoint)

    /// Codex's live usage — a free GET to the ChatGPT backend that its own CLI
    /// uses (`/backend-api/wham/usage`), authed with the chatgpt-mode token in
    /// ~/.codex/auth.json. Far more accurate than the rollout snapshot, which
    /// only updates when Codex runs. Returns nil on any failure (caller then
    /// falls back to the local snapshot).
    func codexUsageLive() async -> ProviderUsage? {
        guard let (token, account) = codexAuth() else {
            Self.log.error("codex live: no auth token"); return nil
        }
        var req = URLRequest(url: URL(string: "https://chatgpt.com/backend-api/wham/usage")!)
        req.timeoutInterval = 15
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if !account.isEmpty { req.setValue(account, forHTTPHeaderField: "chatgpt-account-id") }
        req.setValue("codex_cli_rs", forHTTPHeaderField: "User-Agent")

        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse else {
            Self.log.error("codex live: request failed (network/proxy)"); return nil
        }
        guard http.statusCode == 200 else {
            Self.log.error("codex live: HTTP \(http.statusCode, privacy: .public)"); return nil
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            Self.log.error("codex live: bad JSON body"); return nil
        }

        let rl = obj["rate_limit"] as? [String: Any]
        func window(_ key: String) -> UsageWindow? {
            guard let w = rl?[key] as? [String: Any],
                  let pct = (w["used_percent"] as? NSNumber)?.doubleValue,
                  let secs = (w["limit_window_seconds"] as? NSNumber)?.intValue,
                  let reset = (w["reset_at"] as? NSNumber)?.doubleValue else { return nil }
            return UsageWindow(usedPercent: pct, windowMinutes: secs / 60,
                               resetsAt: Date(timeIntervalSince1970: reset))
        }
        let short = window("primary_window")
        let long = window("secondary_window")
        guard short != nil || long != nil else { Self.log.error("codex live: no windows parsed"); return nil }
        Self.log.info("codex live OK: 5h used \(Int(short?.usedPercent ?? -1), privacy: .public)%, weekly used \(Int(long?.usedPercent ?? -1), privacy: .public)%")
        return ProviderUsage(source: .codex, plan: obj["plan_type"] as? String,
                             short: short, long: long, snapshotAt: Date())
    }

    private func codexAuth() -> (token: String, account: String)? {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/auth.json")
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tokens = obj["tokens"] as? [String: Any],
              let token = tokens["access_token"] as? String, !token.isEmpty else { return nil }
        return (token, (tokens["account_id"] as? String) ?? "")
    }
}

// MARK: Grok (passive: Grok Bot's cache → the grok CLI log)

extension UsageCollector {
    static let grokBotCacheDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Grok Bot/sand-client-persistence")
    static let grokLogURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".grok/logs/unified.jsonl")
    static let grokBillingMessage = "billing: fetched credits config"

    /// Grok's weekly usage from local files ONLY — never starts a grok process
    /// and never touches the network. Two sources:
    ///  1. Grok Bot's own cache (`…weekly-usage.cache`): a precise percentage,
    ///     refreshed while Grok Bot runs;
    ///  2. the grok CLI log's last `billing: fetched credits config` line: an
    ///     integer percentage (rounded up), written only when an interactive CLI starts.
    /// Which reading supplies the number: `pickGrokReading`. The plan label is
    /// fixed whichever source that is — the log's full tier name ("SuperGrok
    /// Plus") when it has one, else Grok Bot's ("Super") — so it never flips.
    /// A reading whose reset time has passed belongs to a finished period: a new
    /// week has begun, so used is 0 and the reset unknown.
    static func grokUsage(botCacheDir: URL = grokBotCacheDir, logURL: URL = grokLogURL,
                          now: Date = Date()) -> GrokUsage? {
        let bot = grokBotCacheReading(in: botCacheDir)
        let log = grokLogReading(at: logURL)
        guard let reading = pickGrokReading(bot: bot, log: log) else { return nil }
        let plan = log?.plan ?? bot?.plan
        if let reset = reading.resetsAt, reset <= now {
            return GrokUsage(usedPercent: 0, resetsAt: nil, plan: plan, readAt: reading.readAt)
        }
        return GrokUsage(usedPercent: reading.usedPercent, resetsAt: reading.resetsAt,
                         plan: plan, readAt: reading.readAt)
    }

    /// Whose numbers to show when both sources are readable: normally the more
    /// recent reading (a tie keeps Grok Bot). The exception is a newer CLI log
    /// that merely confirms Grok Bot's figure for the same week, i.e.
    /// `ceil(bot) == log` — the log rounds up (0.32% is logged as 1%), and a log
    /// without the field means 0%, so Grok Bot must be 0 too. Grok Bot's precise
    /// percentage is then still right; it's dated by the log's newer reading.
    /// A log that disagrees means Grok Bot's cache fell behind → the log.
    private static func pickGrokReading(bot: GrokUsage?, log: GrokUsage?) -> GrokUsage? {
        guard let bot else { return log }
        guard let log else { return bot }
        guard log.readAt > bot.readAt else { return bot }
        if sameGrokPeriod(bot, log), bot.usedPercent.rounded(.up) == log.usedPercent {
            return GrokUsage(usedPercent: bot.usedPercent, resetsAt: log.resetsAt,
                             plan: log.plan, readAt: log.readAt)
        }
        return log
    }

    /// Two readings of the same weekly period: both resets known and under an
    /// hour apart. An unknown reset can't be matched, so it counts as different.
    private static func sameGrokPeriod(_ a: GrokUsage, _ b: GrokUsage) -> Bool {
        guard let ra = a.resetsAt, let rb = b.resetsAt else { return false }
        return abs(ra.timeIntervalSince(rb)) < 3600
    }

    /// The newest weekly-usage reading in Grok Bot's persistence directory. File
    /// names are the key in lowercase unpadded base32 (optionally `.blob`
    /// suffixed); the key we want ends in `.weekly-usage.cache`.
    static func grokBotCacheReading(in dir: URL) -> GrokUsage? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return nil }
        var newest: GrokUsage?
        for name in names {
            guard let key = grokBotKey(fromFileName: name), key.hasSuffix(".weekly-usage.cache"),
                  let data = try? Data(contentsOf: dir.appendingPathComponent(name)),
                  let reading = parseGrokBotWeeklyUsage(data) else { continue }
            if newest.map({ reading.readAt > $0.readAt }) ?? true { newest = reading }
        }
        return newest
    }

    /// A Grok Bot persistence file name back to its key: drop an optional
    /// `.blob`, then RFC 4648 base32 (case-insensitive, `=` padding optional).
    /// Nil for anything that isn't base32 of UTF-8 text.
    static func grokBotKey(fromFileName name: String) -> String? {
        let stem = name.hasSuffix(".blob") ? String(name.dropLast(5)) : name
        guard !stem.isEmpty else { return nil }
        var bytes: [UInt8] = []
        var buffer: UInt32 = 0
        var bits = 0
        for ch in stem.utf8 {
            let value: UInt8
            switch ch {
            case UInt8(ascii: "a")...UInt8(ascii: "z"): value = ch - UInt8(ascii: "a")
            case UInt8(ascii: "A")...UInt8(ascii: "Z"): value = ch - UInt8(ascii: "A")
            case UInt8(ascii: "2")...UInt8(ascii: "7"): value = ch - UInt8(ascii: "2") + 26
            case UInt8(ascii: "="): continue
            default: return nil
            }
            buffer = (buffer << 5) | UInt32(value)
            bits += 5
            if bits >= 8 {
                bits -= 8
                bytes.append(UInt8((buffer >> UInt32(bits)) & 0xff))
                buffer &= (1 << UInt32(bits)) - 1
            }
        }
        return String(bytes: bytes, encoding: .utf8)
    }

    /// A Grok Bot `weekly-usage.cache` blob → reading. Shape (schemaVersion 3):
    /// `{"value":{"reading":{"usage":{"percentUsed":0.31,"nextResetMs":…,
    /// "unifiedPlanName":"Super",…},"readAtMs":…}}}`; percentUsed is 0–100.
    static func parseGrokBotWeeklyUsage(_ data: Data) -> GrokUsage? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let value = obj["value"] as? [String: Any],
              let reading = value["reading"] as? [String: Any],
              let usage = reading["usage"] as? [String: Any],
              let used = (usage["percentUsed"] as? NSNumber)?.doubleValue, used.isFinite,
              let readMs = (reading["readAtMs"] as? NSNumber)?.doubleValue, readMs.isFinite, readMs > 0
        else { return nil }
        let resetMs = (usage["nextResetMs"] as? NSNumber)?.doubleValue
        return GrokUsage(
            usedPercent: min(100, max(0, used)),
            resetsAt: resetMs.flatMap { $0.isFinite && $0 > 0 ? Date(timeIntervalSince1970: $0 / 1000) : nil },
            plan: (usage["unifiedPlanName"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            readAt: Date(timeIntervalSince1970: readMs / 1000)
        )
    }

    /// The grok CLI log's most recent `billing: fetched credits config` line,
    /// scanned backwards from the end so the whole log is never loaded.
    static func grokLogReading(at url: URL) -> GrokUsage? {
        lastLine(in: url, containing: grokBillingMessage, parse: parseGrokBillingLine)
    }

    /// One `billing: fetched credits config` log line → reading. `ts` is when it
    /// was read; `ctx.config.creditUsagePercent` the used % (an integer, rounded
    /// up — and OMITTED when usage is 0, so a missing field means 0%);
    /// `ctx.config.currentPeriod.end` the reset; `ctx.subscriptionTier` the plan.
    static func parseGrokBillingLine(_ data: Data) -> GrokUsage? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (obj["msg"] as? String) == grokBillingMessage,
              let readAt = (obj["ts"] as? String).flatMap(parseTimestamp),
              let ctx = obj["ctx"] as? [String: Any],
              let config = ctx["config"] as? [String: Any] else { return nil }
        let raw = config["creditUsagePercent"]
        let used: Double
        if raw == nil || raw is NSNull {
            used = 0                                    // omitted at 0% usage
        } else if let n = raw as? NSNumber, n.doubleValue.isFinite {
            used = n.doubleValue
        } else {
            return nil                                  // present but not a number
        }
        let period = config["currentPeriod"] as? [String: Any]
        let end = (period?["end"] as? String) ?? (config["billingPeriodEnd"] as? String)
        return GrokUsage(
            usedPercent: min(100, max(0, used)),
            resetsAt: end.flatMap(parseTimestamp),
            plan: (ctx["subscriptionTier"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            readAt: readAt
        )
    }

    /// The last line of `url` containing `needle` that `parse` accepts, found by
    /// reading backwards from the end in `chunkSize` steps (at most `maxBytes`),
    /// so a large log is never loaded whole. A match that doesn't parse — e.g.
    /// a line still being written — is skipped in favour of the one before it.
    static func lastLine<T>(in url: URL, containing needle: String,
                            chunkSize: Int = 128 * 1024, maxBytes: Int = 4 * 1024 * 1024,
                            parse: (Data) -> T?) -> T? {
        guard chunkSize > 0, let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        guard var end = try? h.seekToEnd() else { return nil }
        let needleData = Data(needle.utf8)
        var carry = Data()     // a line's tail whose start lies in the part not yet read
        var scanned = 0
        while end > 0, scanned < maxBytes {
            let start = end > UInt64(chunkSize) ? end - UInt64(chunkSize) : 0
            guard (try? h.seek(toOffset: start)) != nil,
                  let chunk = try? h.read(upToCount: Int(end - start)) else { return nil }
            scanned += chunk.count
            var lines = (chunk + carry).split(separator: 0x0a, omittingEmptySubsequences: false)
            // Until the start of the file, the first piece began in the previous
            // chunk — carry it into the next read instead of parsing half a line.
            carry = (start > 0 && !lines.isEmpty) ? Data(lines.removeFirst()) : Data()
            for line in lines.reversed() where line.range(of: needleData) != nil {
                if let value = parse(Data(line)) { return value }
            }
            end = start
        }
        return nil
    }
}
