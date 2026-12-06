import Foundation
@testable import Netfang

/// Helpers shared by the tests.
enum TestSupport {
    private final class BundleToken {}

    /// Loads a fixture file (real iperf3 output captured with iperf 3.21).
    static func fixtureLines(_ name: String) throws -> [String] {
        let url = try fixtureURL(name)
        return try String(contentsOf: url, encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init)
    }

    static func fixtureURL(_ name: String) throws -> URL {
        var bundles: [Bundle] = [Bundle(for: BundleToken.self)]
        #if SWIFT_PACKAGE
        bundles.insert(Bundle.module, at: 0)
        #endif
        for bundle in bundles {
            if let url = bundle.url(forResource: name, withExtension: "jsonl", subdirectory: "Fixtures")
                ?? bundle.url(forResource: name, withExtension: "jsonl") {
                return url
            }
        }
        // Fallback: source tree (useful when running from Xcode without resources).
        let source = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "Fixtures/\(name).jsonl")
        if FileManager.default.fileExists(atPath: source.path) { return source }
        throw CocoaError(.fileNoSuchFile)
    }

    static func parse(_ name: String) throws -> [IPerfEvent] {
        let parser = IPerfStreamParser()
        return try fixtureLines(name).compactMap(parser.parse)
    }

    /// Path of an iperf3 executable on this machine, if any (bundled or system).
    static let iperfPath: String? = {
        IPerfLocator.candidates(customPath: nil)
            .map(\.0.path)
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }()

    static var hasIPerf: Bool { iperfPath != nil }

    /// A free TCP port on the loopback interface.
    static func freePort() -> Int {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, length) } }
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) } }
        return Int(UInt16(bigEndian: address.sin_port))
    }
}

/// An iperf3 server on 127.0.0.1 for integration tests.
final class LocalIPerfServer {
    let port: Int
    private let process: ManagedProcess
    private var drainTask: Task<Void, Never>?

    init() throws {
        guard let path = TestSupport.iperfPath else { throw CocoaError(.fileNoSuchFile) }
        port = TestSupport.freePort()
        process = ManagedProcess(executableURL: URL(filePath: path), arguments: ["-s", "-p", String(port), "-B", "127.0.0.1"])
        let stream = try process.start()
        drainTask = Task { for await _ in stream {} }
    }

    /// Waits until the server accepts connections.
    func waitUntilReady() async throws {
        for _ in 0..<50 {
            if case .open = await TCPConnectProbe.connect(host: "127.0.0.1", port: port, timeout: .milliseconds(200)) {
                // Close the probe connection gracefully and give the server a moment.
                try await Task.sleep(for: .milliseconds(300))
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw CancellationError()
    }

    func stop() {
        process.terminate()
        drainTask?.cancel()
    }

    deinit { stop() }
}
