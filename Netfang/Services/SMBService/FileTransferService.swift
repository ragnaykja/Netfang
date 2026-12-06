import Darwin
import Foundation

/// Live progress of a file transfer phase.
struct FileTransferProgress: Sendable, Hashable {
    var phase: FileTransferPhase
    var iteration: Int
    var bytesDone: Int64
    var totalBytes: Int64
    /// Throughput during the last sampling period in bit/s (unsmoothed).
    var currentBps: Double
    var elapsed: TimeInterval
    /// Seconds since the start of the whole test (x axis of the chart).
    var testTime: TimeInterval

    var fraction: Double { totalBytes > 0 ? Double(bytesDone) / Double(totalBytes) : 0 }
}

struct FileTransferPhaseResult: Sendable, Hashable, Codable {
    var phase: FileTransferPhase
    var iteration: Int
    var bytes: Int64
    var seconds: Double
    var bitsPerSecond: Double { seconds > 0 ? Double(bytes) * 8 / seconds : 0 }
}

enum FileTransferEvent: Sendable {
    case phaseStarted(FileTransferPhase, iteration: Int)
    case progress(FileTransferProgress)
    case phaseFinished(FileTransferPhaseResult)
    case cleanupFinished(removedFiles: Int)
    case note(String)
}

enum FileTransferError: LocalizedError {
    case directoryNotWritable(String)
    case insufficientSpace(required: Int64, available: Int64)
    case io(operation: String, code: Int32)

    var errorDescription: String? {
        switch self {
        case .directoryNotWritable(let path):
            String(localized: "No write access to \(path).")
        case .insufficientSpace(let required, let available):
            String(localized: "Not enough free space on the volume (\(Formatters.bytes(required)) required, \(Formatters.bytes(available)) available).")
        case .io(let operation, let code):
            String(localized: "\(operation) failed: \(String(cString: strerror(code)))")
        }
    }
}

protocol FileTransferServicing: Sendable {
    func run(_ configuration: FileTransferConfiguration) -> AsyncThrowingStream<FileTransferEvent, Error>
}

/// Measures real sequential file transfers to/from a mounted network volume (SMB, AFP, NFS).
///
/// - Test data is generated with a fast PRNG (incompressible, every block unique to defeat
///   deduplication).
/// - `F_NOCACHE` disables the local unified buffer cache for reads and writes; writes end with
///   `fsync` so the time includes flushing to the server.
/// - The server-side cache (RAM of the NAS) cannot be controlled by the client; reading a file
///   right after writing it may therefore be served from the NAS cache. The UI explains this.
/// - Only files created by this run are deleted afterwards – also after cancellation or errors.
final class FileTransferService: FileTransferServicing {
    static let filePrefix = "Netfang-Testdatei-"
    private let registry: TestFileRegistry

    init(registry: TestFileRegistry = .shared) {
        self.registry = registry
    }

