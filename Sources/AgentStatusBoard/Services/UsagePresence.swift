import Foundation

/// Tracks when an installed provider last supplied usage, independently of its displayed balance.
struct UsagePresence {
    static let inactivityInterval: TimeInterval = 3 * 24 * 3600
    private static let writeInterval: TimeInterval = 3600

    private struct Record: Codable, Equatable {
        var firstSeen: Date?
        var lastReading: Date?
    }

    private let fileURL: URL?
    private var records: [String: Record]
    private var savedRecords: [String: Record]

    init(fileURL: URL?) {
        self.fileURL = fileURL
        if let fileURL, let data = try? Data(contentsOf: fileURL),
           let saved = try? JSONDecoder().decode([String: Record].self, from: data) {
            records = saved
        } else {
            records = [:]
        }
        savedRecords = records
    }

    mutating func recordReading(for source: AgentSource, at time: Date, now: Date) {
        let key = source.rawValue
        let reading = min(time, now)
        if let last = records[key]?.lastReading, last <= now, reading <= last { return }
        records[key, default: Record()].lastReading = reading
        saveIfNeeded(now: now)
    }

    mutating func shownSources(available: Set<AgentSource>, tasks: [AgentTask], now: Date) -> Set<AgentSource> {
        var discoveredProvider = false
        for source in available where records[source.rawValue]?.firstSeen == nil {
            records[source.rawValue, default: Record()].firstSeen = now
            discoveredProvider = true
        }
        if discoveredProvider { saveIfNeeded(now: now) }

        let activityCutoff = now.addingTimeInterval(-Self.inactivityInterval)
        // After restart, the stored reading can lag by one write interval.
        let usageCutoff = activityCutoff.addingTimeInterval(-Self.writeInterval)
        let recentlyActive = Set(tasks.lazy.filter {
            $0.lastActivityAt != .distantPast && $0.lastActivityAt >= activityCutoff
        }.map(\.source))
        return available.filter { source in
            let record = records[source.rawValue]
            let lastSeen = min(record?.lastReading ?? record?.firstSeen ?? now, now)
            return lastSeen >= usageCutoff || recentlyActive.contains(source)
        }
    }

    private mutating func saveIfNeeded(now: Date) {
        guard let fileURL else { return }
        var pending = savedRecords
        for (key, record) in records {
            var saved = savedRecords[key] ?? Record()
            saved.firstSeen = record.firstSeen
            // A future timestamp on disk must not block a clock correction.
            if let reading = record.lastReading, reading <= now,
               saved.lastReading.map({ $0 > now || reading.timeIntervalSince($0) > Self.writeInterval }) ?? true {
                saved.lastReading = reading
            }
            pending[key] = saved
        }
        guard pending != savedRecords else { return }

        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try JSONEncoder().encode(pending).write(to: fileURL, options: .atomic)
            savedRecords = pending
        } catch {
            // Keep using the in-memory timestamps if the file is unavailable.
        }
    }
}
