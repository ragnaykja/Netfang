import Darwin
import Foundation

/// Login data for an SSH throughput test.
struct SSHTarget: Sendable, Hashable {
    var host: String
    var port: Int = 22
    var user: String
    /// `nil`: only keys from `~/.ssh` / ssh-agent are tried.
    var password: String?

    var destination: String { "\(user)@\(host)" }
}

enum SSHTestError: LocalizedError, Equatable {
    case authenticationFailed
    case connectionRefused
    case unreachable(String)
    case hostKeyChanged
    case unsupportedShell(String)
    case timeout
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .authenticationFailed:
            String(localized: "The SSH login was rejected. Check user name and password.")
        case .connectionRefused:
            String(localized: "SSH is not enabled on the device (port refused). Enable SSH in the device settings, e.g. on a Synology NAS under Control Panel ▸ Terminal & SNMP.")
        case .unreachable(let detail):
            String(localized: "The device could not be reached via SSH: \(detail)")
        case .hostKeyChanged:
            String(localized: "The SSH key of the device has changed since the last connection. If you did not reinstall the device, the connection may have been tampered with. Netfang does not connect in this case.")
        case .unsupportedShell(let detail):
            String(localized: "The device does not provide a Unix shell (e.g. Windows). Use iPerf3 for this device instead. Details: \(detail)")
        case .timeout:
            String(localized: "The SSH connection timed out.")
        case .failed(let detail):
            String(localized: "SSH failed: \(detail)")
        }
    }

    var needsCredentials: Bool { self == .authenticationFailed }

    /// Maps ssh's stderr output to a typed error.
    static func classify(stderr: String, status: Int32) -> SSHTestError {
        let text = stderr.lowercased()
        if text.contains("remote host identification has changed") || text.contains("host key verification failed") {
            return .hostKeyChanged
        }
        if text.contains("permission denied") || text.contains("too many authentication failures") {
            return .authenticationFailed
        }
        if text.contains("connection refused") { return .connectionRefused }
        if text.contains("operation timed out") || text.contains("connection timed out") { return .timeout }
        if text.contains("could not resolve hostname") || text.contains("no route to host")
            || text.contains("network is unreachable") || text.contains("host is down") {
            let line = stderr.split(whereSeparator: \.isNewline).last.map(String.init) ?? stderr
            return .unreachable(line.trimmingCharacters(in: .whitespaces))
        }
        if text.contains("is not recognized as an internal or external command") || text.contains("the system cannot find the path") {
            return .unsupportedShell(stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return .failed(detail.isEmpty ? "exit status \(status)" : detail)
    }
}

/// Result of the login check before a test.
struct SSHHostInfo: Sendable, Equatable {
    /// Output of `uname -sm`, e.g. "Linux aarch64".
    var system: String
}

protocol SSHThroughputTesting: Sendable {
    /// Logs in once and checks that a POSIX shell with `cat` is available.
    func check(_ target: SSHTarget) async throws -> SSHHostInfo
    /// Runs a time-based throughput test.
    func run(_ target: SSHTarget, direction: TransferDirection, duration: Int, interval: Double) -> AsyncThrowingStream<ThroughputTestEvent, Error>
}

/// Throughput test over SSH with the `ssh` client built into macOS.
///
/// - Download: the device sends `/dev/zero` (`cat /dev/zero`); Netfang counts the bytes.
/// - Upload: Netfang sends random, incompressible data that the device discards (`cat > /dev/null`).
///   The final upload value is measured until the device has received everything (stdin closed and
///   the remote `cat` finished), so data still in buffers does not inflate the result.
/// - SSH compression is switched off; AES-GCM is preferred because Apple Silicon and most NAS CPUs
///   accelerate it. Encryption still costs CPU time: slow devices may limit the result below the
///   network speed.
/// - Host keys are stored in Netfang's own `known_hosts` (trust on first use); a changed key aborts.
/// - A password is handed to ssh via `SSH_ASKPASS` only for the lifetime of the ssh process; it is
///   never written to disk.
final class SSHThroughputService: SSHThroughputTesting {
    let sshURL: URL
    let knownHostsURL: URL

    init(sshURL: URL = URL(filePath: "/usr/bin/ssh"),
         knownHostsURL: URL = URL.applicationSupportDirectory.appending(path: "Netfang/known_hosts")) {
        self.sshURL = sshURL
        self.knownHostsURL = knownHostsURL
    }

    static let downloadCommand = "cat /dev/zero"
    static let uploadCommand = "cat > /dev/null"
    static let checkCommand = "uname -sm && command -v cat >/dev/null && echo NETFANG-OK"

    /// Arguments for `ssh`. Exposed for tests and for showing the equivalent command.
    static func arguments(for target: SSHTarget, command: String, knownHosts: String, batchMode: Bool) -> [String] {
        [
            "-T", "-x", "-a",
            "-o", "BatchMode=\(batchMode ? "yes" : "no")",
            "-o", "Compression=no",
            "-o", "ConnectTimeout=8",
            "-o", "ServerAliveInterval=5",
            "-o", "ServerAliveCountMax=3",
            "-o", "StrictHostKeyChecking=accept-new",
            "-o", "UserKnownHostsFile=\(knownHosts)",
            "-o", "NumberOfPasswordPrompts=1",
            "-o", "LogLevel=ERROR",
            "-o", "Ciphers=^aes128-gcm@openssh.com",
            "-p", String(target.port),
            "-l", target.user,
            target.host,
            command,
        ]
    }

    /// The command a user could run in Terminal to reproduce the download test.
    static func commandLine(for target: SSHTarget, direction: TransferDirection) -> String {
        let base = "ssh -o Compression=no -p \(target.port) \(target.destination)"
        switch direction {
        case .download: return "\(base) '\(downloadCommand)' | pv > /dev/null"
        case .upload: return "head -c 1G /dev/urandom | \(base) '\(uploadCommand)'"
        case .bidirectional: return "\(base) '\(downloadCommand)' | pv > /dev/null & head -c 1G /dev/urandom | \(base) '\(uploadCommand)'"
        }
    }

    func check(_ target: SSHTarget) async throws -> SSHHostInfo {
        let process = try makeProcess(target, command: Self.checkCommand)
        defer { process.cleanup() }
        try process.process.start()
        process.process.closeStdin()
        let reader = Task.detached { Self.readAll(process.process.stdoutDescriptor, limit: 64 * 1024) }
        guard let status = await process.process.waitForExit(timeout: .seconds(20)) else {
            reader.cancel()
            throw SSHTestError.timeout
        }
        let output = String(decoding: await reader.value, as: UTF8.self)
        guard status == 0, output.contains("NETFANG-OK") else {
            if status == 0 || output.isEmpty == false {
                throw SSHTestError.unsupportedShell(output.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            throw SSHTestError.classify(stderr: process.process.stderrText, status: status)
        }
        let system = output.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return SSHHostInfo(system: system)
    }

    func run(_ target: SSHTarget, direction: TransferDirection, duration: Int, interval: Double) -> AsyncThrowingStream<ThroughputTestEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task.detached(priority: .userInitiated) {
                do {
                    try await self.measure(target, direction: direction, duration: duration, interval: interval, continuation: continuation)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - Measurement

    private func measure(
        _ target: SSHTarget,
        direction: TransferDirection,
        duration: Int,
        interval: Double,
        continuation: AsyncThrowingStream<ThroughputTestEvent, Error>.Continuation
    ) async throws {
        let uploadCounter = direction.includesUpload ? ByteCounter() : nil
        let downloadCounter = direction.includesDownload ? ByteCounter() : nil
        let stop = StopFlag()

        let download: SSHProcess? = downloadCounter == nil ? nil : try makeProcess(target, command: Self.downloadCommand)
        let upload: SSHProcess?
        do {
            upload = uploadCounter == nil ? nil : try makeProcess(target, command: Self.uploadCommand)
        } catch {
            download?.cleanup()
            throw error
        }
        defer {
            stop.set()
            download?.process.terminate()
            upload?.process.terminate()
            download?.cleanup()
            upload?.cleanup()
        }

        try download?.process.start()
        download?.process.closeStdin()
        try upload?.process.start()

        var sampler = RateSampler()
        let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)

        // I/O loops on their own threads (blocking read/write at full speed).
        let downloadDone = Task.detached(priority: .userInitiated) { () -> Int64 in
            guard let download, let counter = downloadCounter else { return 0 }
            return Self.pump(read: download.process.stdoutDescriptor, counter: counter, stop: stop)
        }
        let uploadDone = Task.detached(priority: .userInitiated) { () -> Int64 in
            guard let upload, let counter = uploadCounter else { return 0 }
            return Self.pump(write: upload.process.stdinDescriptor, counter: counter, stop: stop)
        }

        // Sampling until the duration is over. Abort early if a process dies.
        let deadline = start + UInt64(duration) * 1_000_000_000
        var receivedAnyData = false
        while clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < deadline {
            let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            let remaining = deadline > now ? Double(deadline - now) / 1e9 : 0
            try await Task.sleep(for: .seconds(max(0.01, min(interval, remaining))))
            try Task.checkCancellation()
            let point = sampler.sample(upload: uploadCounter?.value, download: downloadCounter?.value)
            if (point.uploadBps ?? 0) > 0 || (point.downloadBps ?? 0) > 0 { receivedAnyData = true }
            continuation.yield(.sample(point))

            for item in [download, upload].compactMap({ $0 }) where !item.process.isRunning {
                // A process ended before the time was up: connection or login problem.
                let status = await item.process.waitForExit()
                throw SSHTestError.classify(stderr: item.process.stderrText, status: status)
            }
            if !receivedAnyData && sampler.elapsed() > 15 {
                throw SSHTestError.timeout
            }
        }

        // Stop sending/receiving.
        stop.set()
        let downloadSeconds = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start) / 1e9
        download?.process.terminate()
        let downloadBytes = await downloadDone.value

        // Upload: close stdin and wait until the device has consumed everything.
        var uploadSeconds = downloadSeconds
        var uploadBytes: Int64 = 0
        if let upload {
            uploadBytes = await uploadDone.value
            upload.process.closeStdin()
            _ = await upload.process.waitForExit(timeout: .seconds(15))
            uploadSeconds = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start) / 1e9
        }

        continuation.yield(.finished(ThroughputResult(
            uploadBps: upload == nil ? nil : Double(uploadBytes) * 8 / uploadSeconds,
            downloadBps: download == nil ? nil : Double(downloadBytes) * 8 / downloadSeconds,
            uploadBytes: uploadBytes,
            downloadBytes: downloadBytes,
            seconds: max(uploadSeconds, downloadSeconds)
        )))
    }

    // MARK: - Process setup

    /// An ssh process plus the temporary askpass helper (if a password is used).
    struct SSHProcess: @unchecked Sendable {
        let process: PipeProcess
        let helperDirectory: URL?

        func cleanup() {
            if let helperDirectory { try? FileManager.default.removeItem(at: helperDirectory) }
        }
    }

    private func makeProcess(_ target: SSHTarget, command: String) throws -> SSHProcess {
        try FileManager.default.createDirectory(at: knownHostsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        var environment: [String: String] = [:]
        var helperDirectory: URL?
        let hasPassword = !(target.password ?? "").isEmpty
        if hasPassword, let password = target.password {
            let helper = try Self.makeAskpassHelper()
            helperDirectory = helper.deletingLastPathComponent()
            environment["SSH_ASKPASS"] = helper.path
            environment["SSH_ASKPASS_REQUIRE"] = "force"
            environment["DISPLAY"] = environment["DISPLAY"] ?? ":0"
            environment["NETFANG_SSH_SECRET"] = password
        }
        let arguments = Self.arguments(for: target, command: command, knownHosts: knownHostsURL.path, batchMode: !hasPassword)
        return SSHProcess(process: PipeProcess(executableURL: sshURL, arguments: arguments, environment: environment), helperDirectory: helperDirectory)
    }

    /// Writes a tiny askpass script into a private temporary directory. The script only prints
    /// an environment variable; the password itself is never written to disk.
    static func makeAskpassHelper() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(path: "netfang-askpass-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let script = directory.appending(path: "askpass.sh")
        try Data("#!/bin/sh\nprintf '%s\\n' \"$NETFANG_SSH_SECRET\"\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        return script
    }

    // MARK: - Byte pumps

    final class StopFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false
        func set() { lock.withLock { stopped = true } }
        var isSet: Bool { lock.withLock { stopped } }
    }

    /// Reads and discards everything from `fd`, counting bytes.
    static func pump(read fd: Int32, counter: ByteCounter, stop: StopFlag) -> Int64 {
        let size = 1 << 20
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
        defer { buffer.deallocate() }
        var total: Int64 = 0
        while !stop.isSet {
            let count = Darwin.read(fd, buffer, size)
            if count > 0 {
                total += Int64(count)
                counter.add(count)
            } else if count == 0 || errno != EINTR {
                break
            }
        }
        return total
    }

    /// Writes incompressible random data to `fd` until stopped, counting bytes.
    static func pump(write fd: Int32, counter: ByteCounter, stop: StopFlag) -> Int64 {
        let generator = TestDataGenerator(blockSize: 1 << 20)
        var total: Int64 = 0
        var block: UInt64 = 0
        outer: while !stop.isSet {
            let written: Int = generator.withBlock(index: block) { buffer in
                var offset = 0
                while offset < buffer.count, !stop.isSet {
                    let count = Darwin.write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                    if count > 0 {
                        offset += count
                        counter.add(count)
                    } else if count < 0 && errno == EINTR {
                        continue
                    } else {
                        return -1 - offset
                    }
                }
                return offset
            }
            if written < 0 {
                total += Int64(-1 - written)
                break outer
            }
            total += Int64(written)
            block &+= 1
        }
        return total
    }

    /// Reads up to `limit` bytes until EOF.
    static func readAll(_ fd: Int32, limit: Int) -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count < limit {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count > 0 {
                data.append(contentsOf: buffer[0..<count])
            } else if count < 0 && errno == EINTR {
                continue
            } else {
                break
            }
        }
        return data
    }
}
