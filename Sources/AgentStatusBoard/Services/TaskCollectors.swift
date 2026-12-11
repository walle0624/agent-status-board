import Foundation

/// A source of agent tasks. Implemented by SessionEventCollector (event-driven
/// hook state) and CodexRunningCollector (rollout-mtime running heuristic).
protocol TaskCollecting: Sendable {
    func collect(now: Date) async -> [AgentTask]
}

extension JSONDecoder.DateDecodingStrategy {
    static let iso8601WithFractionalSeconds = custom { decoder in
        let container = try decoder.singleValueContainer()
        let value = try container.decode(String.self)

        if let date = ISO8601Parsing.date(from: value) {
            return date
        }

        throw DecodingError.dataCorruptedError(
            in: container,
            debugDescription: "Invalid ISO8601 date: \(value)"
        )
    }
}

/// ISO 8601 internet date-time parsing: with fractional seconds first, then
/// whole seconds. The two formatters are built once and reused — building an
/// `ISO8601DateFormatter` is the expensive (ICU) part, and doing it twice per
/// value made decoding every hook record dominate the refresh. They're used
/// under a lock, so this is safe from any thread.
enum ISO8601Parsing {
    static func date(from string: String) -> Date? {
        shared.date(from: string)
    }

    private static let shared = Formatters()

    private final class Formatters: @unchecked Sendable {
        private let lock = NSLock()
        private let fractional: ISO8601DateFormatter = {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return f
        }()
        private let plain: ISO8601DateFormatter = {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime]
            return f
        }()

        func date(from string: String) -> Date? {
            lock.withLock { fractional.date(from: string) ?? plain.date(from: string) }
        }
    }
}
