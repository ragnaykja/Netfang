import Foundation

/// Events of the integrated iperf3 server.
enum IPerfServerEvent: Sendable {
    case listening(port: Int, executable: IPerfExecutable)
    case testStarted(IPerfStartInfo)
    case interval(IPerfInterval)
    case testFinished(IPerfSummary)
    case error(String)
    case diagnostic(String)
    case stopped(status: Int32)
}

/// Starts and stops an iperf3 server so that other devices can measure against this Mac.
protocol IPerfServerServicing: AnyObject, Sendable {
    var isRunning: Bool { get }
    func start(port: Int, bindAddress: String?) async throws -> AsyncStream<IPerfServerEvent>
    func stop()
}

final class IPerfServerService: IPerfServerServicing, @unchecked Sendable {
    private let lock = NSLock()
    private var process: ManagedProcess?
    private let customPath: @Sendable () -> String?

    init(customPath: @escaping @Sendable () -> String? = { UserDefaults.standard.string(forKey: SettingsKey.iperfCustomPath) }) {
        self.customPath = customPath
    }

    var isRunning: Bool { lock.withLock { process?.isRunning ?? false } }

    func start(port: Int, bindAddress: String?) async throws -> AsyncStream<IPerfServerEvent> {
        stop()
        let executable = try await IPerfLocator.locate(customPath: customPath())
        let process = ManagedProcess(executableURL: executable.url, arguments: IPerfArguments.server(port: port, bindAddress: bindAddress))
        let output = try process.start()
        lock.withLock { self.process = process }

        return AsyncStream { continuation in
            continuation.yield(.listening(port: port, executable: executable))
            let task = Task {
                let parser = IPerfStreamParser()
                for await item in output {
                    switch item {
                    case .stdout(let line):
                        guard let event = parser.parse(line) else { continue }
                        switch event {
                        case .started(let info): continuation.yield(.testStarted(info))
                        case .interval(let interval): continuation.yield(.interval(interval))
                        case .finished(let summary): continuation.yield(.testFinished(summary))
                        case .error(let message): continuation.yield(.error(message))
                        case .diagnostic(let text): continuation.yield(.diagnostic(text))
                        }
                    case .stderr(let line):
                        continuation.yield(.diagnostic(line))
                    case .terminated(let status, _):
                        continuation.yield(.stopped(status: status))
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { [weak self] _ in
                task.cancel()
                process.terminate()
                self?.forget(process)
            }
        }
    }

    private func forget(_ finished: ManagedProcess) {
        lock.withLock {
            if process?.id == finished.id { process = nil }
        }
    }

    func stop() {
        let current: ManagedProcess? = lock.withLock {
            defer { process = nil }
            return process
        }
        current?.terminate()
    }
}
