import Foundation
import Testing
@testable import Netfang

/// Integration tests that run real processes and sockets on the loopback interface.
/// iperf3 tests are skipped when no iperf3 binary is available.
@Suite("Integration", .serialized)
struct IntegrationTests {
    // MARK: Process management

    @Test func managedProcessDeliversLinesAndExitStatus() async throws {
        let process = ManagedProcess(executableURL: URL(filePath: "/bin/sh"), arguments: ["-c", "echo one; echo two 1>&2; printf three; exit 3"])
        var stdout: [String] = []
        var stderr: [String] = []
        var status: Int32?
        for await output in try process.start() {
            switch output {
            case .stdout(let line): stdout.append(line)
            case .stderr(let line): stderr.append(line)
            case .terminated(let code, _): status = code
            }
        }
        #expect(stdout == ["one", "three"])
        #expect(stderr == ["two"])
        #expect(status == 3)
    }

    @Test func cancellingTheConsumerTerminatesTheProcess() async throws {
        let process = ManagedProcess(executableURL: URL(filePath: "/bin/sleep"), arguments: ["30"])
        let stream = try process.start()
        let started = Date()
        let task = Task {
            var last: ProcessOutput?
            for await output in stream { last = output }
            return last
        }
        try await Task.sleep(for: .milliseconds(200))
        process.terminate()
        let last = await task.value
        #expect(Date().timeIntervalSince(started) < 10)
        if case .terminated(_, let signaled) = last {
            #expect(signaled)
        } else {
            Issue.record("process did not report termination")
        }
    }

    // MARK: Latency

    @Test func icmpPingToLoopback() async throws {
        let result = await LatencyService().measure(host: "127.0.0.1", method: .icmp, port: 0, timeout: .seconds(2))
        #expect(result.isSuccess, "ICMP failed: \(result.errorMessage ?? "-")")
        if let rtt = result.rttMs {
            #expect(rtt >= 0 && rtt < 100)
        }
    }

    @Test func tcpPingToClosedPortCountsAsReachable() async {
        let port = TestSupport.freePort()
        let outcome = await TCPConnectProbe.connect(host: "127.0.0.1", port: port, timeout: .seconds(2))
        guard case .refused(let rtt) = outcome else {
            Issue.record("expected refused, got \(outcome)")
            return
        }
        #expect(rtt >= 0)
        let probe = await IPerfProbe().probe(host: "127.0.0.1", port: port, timeout: .seconds(2))
        #expect(probe == .portClosed)
    }

    @Test func latencyMonitorProducesSamples() async {
        let stream = LatencyService().monitor(host: "127.0.0.1", method: .icmp, port: 0, interval: .milliseconds(100), timeout: .seconds(1))
        var points: [LatencyPoint] = []
        for await point in stream {
            points.append(point)
            if points.count == 5 { break }
        }
        #expect(points.count == 5)
        #expect(points.allSatisfy { $0.rttMs != nil })
        #expect(zip(points, points.dropFirst()).allSatisfy { $0.t < $1.t })
    }

    // MARK: File transfer

    @Test func fileTransferMeasuresAndCleansUp() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "netfang-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // A file of the user that must never be touched.
        let foreign = directory.appending(path: "Netfang-Testdatei-foreign.bin")
        try Data("keep".utf8).write(to: foreign)

