import Darwin
import Foundation

struct AntigravityUsage: Equatable, Sendable {
    struct Window: Equatable, Sendable {
        let remainingPercent: Double
        let resetsAt: Date?

        var usedPercent: Double { 100 - remainingPercent }
    }

    struct ModelUsage: Equatable, Sendable {
        var fiveHour: Window?
        var weekly: Window?

        var peakUsedPercent: Double { max(fiveHour?.usedPercent ?? 0, weekly?.usedPercent ?? 0) }
    }

    var gemini = ModelUsage()
    var claudeGPT = ModelUsage()
    let readAt: Date

    var ballWindow: Window? { gemini.fiveHour ?? gemini.weekly }

    static func parse(_ output: String, now: Date) -> AntigravityUsage? {
        let fractional = Date.ISO8601FormatStyle(timeZoneSeparator: .colon, includingFractionalSeconds: true)
        let wholeSeconds = Date.ISO8601FormatStyle(timeZoneSeparator: .colon)
        var usage = AntigravityUsage(readAt: now)
        for line in output.split(whereSeparator: \.isNewline) {
            let columns = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard columns.count == 4, columns[2].last == "%",
                  let remaining = Double(columns[2].dropLast()), (0...100).contains(remaining) else { continue }
            let reset = String(columns[3])
            let resetsAt = (try? fractional.parse(reset)) ?? (try? wholeSeconds.parse(reset))
            guard reset.isEmpty || resetsAt != nil else { continue }
            let window = Window(remainingPercent: remaining, resetsAt: resetsAt)
            switch (columns[0], columns[1]) {
            case ("Gemini Models", "Five Hour Limit Remaining"): usage.gemini.fiveHour = window
            case ("Gemini Models", "Weekly Limit Remaining"): usage.gemini.weekly = window
            case ("Claude and GPT models", "Five Hour Limit Remaining"): usage.claudeGPT.fiveHour = window
            case ("Claude and GPT models", "Weekly Limit Remaining"): usage.claudeGPT.weekly = window
            default: continue
            }
        }
        guard usage.ballWindow != nil || usage.claudeGPT.fiveHour != nil || usage.claudeGPT.weekly != nil else { return nil }
        return usage
    }
}

struct AntigravityUsageReader: Sendable {
    enum CommandResult: Sendable {
        case exited(status: Int32, output: String)
        case failed
        case timedOut
    }

    typealias Runner = @Sendable () -> CommandResult
    private let run: Runner

    init(run: @escaping Runner = { Self.runUsageCommand() }) {
        self.run = run
    }

    func read(now: Date) -> AntigravityUsage? {
        guard case let .exited(status, output) = run(), status == 0 else { return nil }
        return AntigravityUsage.parse(output, now: now)
    }

    static func runUsageCommand(
        home: URL = FileManager.default.homeDirectoryForCurrentUser, timeout: TimeInterval = 30
    ) -> CommandResult {
        let fm = FileManager.default
        let executable = home.appendingPathComponent(".local/bin/agy")
        guard fm.isExecutableFile(atPath: executable.path) else { return .failed }

        // An unlinked stdout capture cannot fill a pipe and block the child.
        // It leaves no named output file behind, including on timeout.
        var path = fm.temporaryDirectory.appendingPathComponent("asb-agy-XXXXXX").path.utf8CString
        let fd = path.withUnsafeMutableBufferPointer { buffer -> Int32 in
            guard let path = buffer.baseAddress else { return -1 }
            let fd = mkstemp(path)
            guard fd >= 0 else { return -1 }
            guard unlink(path) == 0 else {
                close(fd)
                return -1
            }
            return fd
        }
        guard fd >= 0 else { return .failed }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? output.close() }

        let process = Process()
        process.executableURL = executable
        process.arguments = ["usage"]
        process.currentDirectoryURL = home
        var environment = ProcessInfo.processInfo.environment
        environment["AGY_CLI_DISABLE_AUTO_UPDATE"] = "1"
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = output
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do {
            try process.run()
        } catch {
            return .failed
        }
        guard finished.wait(timeout: .now() + timeout) == .success else {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
            return .timedOut
        }
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            return .exited(status: process.terminationStatus, output: "")
        }
        do {
            try output.seek(toOffset: 0)
            let data = try output.readToEnd() ?? Data()
            guard let text = String(data: data, encoding: .utf8) else { return .failed }
            return .exited(status: 0, output: text)
        } catch {
            return .failed
        }
    }
}
