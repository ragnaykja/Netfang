import Foundation
import Network

/// What a device offers for throughput measurements.
struct MethodAvailability: Sendable, Equatable {
    var host: String
    var iperfPort: Int
    var iperf: IPerfServerStatus
    var sshPort: Int
    /// SSH identification string (e.g. "SSH-2.0-OpenSSH_9.6"), `nil` if no SSH server answered.
    var sshBanner: String?
    /// Open web ports (HTTP/HTTPS, incl. typical NAS ports).
    var webPorts: [Int]

    var hasSSH: Bool { sshBanner != nil }
    var hasWeb: Bool { !webPorts.isEmpty }

    /// Best method that works without further input, in order of precision.
    var recommended: ThroughputMethod? {
        if iperf == .ready { return .iperf3 }
        if hasSSH { return .ssh }
        if hasWeb { return .http }
        return nil
    }

    func isAvailable(_ method: ThroughputMethod) -> Bool {
        switch method {
        case .automatic: recommended != nil
        case .iperf3: iperf == .ready || iperf == .busy
        case .ssh: hasSSH
        case .http: hasWeb
        }
    }
}

protocol ThroughputMethodDetecting: Sendable {
    func detect(host: String, iperfPort: Int, sshPort: Int) async -> MethodAvailability
}

/// Checks the services of a device in parallel (about 3 seconds at most). Only connections are
/// opened; nothing is logged in or transferred.
struct ThroughputMethodDetector: ThroughputMethodDetecting {
    static let webPortCandidates = [80, 443, 5000, 5001, 8080, 8443]
    var probe: IPerfServerProbing = IPerfProbe()

    func detect(host: String, iperfPort: Int, sshPort: Int = 22) async -> MethodAvailability {
        async let iperf = probe.probe(host: host, port: iperfPort, timeout: .seconds(3))
        async let banner = ServiceBanner.read(host: host, port: sshPort, timeout: .seconds(3))
        async let web = Self.openPorts(host: host, ports: Self.webPortCandidates)
        let sshBanner = await banner
        return await MethodAvailability(
            host: host,
            iperfPort: iperfPort,
            iperf: iperf,
            sshPort: sshPort,
            sshBanner: sshBanner.flatMap { $0.hasPrefix("SSH-") ? $0 : nil },
            webPorts: web
        )
    }

    static func openPorts(host: String, ports: [Int]) async -> [Int] {
        await withTaskGroup(of: Int?.self) { group in
            for port in ports {
                group.addTask {
                    await TCPConnectProbe.connect(host: host, port: port, timeout: .seconds(2)).isOpen ? port : nil
                }
            }
            var open: [Int] = []
            for await port in group {
                if let port { open.append(port) }
            }
            return open.sorted()
        }
    }

    /// Suggests download links to try on a device's web server.
    static func suggestedURL(host: String, webPorts: [Int]) -> String {
        let hostPart = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        if webPorts.contains(443) { return "https://\(hostPart)/" }
        if webPorts.contains(80) { return "http://\(hostPart)/" }
        if let port = webPorts.first {
            let scheme = [5001, 8443].contains(port) ? "https" : "http"
            return "\(scheme)://\(hostPart):\(port)/"
        }
        return "http://\(hostPart)/"
    }
}

/// Reads the first line a server sends after connecting (SSH identification string).
enum ServiceBanner {
    static func read(host: String, port: Int, timeout: Duration) async -> String? {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)), !host.isEmpty else { return nil }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        return await BannerOperation(connection: connection).run(timeout: timeout)
    }

    /// Extracts the first line (without CR/LF) of a banner.
    static func firstLine(of data: Data) -> String? {
        guard let text = String(data: data.prefix(255), encoding: .utf8) ?? String(data: data.prefix(255), encoding: .isoLatin1) else { return nil }
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init)
        return line?.trimmingCharacters(in: .whitespaces)
    }
}

private final class BannerOperation: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "app.netfang.banner")
    private var continuation: CheckedContinuation<String?, Never>?
    private var finished = false

    init(connection: NWConnection) {
        self.connection = connection
    }

    func run(timeout: Duration) async -> String? {
        await withCheckedContinuation { continuation in
            queue.async {
                self.continuation = continuation
                // The handler is removed in finish(), which breaks the reference cycle.
                self.connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        self.connection.receive(minimumIncompleteLength: 1, maximumLength: 255) { data, _, _, _ in
                            self.queue.async { self.finish(data.flatMap(ServiceBanner.firstLine)) }
                        }
                    case .failed, .cancelled:
                        self.finish(nil)
                    case .waiting:
                        self.finish(nil)
                    default:
                        break
                    }
                }
                self.connection.start(queue: self.queue)
                self.queue.asyncAfter(deadline: .now() + timeout.timeInterval) { self.finish(nil) }
            }
        }
    }

    private func finish(_ value: String?) {
        guard !finished else { return }
        finished = true
        connection.stateUpdateHandler = nil
        connection.cancel()
        continuation?.resume(returning: value)
        continuation = nil
    }
}