    func run(_ configuration: FileTransferConfiguration) -> AsyncThrowingStream<FileTransferEvent, Error> {
        AsyncThrowingStream { continuation in
            let registry = self.registry
            let task = Task.detached(priority: .userInitiated) {
                var createdFiles: [URL] = []
                var removedFiles = 0
                var failure: Error?
                do {
                    try Self.checkPreconditions(configuration)
                    let testStart = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                    let generator = TestDataGenerator(blockSize: configuration.blockSize)

                    for iteration in 1...max(1, configuration.repetitions) {
                        try Task.checkCancellation()
                        let url = configuration.directory.appending(path: "\(Self.filePrefix)\(UUID().uuidString).bin")

                        switch configuration.mode {
                        case .write, .readWrite:
                            continuation.yield(.phaseStarted(.write, iteration: iteration))
                            createdFiles.append(url)
                            registry.add(url)
                            let result = try Self.write(url: url, configuration: configuration, generator: generator, iteration: iteration, testStart: testStart) {
                                continuation.yield(.progress($0))
                            }
                            continuation.yield(.phaseFinished(result))
                        case .read:
                            continuation.yield(.phaseStarted(.preparing, iteration: iteration))
                            createdFiles.append(url)
                            registry.add(url)
                            _ = try Self.write(url: url, configuration: configuration, generator: generator, iteration: iteration, testStart: testStart, phase: .preparing) {
                                continuation.yield(.progress($0))
                            }
                        }

                        if configuration.mode != .write {
                            try Task.checkCancellation()
                            continuation.yield(.phaseStarted(.read, iteration: iteration))
                            let result = try Self.read(url: url, configuration: configuration, iteration: iteration, testStart: testStart) {
                                continuation.yield(.progress($0))
                            }
                            continuation.yield(.phaseFinished(result))
                        }

                        // Delete each file right away so repetitions do not fill the volume.
                        removedFiles += Self.remove([url], registry: registry)
                        createdFiles.removeAll { !FileManager.default.fileExists(atPath: $0.path) }
                    }
                } catch {
                    failure = error
                }
                // Always clean up – after success, errors and cancellation.
                continuation.yield(.phaseStarted(.cleanup, iteration: 0))
                removedFiles += Self.remove(createdFiles, registry: registry)
                continuation.yield(.cleanupFinished(removedFiles: removedFiles))
                if let failure {
                    continuation.finish(throwing: failure)
                } else {
                    continuation.finish()
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - Steps

    static func checkPreconditions(_ configuration: FileTransferConfiguration) throws {
        let path = configuration.directory.path
        guard FileManager.default.isWritableFile(atPath: path) else {
            throw FileTransferError.directoryNotWritable(path)
        }
        let values = try? configuration.directory.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        if let available = values?.volumeAvailableCapacity.map(Int64.init), available > 0,
           available < configuration.fileSizeBytes + 64 * 1024 * 1024 {
            throw FileTransferError.insufficientSpace(required: configuration.fileSizeBytes, available: available)
        }
    }

    private static func write(
        url: URL,
        configuration: FileTransferConfiguration,
        generator: TestDataGenerator,
        iteration: Int,
        testStart: UInt64,
        phase: FileTransferPhase = .write,
        progress: (FileTransferProgress) -> Void
    ) throws -> FileTransferPhaseResult {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        guard descriptor >= 0 else { throw FileTransferError.io(operation: String(localized: "Creating the test file"), code: errno) }
        defer { close(descriptor) }
        if configuration.bypassLocalCache { _ = fcntl(descriptor, F_NOCACHE, 1) }

        let total = configuration.fileSizeBytes
        var written: Int64 = 0
        var blockIndex: UInt64 = 0
        let sampler = ProgressSampler(phase: phase, iteration: iteration, total: total, testStart: testStart)

        while written < total {
            try Task.checkCancellation()
            let chunk = Int(min(Int64(configuration.blockSize), total - written))
            let result = generator.withBlock(index: blockIndex) { buffer in
                writeFully(descriptor, buffer.baseAddress!, chunk)
            }
            guard result == chunk else { throw FileTransferError.io(operation: String(localized: "Writing"), code: errno) }
            written += Int64(chunk)
            blockIndex += 1
            if let sample = sampler.sample(bytesDone: written) { progress(sample) }
        }
        guard fsync(descriptor) == 0 else { throw FileTransferError.io(operation: String(localized: "Flushing (fsync)"), code: errno) }
        let seconds = sampler.elapsed
        progress(sampler.final(bytesDone: written))
        return FileTransferPhaseResult(phase: phase, iteration: iteration, bytes: written, seconds: seconds)
    }

    private static func read(
        url: URL,
        configuration: FileTransferConfiguration,
        iteration: Int,
        testStart: UInt64,
        progress: (FileTransferProgress) -> Void
    ) throws -> FileTransferPhaseResult {
        let descriptor = open(url.path, O_RDONLY)
        guard descriptor >= 0 else { throw FileTransferError.io(operation: String(localized: "Opening the test file"), code: errno) }
        defer { close(descriptor) }
        if configuration.bypassLocalCache { _ = fcntl(descriptor, F_NOCACHE, 1) }

        let buffer = UnsafeMutableRawPointer.allocate(byteCount: configuration.blockSize, alignment: 4096)
        defer { buffer.deallocate() }
        let total = configuration.fileSizeBytes
        var readBytes: Int64 = 0
        let sampler = ProgressSampler(phase: .read, iteration: iteration, total: total, testStart: testStart)

        while readBytes < total {
            try Task.checkCancellation()
            let count = Darwin.read(descriptor, buffer, configuration.blockSize)
            if count < 0 {
                if errno == EINTR { continue }
                throw FileTransferError.io(operation: String(localized: "Reading"), code: errno)
            }
            if count == 0 { break }
            readBytes += Int64(count)
            if let sample = sampler.sample(bytesDone: readBytes) { progress(sample) }
        }
        let seconds = sampler.elapsed
        progress(sampler.final(bytesDone: readBytes))
        return FileTransferPhaseResult(phase: .read, iteration: iteration, bytes: readBytes, seconds: seconds)
    }

    private static func writeFully(_ descriptor: Int32, _ pointer: UnsafeRawPointer, _ count: Int) -> Int {
        var offset = 0
        while offset < count {
            let result = Darwin.write(descriptor, pointer.advanced(by: offset), count - offset)
            if result < 0 {
                if errno == EINTR { continue }
                return -1
            }
            offset += result
        }
        return offset
    }

    /// Removes exactly the given files (only ones this app created) and returns how many were deleted.
    static func remove(_ files: [URL], registry: TestFileRegistry) -> Int {
        var removed = 0
        for url in files where url.lastPathComponent.hasPrefix(filePrefix) {
            if (try? FileManager.default.removeItem(at: url)) != nil {
                removed += 1
            }
            if !FileManager.default.fileExists(atPath: url.path) {
                registry.remove(url)
            }
        }
        return removed
    }
}

/// Emits progress samples at most every 250 ms with the throughput of that period.
private final class ProgressSampler {
    private let phase: FileTransferPhase
    private let iteration: Int
    private let total: Int64
    private let testStart: UInt64
    private let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    private var lastTime: UInt64
    private var lastBytes: Int64 = 0
    private let period: UInt64 = 250_000_000

    init(phase: FileTransferPhase, iteration: Int, total: Int64, testStart: UInt64) {
        self.phase = phase
        self.iteration = iteration
        self.total = total
        self.testStart = testStart
        self.lastTime = start
    }

    var elapsed: TimeInterval { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start) / 1e9 }

    func sample(bytesDone: Int64) -> FileTransferProgress? {
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        guard now - lastTime >= period else { return nil }
        return makeSample(now: now, bytesDone: bytesDone)
    }

    func final(bytesDone: Int64) -> FileTransferProgress {
        makeSample(now: clock_gettime_nsec_np(CLOCK_UPTIME_RAW), bytesDone: bytesDone)
    }

    private func makeSample(now: UInt64, bytesDone: Int64) -> FileTransferProgress {
        let seconds = max(Double(now - lastTime) / 1e9, 1e-6)
        let bps = Double(bytesDone - lastBytes) * 8 / seconds
        lastTime = now
        lastBytes = bytesDone
        return FileTransferProgress(
            phase: phase,
            iteration: iteration,
            bytesDone: bytesDone,
            totalBytes: total,
            currentBps: bps,
            elapsed: Double(now - start) / 1e9,
            testTime: Double(now - testStart) / 1e9
        )
    }
}

/// Generates incompressible test data with xoshiro256**. A buffer is filled once; each block gets
/// a unique 32-byte header (block index + random) so that storage-side deduplication cannot
/// collapse identical blocks.
final class TestDataGenerator: @unchecked Sendable {
    private let buffer: UnsafeMutableRawPointer
    private let blockSize: Int
    private var state: (UInt64, UInt64, UInt64, UInt64)

    init(blockSize: Int) {
        self.blockSize = blockSize
        buffer = UnsafeMutableRawPointer.allocate(byteCount: blockSize, alignment: 4096)
        var seed = (UInt64.random(in: 1...UInt64.max), UInt64.random(in: 1...UInt64.max), UInt64.random(in: 1...UInt64.max), UInt64.random(in: 1...UInt64.max))
        state = seed
        let words = buffer.bindMemory(to: UInt64.self, capacity: blockSize / 8)
        for index in 0..<(blockSize / 8) {
            words[index] = Self.next(&seed)
        }
        state = seed
    }

    deinit { buffer.deallocate() }

    func withBlock<T>(index: UInt64, _ body: (UnsafeMutableRawBufferPointer) -> T) -> T {
        let words = buffer.assumingMemoryBound(to: UInt64.self)
        words[0] = index
        words[1] = Self.next(&state)
        words[2] = Self.next(&state)
        words[3] = Self.next(&state)
        return body(UnsafeMutableRawBufferPointer(start: buffer, count: blockSize))
    }

    static func next(_ s: inout (UInt64, UInt64, UInt64, UInt64)) -> UInt64 {
        let result = rotl(s.1 &* 5, 7) &* 9
        let t = s.1 << 17
        s.2 ^= s.0
        s.3 ^= s.1
        s.1 ^= s.2
        s.0 ^= s.3
        s.2 ^= t
        s.3 = rotl(s.3, 45)
        return result
    }

    private static func rotl(_ x: UInt64, _ k: UInt64) -> UInt64 { (x << k) | (x >> (64 - k)) }
}

/// Persists the paths of test files that exist right now, so leftovers from a crash can be removed
/// on the next launch – and nothing else.
final class TestFileRegistry: @unchecked Sendable {
    static let shared = TestFileRegistry()
    private let key = "pendingTestFiles"
    private let lock = NSLock()

    func add(_ url: URL) {
        lock.withLock {
            var paths = UserDefaults.standard.stringArray(forKey: key) ?? []
            paths.append(url.path)
            UserDefaults.standard.set(paths, forKey: key)
        }
    }

    func remove(_ url: URL) {
        lock.withLock {
            var paths = UserDefaults.standard.stringArray(forKey: key) ?? []
            paths.removeAll { $0 == url.path }
            UserDefaults.standard.set(paths, forKey: key)
        }
    }

    /// Deletes leftover test files from earlier runs (only if their volume is mounted).
    func cleanUpLeftovers() -> Int {
        let paths = lock.withLock { UserDefaults.standard.stringArray(forKey: key) ?? [] }
        var removed = 0
        for path in paths {
            let url = URL(filePath: path)
            guard url.lastPathComponent.hasPrefix(FileTransferService.filePrefix) else {
                remove(url)
                continue
            }
            if FileManager.default.fileExists(atPath: path) {
                if (try? FileManager.default.removeItem(at: url)) != nil {
                    removed += 1
                    remove(url)
                }
            } else if FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path) {
                // Directory is reachable but the file is gone – forget it.
                remove(url)
            }
        }
        return removed
    }
}
