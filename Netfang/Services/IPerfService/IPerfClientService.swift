import Foundation

enum IPerfError: LocalizedError, Equatable {
    case invalidConfiguration([String])
    case serverBusy
    case connectionFailed(String)
    case server(String)
    case processFailed(status: Int32, output: String)
    case noResults

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let problems):
            problems.joined(separator: "\n")
        case .serverBusy:
            String(localized: "The iPerf3 server is currently busy with another test. Please try again in a moment.")
        case .connectionFailed(let detail):
            String(localized: "No connection to the iPerf3 server: \(detail)")
        case .server(let message):
            String(localized: "iPerf3 reported an error: \(message)")
        case .processFailed(let status, let output):
            output.isEmpty
                ? String(localized: "iperf3 exited unexpectedly (status \(status)).")
                : String(localized: "iperf3 exited unexpectedly (status \(status)): \(output)")
        case .noResults:
            String(localized: "The test ended without measurement results.")
        }
    }

    /// Maps iperf3 error texts to typed errors.
    static func classify(_ message: String) -> IPerfError {
        let lower = message.lowercased()
        if lower.contains("server is busy") {
            return .serverBusy
        }
        if lower.contains("unable to connect") || lower.contains("connection refused")
            || lower.contains("no route to host") || lower.contains("timed out")
            || lower.contains("host is down") || lower.contains("network is unreachable") {
            return .connectionFailed(message)
        }
        return .server(message)
    }
}

/// Runs iperf3 client tests.
protocol IPerfClientServicing: Sendable {
    func locateExecutable() async throws -> IPerfExecutable
    /// Starts a test. Events arrive while the test is running; cancelling the consuming task
    /// terminates iperf3.
    func run(_ configuration: SpeedTestConfiguration) -> AsyncThrowingStream<IPerfEvent, Error>
}

final class IPerfClientService: IPerfClientServicing {
    private let customPath: @Sendable () -> String?

    init(customPath: @escaping @Sendable () -> String? = { UserDefaults.standard.string(forKey: SettingsKey.iperfCustomPath) }) {
        self.customPath = customPath
    }

    func locateExecutable() async throws -> IPerfExecutable {
        try await IPerfLocator.locate(customPath: customPath())
    }

    func run(_ configuration: SpeedTestConfiguration) -> AsyncThrowingStream<IPerfEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let problems = configuration.validationErrors()
                    guard problems.isEmpty else { throw IPerfError.invalidConfiguration(problems) }
                    let executable = try await locateExecutable()
                    try Task.checkCancellation()
                    let process = ManagedProcess(executableURL: executable.url, arguments: IPerfArguments.client(configuration))
                    let output = try process.start()
                    try await Self.consume(output, continuation: continuation)
                    try Task.checkCancellation()
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Translates raw process output into events and errors. Exposed for tests.
    static func consume(
        _ output: AsyncStream<ProcessOutput>,
        continuation: AsyncThrowingStream<IPerfEvent, Error>.Continuation
    ) async throws {
        let parser = IPerfStreamParser()
        var reportedError: String?
        var diagnostics: [String] = []
        var receivedIntervals = 0
        var summary: IPerfSummary?

        for await item in output {
            switch item {
            case .stdout(let line):
                guard let event = parser.parse(line) else { continue }
                switch event {
                case .error(let message): reportedError = message
                case .interval: receivedIntervals += 1
                case .finished(let s): summary = s
                case .diagnostic(let text): diagnostics.append(text)
                case .started: break
                }
                continuation.yield(event)
            case .stderr(let line):
                diagnostics.append(line)
                continuation.yield(.diagnostic(line))
            case .terminated(let status, _):
                if Task.isCancelled { throw CancellationError() }
                if let reportedError { throw IPerfError.classify(reportedError) }
                if status != 0 {
                    throw IPerfError.processFailed(status: status, output: diagnostics.suffix(3).joined(separator: " "))
                }
                if receivedIntervals == 0 && (summary?.isEmpty ?? true) {
                    throw IPerfError.noResults
                }
            }
        }
        if Task.isCancelled { throw CancellationError() }
    }
}