        let configuration = FileTransferConfiguration(directory: directory, fileSizeBytes: 32 * 1024 * 1024, mode: .readWrite, repetitions: 2, blockSize: 1024 * 1024)
        var results: [FileTransferPhaseResult] = []
        var removed: Int?
        for try await event in FileTransferService().run(configuration) {
            switch event {
            case .phaseFinished(let result): results.append(result)
            case .cleanupFinished(let count): removed = count
            default: break
            }
        }
        #expect(results.count == 4)
        #expect(results.filter { $0.phase == .write }.count == 2)
        #expect(results.filter { $0.phase == .read }.count == 2)
        #expect(results.allSatisfy { $0.bytes == 32 * 1024 * 1024 && $0.bitsPerSecond > 0 })
        #expect(removed == 2)
        let remaining = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(remaining == ["Netfang-Testdatei-foreign.bin"])
    }

    @Test func fileTransferCleansUpAfterCancellation() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "netfang-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let configuration = FileTransferConfiguration(directory: directory, fileSizeBytes: 2 * 1024 * 1024 * 1024, mode: .write, blockSize: 4 * 1024 * 1024)
        let task = Task {
            var sawCleanup = false
            do {
                for try await event in FileTransferService().run(configuration) {
                    if case .cleanupFinished = event { sawCleanup = true }
                }
            } catch {}
            return sawCleanup
        }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        _ = await task.value
        // Give the detached worker a moment to delete the file.
        for _ in 0..<50 {
            if (try FileManager.default.contentsOfDirectory(atPath: directory.path)).isEmpty { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    @Test func testDataIsIncompressibleAndUnique() {
        let generator = TestDataGenerator(blockSize: 64 * 1024)
        let first = generator.withBlock(index: 0) { Data($0) }
        let second = generator.withBlock(index: 1) { Data($0) }
        #expect(first != second)
        // zlib cannot shrink random data noticeably.
        let compressed = try? (first as NSData).compressed(using: .zlib) as Data
        #expect((compressed?.count ?? 0) > first.count * 95 / 100)
    }

    // MARK: iperf3

    @Test(.enabled(if: TestSupport.hasIPerf, "iperf3 not installed"))
    func iperfServerProbe() async throws {
        let server = try LocalIPerfServer()
        defer { server.stop() }
        try await server.waitUntilReady()
        let status = await IPerfProbe().probe(host: "127.0.0.1", port: server.port, timeout: .seconds(3))
        #expect(status == .ready)
    }

    @Test(.enabled(if: TestSupport.hasIPerf, "iperf3 not installed"), arguments: [TransferDirection.upload, .download, .bidirectional])
    func iperfClientAgainstLocalServer(direction: TransferDirection) async throws {
        let server = try LocalIPerfServer()
        defer { server.stop() }
        try await server.waitUntilReady()

        let path = try #require(TestSupport.iperfPath)
        let client = IPerfClientService(customPath: { path })
        let configuration = SpeedTestConfiguration(host: "127.0.0.1", port: server.port, duration: 2, parallelStreams: 2, direction: direction)

        var intervals: [IPerfInterval] = []
        var summary: IPerfSummary?
        var start: IPerfStartInfo?
        for try await event in client.run(configuration) {
            switch event {
            case .started(let info): start = info
            case .interval(let interval): intervals.append(interval)
            case .finished(let s): summary = s
            default: break
            }
        }
        #expect(start?.streams == 2)
        #expect(intervals.count >= 2)
        let result = try #require(summary)
        switch direction {
        case .upload:
            #expect(result.sending?.bitsPerSecond ?? 0 > 0)
            #expect(result.receiving == nil)
            #expect(intervals.allSatisfy { $0.clientPoint().uploadBps != nil })
        case .download:
            #expect(result.receiving?.bitsPerSecond ?? 0 > 0)
            #expect(result.sending == nil)
            #expect(intervals.allSatisfy { $0.clientPoint().downloadBps != nil })
        case .bidirectional:
            #expect(result.sending?.bitsPerSecond ?? 0 > 0)
            #expect(result.receiving?.bitsPerSecond ?? 0 > 0)
        }
    }

    @Test(.enabled(if: TestSupport.hasIPerf, "iperf3 not installed"))
    func udpReportsJitterAndLoss() async throws {
        let server = try LocalIPerfServer()
        defer { server.stop() }
        try await server.waitUntilReady()
        let path = try #require(TestSupport.iperfPath)
        let client = IPerfClientService(customPath: { path })
        let configuration = SpeedTestConfiguration(host: "127.0.0.1", port: server.port, duration: 2, transport: .udp, direction: .download, udpBandwidthMbps: 50)
        var summary: IPerfSummary?
        for try await event in client.run(configuration) {
            if case .finished(let s) = event { summary = s }
        }
        let download = try #require(summary?.receiving)
        #expect(download.jitterMs != nil)
        #expect(download.lostPercent != nil)
        // 50 Mbit/s target – the measured rate must be in that order of magnitude.
        #expect(download.bitsPerSecond > 30e6 && download.bitsPerSecond < 70e6)
    }

    @Test(.enabled(if: TestSupport.hasIPerf, "iperf3 not installed"))
    func connectionErrorIsClassified() async throws {
        let path = try #require(TestSupport.iperfPath)
        let client = IPerfClientService(customPath: { path })
        let configuration = SpeedTestConfiguration(host: "127.0.0.1", port: TestSupport.freePort(), duration: 1)
        do {
            for try await _ in client.run(configuration) {}
            Issue.record("expected an error")
        } catch let error as IPerfError {
            if case .connectionFailed = error {} else { Issue.record("unexpected error \(error)") }
        }
    }

    /// Validation against the reference: the same test through Netfang's parser and through
    /// `iperf3 -J` must report the same kind of figures. Both runs use the same local server and
    /// parameters; loopback throughput fluctuates, so the comparison allows a wide tolerance and
    /// mainly verifies that the parser picks the right fields (receiver-side sum, correct direction).
    @Test(.enabled(if: TestSupport.hasIPerf, "iperf3 not installed"))
    func matchesDirectIperfJSONOutput() async throws {
        let server = try LocalIPerfServer()
        defer { server.stop() }
        try await server.waitUntilReady()
        let path = try #require(TestSupport.iperfPath)

        // Direct run with classic JSON output.
        let direct = ManagedProcess(executableURL: URL(filePath: path), arguments: ["-c", "127.0.0.1", "-p", String(server.port), "-t", "2", "-R", "-b", "200M", "-J"])
        var json = ""
        for await output in try direct.start() {
            if case .stdout(let line) = output { json += line + "\n" }
        }
        let object = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let end = try #require(object["end"] as? [String: Any])
        let received = try #require(end["sum_received"] as? [String: Any])
        let referenceBps = try #require(received["bits_per_second"] as? Double)

        try await Task.sleep(for: .milliseconds(300))

        // Same test through Netfang (rate-limited so that both runs are comparable).
        let client = IPerfClientService(customPath: { path })
        var configuration = SpeedTestConfiguration(host: "127.0.0.1", port: server.port, duration: 2, direction: .download)
        configuration.tcpBandwidthLimitMbps = 200
        var summary: IPerfSummary?
        var points: [ThroughputPoint] = []
        for try await event in client.run(configuration) {
            switch event {
            case .interval(let interval): points.append(interval.clientPoint())
            case .finished(let s): summary = s
            default: break
            }
        }
        let netfangBps = try #require(summary?.receiving?.bitsPerSecond)
        #expect(abs(netfangBps - referenceBps) / referenceBps < 0.1, "Netfang \(netfangBps) vs iperf3 \(referenceBps)")

        // The live intervals must average to the same value as the summary (no smoothing).
        let stats = ThroughputStatistics.compute(points, series: .download)
        let average = try #require(stats.average)
        #expect(abs(average - netfangBps) / netfangBps < 0.1)
    }
}
