import Foundation
import os

/// Output of a managed child process.
enum ProcessOutput: Sendable, Equatable {
    case stdout(String)
    case stderr(String)
    case terminated(status: Int32, uncaughtSignal: Bool)
}

/// Splits a byte stream into lines.
struct LineBuffer: Sendable {
    private var pending = Data()

    /// Appends data and returns all complete lines (without the newline).
    mutating func append(_ data: Data) -> [String] {
        pending.append(data)
        var lines: [String] = []
        while let index = pending.firstIndex(of: 0x0A) {
            let lineData = pending[pending.startIndex..<index]
            pending.removeSubrange(pending.startIndex...index)
            var line = String(decoding: lineData, as: UTF8.self)
            if line.hasSuffix("\r") { line.removeLast() }
            lines.append(line)
        }
        return lines
    }

    /// Returns whatever is left once the stream ended.
    mutating func flush() -> String? {
        guard !pending.isEmpty else { return nil }
        defer { pending.removeAll() }
        let line = String(decoding: pending, as: UTF8.self).trimmingCharacters(in: .newlines)
        return line.isEmpty ? nil : line
    }
}

/// A child process whose stdout/stderr are delivered line by line as an `AsyncStream`.
///
/// The process is terminated (SIGTERM, then SIGKILL after a grace period) when the consumer
/// stops iterating, when `terminate()` is called or when the app quits (`ProcessRegistry`).
final class ManagedProcess: @unchecked Sendable, Identifiable {
    let id = UUID()
    let executableURL: URL
    let arguments: [String]

    private let lock = NSLock()
    private let process = Process()
    private var continuation: AsyncStream<ProcessOutput>.Continuation?
    private var stdoutBuffer = LineBuffer()
    private var stderrBuffer = LineBuffer()
    private var openStreams = 2
    private var exitInfo: (status: Int32, signal: Bool)?
    private var didFinish = false
    private var terminationRequested = false
    private static let logger = Logger(subsystem: "app.netfang.Netfang", category: "Process")

    /// Grace period between SIGTERM and SIGKILL.
    var killGracePeriod: TimeInterval = 2.0

    init(executableURL: URL, arguments: [String]) {
        self.executableURL = executableURL
        self.arguments = arguments
    }

    var processIdentifier: Int32 { process.processIdentifier }

    var isRunning: Bool { process.isRunning }

    var commandLine: String {
        ([executableURL.path] + arguments).map { $0.contains(" ") ? "\"\($0)\"" : $0 }.joined(separator: " ")
    }

    /// Launches the process.
    func start() throws -> AsyncStream<ProcessOutput> {
        let (stream, continuation) = AsyncStream<ProcessOutput>.makeStream(bufferingPolicy: .unbounded)
        lock.withLock { self.continuation = continuation }

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.executableURL = executableURL
        process.arguments = arguments
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice
        var environment = ProcessInfo.processInfo.environment
        environment["LC_ALL"] = "C"
        process.environment = environment

        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            self?.receive(data, isStdout: true)
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            self?.receive(data, isStdout: false)
        }
        process.terminationHandler = { [weak self] process in
            self?.processDidExit(status: process.terminationStatus, signal: process.terminationReason == .uncaughtSignal)
        }
        continuation.onTermination = { [weak self] _ in
            self?.terminate()
        }

        do {
            try process.run()
        } catch {
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            continuation.finish()
            throw error
        }
        Self.logger.debug("Started \(self.commandLine, privacy: .public) [pid \(self.process.processIdentifier)]")
        ProcessRegistry.shared.register(self)
        return stream
    }

    /// Requests termination: SIGTERM first, SIGKILL after `killGracePeriod`.
    func terminate() {
        let shouldSignal: Bool = lock.withLock {
            guard !terminationRequested else { return false }
            terminationRequested = true
            return true
        }
        guard shouldSignal, process.isRunning else { return }
        let pid = process.processIdentifier
        process.terminate()
        let grace = killGracePeriod
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + grace) { [weak self] in
            guard let self, self.process.isRunning else { return }
            Self.logger.warning("Process \(pid) ignored SIGTERM, sending SIGKILL")
            kill(pid, SIGKILL)
        }
    }

    /// Synchronously kills the process (used on app termination).
    func killImmediately() {
        guard process.isRunning else { return }
        process.terminate()
        let deadline = Date().addingTimeInterval(0.5)
        while process.isRunning && Date() < deadline {
            usleep(10_000)
        }
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
        }
    }

    // MARK: - Private

    private func receive(_ data: Data, isStdout: Bool) {
        lock.lock()
        var outputs: [ProcessOutput] = []
        if data.isEmpty {
            if isStdout {
                if let rest = stdoutBuffer.flush() { outputs.append(.stdout(rest)) }
            } else if let rest = stderrBuffer.flush() {
                outputs.append(.stderr(rest))
            }
            openStreams -= 1
        } else if isStdout {
            outputs = stdoutBuffer.append(data).map(ProcessOutput.stdout)
        } else {
            outputs = stderrBuffer.append(data).map(ProcessOutput.stderr)
        }
        let continuation = self.continuation
        lock.unlock()
        for output in outputs {
            continuation?.yield(output)
        }
        finishIfPossible()
    }

    private func processDidExit(status: Int32, signal: Bool) {
        lock.withLock { exitInfo = (status, signal) }
        ProcessRegistry.shared.unregister(self)
        // Pipes may stay open if a grandchild inherited them; do not wait forever.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.lock.withLock { self?.openStreams = 0 }
            self?.finishIfPossible()
        }
        finishIfPossible()
    }

    private func finishIfPossible() {
        lock.lock()
        guard !didFinish, openStreams <= 0, let exitInfo else {
            lock.unlock()
            return
        }
        didFinish = true
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.yield(.terminated(status: exitInfo.status, uncaughtSignal: exitInfo.signal))
        continuation?.finish()
    }
}

/// A child process that can be stopped when the app quits.
protocol TerminableProcess: AnyObject, Sendable {
    var id: UUID { get }
    func killImmediately()
}

extension ManagedProcess: TerminableProcess {}

/// Keeps track of all running child processes so none survive the app.
final class ProcessRegistry: @unchecked Sendable {
    static let shared = ProcessRegistry()

    private let lock = NSLock()
    private var processes: [UUID: any TerminableProcess] = [:]

    func register(_ process: any TerminableProcess) {
        lock.withLock { processes[process.id] = process }
    }

    func unregister(_ process: any TerminableProcess) {
        _ = lock.withLock { processes.removeValue(forKey: process.id) }
    }

    var runningCount: Int { lock.withLock { processes.count } }

    /// Terminates every registered process. Called from `applicationWillTerminate`.
    func terminateAll() {
        let all = lock.withLock { Array(processes.values) }
        for process in all {
            process.killImmediately()
        }
        lock.withLock { processes.removeAll() }
    }
}
