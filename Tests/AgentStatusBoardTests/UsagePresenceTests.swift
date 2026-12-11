import Foundation
import Testing
@testable import AgentStatusBoard

private let referenceTime = Date(timeIntervalSince1970: 1_796_958_000)
private let threeDays: TimeInterval = 3 * 86_400
private let oneHour: TimeInterval = 3600
private let usageTimeout = threeDays + oneHour
private let providers: [AgentSource] = [.codex, .claudeCode, .grok, .antigravity]

private struct UsagePresenceFixture {
    let directory: URL
    var file: URL { directory.appendingPathComponent("usage-seen.json") }

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("asb-usage-seen-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }

    func writeCodexRollout(_ lines: [String]) throws {
        try Data(lines.joined(separator: "\n").utf8).write(to: directory.appendingPathComponent("rollout-fixture.jsonl"))
    }
}

private func session(_ source: AgentSource, at time: Date) -> AgentTask {
    AgentTask(id: "\(source.rawValue)-\(time.timeIntervalSince1970)", source: source, title: "Fixture",
              workspace: nil, status: .done, lastActivityAt: time, summary: "", evidence: "fixture")
}

private func codexTokenCount(timestamp: String?, used: Int) -> String {
    let timestampField = timestamp.map { #""timestamp":"\#($0)","# } ?? ""
    return #"{\#(timestampField)"payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":\#(used),"window_minutes":300,"resets_at":1796100000}}}}"#
}

@Test(arguments: providers)
func staleUsageWithoutRecentSessionsIsHidden(source: AgentSource) throws {
    let fixture = try UsagePresenceFixture()
    defer { fixture.remove() }
    var presence = UsagePresence(fileURL: fixture.file)
    let old = referenceTime.addingTimeInterval(-usageTimeout - 1)
    presence.recordReading(for: source, at: old, now: referenceTime)

    #expect(presence.shownSources(available: [source], tasks: [], now: referenceTime).isEmpty)
    let oldSession = referenceTime.addingTimeInterval(-threeDays - 1)
    let tasks = [session(source, at: oldSession), session(source, at: .distantPast), session(.automation, at: referenceTime)]
    #expect(presence.shownSources(available: [source], tasks: tasks, now: referenceTime).isEmpty)
}

@Test func recentCompletedSessionKeepsProviderVisibleWithStaleUsage() throws {
    let fixture = try UsagePresenceFixture()
    defer { fixture.remove() }
    var presence = UsagePresence(fileURL: fixture.file)
    let old = referenceTime.addingTimeInterval(-usageTimeout - 1)
    presence.recordReading(for: .claudeCode, at: old, now: referenceTime)
    let tasks = [session(.claudeCode, at: referenceTime.addingTimeInterval(-threeDays)), session(.claudeCode, at: old)]

    #expect(presence.shownSources(available: [.claudeCode], tasks: tasks, now: referenceTime) == [.claudeCode])
}

@Test func readingAtGraceBoundaryKeepsProviderVisible() throws {
    let fixture = try UsagePresenceFixture()
    defer { fixture.remove() }
    var presence = UsagePresence(fileURL: fixture.file)
    presence.recordReading(for: .grok, at: referenceTime.addingTimeInterval(-usageTimeout), now: referenceTime)

    #expect(presence.shownSources(available: [.grok], tasks: [], now: referenceTime) == [.grok])
}

@Test func firstSeenPersistsAndAgesOutWithoutAnyReading() throws {
    let fixture = try UsagePresenceFixture()
    defer { fixture.remove() }
    var presence = UsagePresence(fileURL: fixture.file)
    #expect(presence.shownSources(available: [], tasks: [], now: referenceTime).isEmpty)
    #expect(!FileManager.default.fileExists(atPath: fixture.file.path))
    #expect(presence.shownSources(available: [.claudeCode], tasks: [], now: referenceTime) == [.claudeCode])

    var reopened = UsagePresence(fileURL: fixture.file)
    let graceBoundary = referenceTime.addingTimeInterval(usageTimeout)
    let afterGrace = graceBoundary.addingTimeInterval(1)
    #expect(reopened.shownSources(available: [.claudeCode], tasks: [], now: graceBoundary) == [.claudeCode])
    #expect(reopened.shownSources(available: [.claudeCode], tasks: [], now: afterGrace).isEmpty)
}

@Test func firstCodexRolloutUsesItsOldReadingTimeInsteadOfFirstSeen() throws {
    let fixture = try UsagePresenceFixture()
    defer { fixture.remove() }
    try fixture.writeCodexRollout([codexTokenCount(timestamp: "2026-12-01T00:00:00Z", used: 17)])
    let reading = try #require(UsageCollector(sessionsDir: fixture.directory).codexUsage())
    #expect(reading.snapshotAt == Date(timeIntervalSince1970: 1_796_083_200))

    var presence = UsagePresence(fileURL: fixture.file)
    #expect(presence.shownSources(available: [.codex], tasks: [], now: referenceTime) == [.codex])
    presence.recordReading(for: .codex, at: reading.snapshotAt, now: referenceTime)
    #expect(presence.shownSources(available: [.codex], tasks: [], now: referenceTime).isEmpty)

    var reopened = UsagePresence(fileURL: fixture.file)
    #expect(reopened.shownSources(available: [.codex], tasks: [], now: referenceTime).isEmpty)
}

@Test func codexFallbackSkipsNewerLineWithoutTimestamp() throws {
    let fixture = try UsagePresenceFixture()
    defer { fixture.remove() }
    try fixture.writeCodexRollout([
        codexTokenCount(timestamp: "2026-12-01T00:00:00.125Z", used: 17),
        codexTokenCount(timestamp: nil, used: 90)
    ])

    let reading = try #require(UsageCollector(sessionsDir: fixture.directory).codexUsage())
    #expect(reading.snapshotAt == Date(timeIntervalSince1970: 1_796_083_200.125))
    #expect(reading.short?.usedPercent == 17)
}

@Test func codexFallbackReturnsNilWhenAllTimestampsAreInvalid() throws {
    let fixture = try UsagePresenceFixture()
    defer { fixture.remove() }
    try fixture.writeCodexRollout([codexTokenCount(timestamp: "not a date", used: 17)])

    #expect(UsageCollector(sessionsDir: fixture.directory).codexUsage() == nil)
}

@Test func hiddenProviderReturnsWithEitherNewReadingOrNewSession() throws {
    let fixture = try UsagePresenceFixture()
    defer { fixture.remove() }
    var presence = UsagePresence(fileURL: fixture.file)
    let available: Set<AgentSource> = [.codex, .antigravity]
    let old = referenceTime.addingTimeInterval(-usageTimeout - 1)
    presence.recordReading(for: .codex, at: old, now: referenceTime)
    presence.recordReading(for: .antigravity, at: old, now: referenceTime)
    #expect(presence.shownSources(available: available, tasks: [], now: referenceTime).isEmpty)

    let newSession = session(.antigravity, at: referenceTime)
    #expect(presence.shownSources(available: available, tasks: [newSession], now: referenceTime) == [.antigravity])
    presence.recordReading(for: .codex, at: referenceTime, now: referenceTime)
    #expect(presence.shownSources(available: available, tasks: [], now: referenceTime) == [.codex])
    #expect(presence.shownSources(available: [], tasks: [newSession], now: referenceTime).isEmpty)
}

@Test func lastReadingNeverRegressesAndWritesOnlyAfterMoreThanOneHour() throws {
    let fixture = try UsagePresenceFixture()
    defer { fixture.remove() }
    var presence = UsagePresence(fileURL: fixture.file)
    let available: Set<AgentSource> = [.codex]
    #expect(presence.shownSources(available: available, tasks: [], now: referenceTime) == available)
    presence.recordReading(for: .codex, at: referenceTime, now: referenceTime)

    let marker = referenceTime.addingTimeInterval(-100)
    try FileManager.default.setAttributes([.modificationDate: marker], ofItemAtPath: fixture.file.path)
    let withinHour = referenceTime.addingTimeInterval(oneHour)
    presence.recordReading(for: .codex, at: withinHour, now: withinHour)
    presence.recordReading(for: .codex, at: referenceTime.addingTimeInterval(60), now: withinHour)
    let attributes = try FileManager.default.attributesOfItem(atPath: fixture.file.path)
    #expect(attributes[.modificationDate] as? Date == marker)

    let memoryBoundary = withinHour.addingTimeInterval(usageTimeout)
    #expect(presence.shownSources(available: available, tasks: [], now: memoryBoundary) == available)
    var reopened = UsagePresence(fileURL: fixture.file)
    let savedBoundary = withinHour.addingTimeInterval(threeDays)
    #expect(reopened.shownSources(available: available, tasks: [], now: savedBoundary) == available)
    #expect(reopened.shownSources(available: available, tasks: [], now: savedBoundary.addingTimeInterval(1)).isEmpty)

    let beyondHour = withinHour.addingTimeInterval(1)
    presence.recordReading(for: .codex, at: beyondHour, now: beyondHour)
    presence.recordReading(for: .codex, at: referenceTime, now: beyondHour)
    reopened = UsagePresence(fileURL: fixture.file)
    let diskBoundary = beyondHour.addingTimeInterval(usageTimeout)
    #expect(reopened.shownSources(available: available, tasks: [], now: diskBoundary) == available)
    #expect(reopened.shownSources(available: available, tasks: [], now: diskBoundary.addingTimeInterval(1)).isEmpty)
}

@Test func futureReadingIsClampedAndLaterNormalReadingCanReplaceIt() throws {
    let fixture = try UsagePresenceFixture()
    defer { fixture.remove() }
    var presence = UsagePresence(fileURL: fixture.file)
    let available: Set<AgentSource> = [.codex]
    let future = referenceTime.addingTimeInterval(2 * usageTimeout)
    presence.recordReading(for: .codex, at: future, now: referenceTime)

    var clampedOnly = UsagePresence(fileURL: fixture.file)
    let afterClampedExpires = referenceTime.addingTimeInterval(usageTimeout + 1)
    #expect(clampedOnly.shownSources(available: available, tasks: [], now: afterClampedExpires).isEmpty)

    let normal = referenceTime.addingTimeInterval(oneHour + 1)
    presence.recordReading(for: .codex, at: normal, now: normal)
    var reopened = UsagePresence(fileURL: fixture.file)
    let boundary = normal.addingTimeInterval(usageTimeout)
    #expect(reopened.shownSources(available: available, tasks: [], now: boundary) == available)
    #expect(reopened.shownSources(available: available, tasks: [], now: boundary.addingTimeInterval(1)).isEmpty)
}

@Test func normalReadingReplacesFutureValueOnDiskAfterClockMovesBack() throws {
    let fixture = try UsagePresenceFixture()
    defer { fixture.remove() }
    var fastClock = UsagePresence(fileURL: fixture.file)
    let available: Set<AgentSource> = [.grok]
    let ahead = referenceTime.addingTimeInterval(2 * usageTimeout)
    fastClock.recordReading(for: .grok, at: ahead, now: ahead)

    var presence = UsagePresence(fileURL: fixture.file)
    #expect(presence.shownSources(available: available, tasks: [], now: referenceTime) == available)
    let normal = referenceTime.addingTimeInterval(-oneHour)
    presence.recordReading(for: .grok, at: normal, now: referenceTime)

    var reopened = UsagePresence(fileURL: fixture.file)
    let boundary = normal.addingTimeInterval(usageTimeout)
    #expect(reopened.shownSources(available: available, tasks: [], now: boundary) == available)
    #expect(reopened.shownSources(available: available, tasks: [], now: boundary.addingTimeInterval(1)).isEmpty)
}

@Test(arguments: [false, true])
func missingOrCorruptFileStartsFirstSeenAtDiscovery(corrupt: Bool) throws {
    let fixture = try UsagePresenceFixture()
    defer { fixture.remove() }
    if corrupt { try Data("{invalid json".utf8).write(to: fixture.file) }
    var presence = UsagePresence(fileURL: fixture.file)
    let available = Set(providers)
    #expect(presence.shownSources(available: available, tasks: [], now: referenceTime) == available)

    var reopened = UsagePresence(fileURL: fixture.file)
    let cutoff = referenceTime.addingTimeInterval(usageTimeout + 1)
    #expect(reopened.shownSources(available: available, tasks: [], now: cutoff).isEmpty)
}

@Test func unwritableFileStillUsesInMemoryTimestamps() throws {
    let fixture = try UsagePresenceFixture()
    defer { fixture.remove() }
    try FileManager.default.createDirectory(at: fixture.file, withIntermediateDirectories: false)
    var presence = UsagePresence(fileURL: fixture.file)
    let available: Set<AgentSource> = [.grok]
    #expect(presence.shownSources(available: available, tasks: [], now: referenceTime) == available)

    let later = referenceTime.addingTimeInterval(usageTimeout + 1)
    #expect(presence.shownSources(available: available, tasks: [], now: later).isEmpty)
    presence.recordReading(for: .grok, at: later, now: later)
    #expect(presence.shownSources(available: available, tasks: [], now: later) == available)
}

@Test @MainActor func boardStoreRecordsSuccessfulAntigravityUsageAtItsReadTime() async throws {
    let fixture = try UsagePresenceFixture()
    defer { fixture.remove() }
    let reader = AntigravityUsageReader {
        .exited(status: 0, output: "Gemini Models\tWeekly Limit Remaining\t25%\t")
    }
    let store = BoardStore(collectors: [], updateChecker: UpdateChecker(runtimeDirectory: fixture.directory),
                           antigravityUsageReader: reader, usagePresenceURL: fixture.file)
    await store.refreshAntigravityUsageIfDue(now: referenceTime)
    #expect(store.antigravityUsage?.readAt == referenceTime)

    var reopened = UsagePresence(fileURL: fixture.file)
    let afterReadingExpired = referenceTime.addingTimeInterval(usageTimeout + 1)
    #expect(reopened.shownSources(available: [.antigravity], tasks: [], now: afterReadingExpired).isEmpty)
}
