import Darwin
import Foundation

/// A child process whose stdin/stdout are used as raw byte streams (for throughput tests).
/// stderr is collected as text. The process is registered with `ProcessRegistry` so it never
/// outlives the app.
final class PipeProcess: TerminableProcess, @unchecked Sendable {
    let id = UUID()
    private let process = Process()
    private let stdinPipe = Pipe()
    private let stdoutPipe = Pipe()
    private let stderrPipe = Pipe()
    private let lock = NSLock()
    private var stderrData = Data()
    private var exitWaiters: [CheckedContinuation<Int32, Never>] = []
    private var exitStatus: Int32?

    /// Maximum amount of stderr kept (error messages only).
    private static let stderrLimit = 16 * 1024

    init(executableURL: URL, arguments: [String], environment: [String: String] = [:]) {
        process.executableURL = executableURL
        process.arguments = arguments
        var env = ProcessInfo.processInfo.environment
        env["LC_ALL"] = "C"
        for (key, value) in environment { env[key] = value }
        process.environment = env
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
    }

    /// File descriptor to write to the process' stdin.
    var stdinDescriptor: Int32 { stdinPipe.fileHandleForWriting.fileDescriptor }
    /// File descriptor to read the process' stdout from.
    var stdoutDescriptor: Int32 { stdoutPipe.fileHandleForReading.fileDescriptor }

    var isRunning: Bool { process.isRunning }

    var stderrText: String {
        lock.withLock { String(decoding: stderrData, as: UTF8.self) }
    }

    func start() throws {
        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            guard let self else { return }
            self.lock.withLock {
                if self.stderrData.count < Self.stderrLimit { self.stderrData.append(data) }
            }
        }
        process.terminationHandler = { [weak self] process in
            guard let self else { return }
            ProcessRegistry.shared.unregister(self)
            let waiters: [CheckedContinuation<Int32, Never>] = self.lock.withLock {
                self.exitStatus = process.terminationStatus
                defer { self.exitWaiters.removeAll() }
                return self.exitWaiters
            }
            waiters.forEach { $0.resume(returning: process.terminationStatus) }
        }
        // Writing to a closed pipe must return EPIPE instead of killing the app.
        signal(SIGPIPE, SIG_IGN)
        try process.run()
        ProcessRegistry.shared.register(self)
        // The child holds its own copies; close ours so EOF propagates correctly.
        try? stdinPipe.fileHandleForReading.close()
        try? stdoutPipe.fileHandleForWriting.close()
        try? stderrPipe.fileHandleForWriting.close()
    }

    /// Closes stdin so the remote side sees EOF.
    func closeStdin() {
        try? stdinPipe.fileHandleForWriting.close()
    }

    /// Waits for the process to exit.
    func waitForExit() async -> Int32 {
        await withCheckedContinuation { continuation in
            let status: Int32? = lock.withLock {
                if let exitStatus { return exitStatus }
                exitWaiters.append(continuation)
                return nil
            }
            if let status { continuation.resume(returning: status) }
        }
    }

    /// Waits for the exit, but at most `timeout`. Returns `nil` on timeout.
    func waitForExit(timeout: Duration) async -> Int32? {
        await withTaskGroup(of: Int32?.self) { group in
            group.addTask { await self.waitForExit() }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            if first == nil {
                // Unblock the waiting child task.
                terminate()
            }
            return first
        }
    }

    /// SIGTERM, then SIGKILL after one second.
    func terminate() {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        process.terminate()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.process.isRunning else { return }
            kill(pid, SIGKILL)
        }
    }

    func killImmediately() {
        guard process.isRunning else { return }
        kill(process.processIdentifier, SIGKILL)
    }
}
