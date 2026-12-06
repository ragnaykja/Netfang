import Foundation
import Network

struct PingResult: Sendable, Equatable {
    var rttMs: Double?
    var errorMessage: String?
    var resolvedAddress: String?

    var isSuccess: Bool { rttMs != nil }
}

/// Measures round-trip latency to a host.
protocol LatencyProbing: Sendable {
    /// Single measurement.
    func measure(host: String, method: PingMethod, port: Int, timeout: Duration) async -> PingResult
    /// Continuous measurement; one `LatencyPoint` per interval until the consuming task is cancelled.
    func monitor(host: String, method: PingMethod, port: Int, interval: Duration, timeout: Duration) -> AsyncStream<LatencyPoint>
}

final class LatencyService: LatencyProbing {
    func measure(host: String, method: PingMethod, port: Int, timeout: Duration) async -> PingResult {
        switch method {
        case .icmp:
            do {
                let address = try await Self.resolve(host)
                let session = try ICMPSession(address: address)
                defer { session.close() }
                let rtt = try await session.ping(timeout: timeout.timeInterval)
                return PingResult(rttMs: rtt, errorMessage: rtt == nil ? String(localized: "Timeout") : nil, resolvedAddress: address.numericHost)
            } catch {
                return PingResult(rttMs: nil, errorMessage: error.localizedDescription)
            }
        case .tcp:
            return await TCPConnectProbe.measure(host: host, port: port, timeout: timeout)
        }
    }

    func monitor(host: String, method: PingMethod, port: Int, interval: Duration, timeout: Duration) -> AsyncStream<LatencyPoint> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1000)) { continuation in
            let task = Task.detached(priority: .userInitiated) {
                let clock = ContinuousClock()
                let startInstant = clock.now
                let startDate = Date()
                var session: ICMPSession?
                var nextTick = clock.now
                defer { session?.close() }

                while !Task.isCancelled {
                    let sampleInstant = clock.now
                    var rtt: Double?
                    switch method {
                    case .icmp:
                        if session == nil, let address = try? await Self.resolve(host) {
                            session = try? ICMPSession(address: address)
                        }
                        if let current = session {
                            do {
                                rtt = try await current.ping(timeout: min(timeout, interval).timeInterval)
                            } catch {
                                // Recreate the socket on the next probe (e.g. after an interface change).
                                current.close()
                                session = nil
                            }
                        }
                    case .tcp:
                        rtt = await TCPConnectProbe.measure(host: host, port: port, timeout: min(timeout, interval)).rttMs
                    }
                    if Task.isCancelled { break }
                    let elapsed = (sampleInstant - startInstant).timeInterval
                    continuation.yield(LatencyPoint(t: elapsed, date: startDate.addingTimeInterval(elapsed), rttMs: rtt))

                    nextTick = nextTick.advanced(by: interval)
                    if nextTick < clock.now { nextTick = clock.now }
                    try? await Task.sleep(until: nextTick, clock: clock)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    static func resolve(_ host: String) async throws -> ResolvedAddress {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    continuation.resume(returning: try ResolvedAddress.resolve(host))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

/// Outcome of a TCP connection attempt.
enum TCPConnectOutcome: Sendable, Equatable {
    /// Handshake completed – something listens on the port.
    case open(rttMs: Double, remoteAddress: String?)
    /// The host answered with RST – reachable, but the port is closed.
    case refused(rttMs: Double)
    case failed(String)
    case timeout

    var rttMs: Double? {
        switch self {
        case .open(let rtt, _), .refused(let rtt): rtt
        default: nil
        }
    }

    var isOpen: Bool {
        if case .open = self { return true }
        return false
    }
}

/// TCP connection probes with Network.framework. Used for TCP latency ("TCP ping") – a refused
/// connection is a valid answer as well, the host is reachable even if nothing listens – and for
/// checking open ports during discovery.
enum TCPConnectProbe {
    static func measure(host: String, port: Int, timeout: Duration) async -> PingResult {
        switch await connect(host: host, port: port, timeout: timeout) {
        case .open(let rtt, let remote): PingResult(rttMs: rtt, resolvedAddress: remote)
        case .refused(let rtt): PingResult(rttMs: rtt)
        case .failed(let message): PingResult(rttMs: nil, errorMessage: message)
        case .timeout: PingResult(rttMs: nil, errorMessage: String(localized: "Timeout"))
        }
    }

    static func connect(host: String, port: Int, timeout: Duration) async -> TCPConnectOutcome {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)), !host.isEmpty else {
            return .failed(String(localized: "Invalid port"))
        }
        let parameters = NWParameters.tcp
        if let options = parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            options.connectionTimeout = max(1, Int(timeout.timeInterval.rounded(.up)))
            options.noDelay = true
        }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: parameters)
        return await TCPProbeOperation(connection: connection).run(timeout: timeout)
    }
}

private final class TCPProbeOperation: @unchecked Sendable {
    private let connection: NWConnection
    private let lock = NSLock()
    private var continuation: CheckedContinuation<TCPConnectOutcome, Never>?
    private var finished = false
    private var startTime: UInt64 = 0
    private let queue = DispatchQueue(label: "app.netfang.tcp-probe")

    init(connection: NWConnection) {
        self.connection = connection
    }

    func run(timeout: Duration) async -> TCPConnectOutcome {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let alreadyFinished = lock.withLock {
                    if finished { return true }
                    self.continuation = continuation
                    return false
                }
                if alreadyFinished {
                    continuation.resume(returning: .timeout)
                    return
                }
                connection.stateUpdateHandler = { [weak self] state in self?.handle(state) }
                startTime = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + timeout.timeInterval) { [weak self] in
                    self?.finish(.timeout)
                }
            }
        } onCancel: {
            finish(.timeout)
        }
    }

    private func elapsedMs() -> Double {
        Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - startTime) / 1e6
    }

    private func handle(_ state: NWConnection.State) {
        switch state {
        case .ready:
            var remote: String?
            if case .hostPort(let host, _)? = connection.currentPath?.remoteEndpoint {
                remote = "\(host)"
            }
            finish(.open(rttMs: elapsedMs(), remoteAddress: remote))
        case .waiting(let error), .failed(let error):
            if case .posix(let code) = error, code == .ECONNREFUSED {
                finish(.refused(rttMs: elapsedMs()))
            } else if case .posix(let code) = error, code == .ETIMEDOUT {
                finish(.timeout)
            } else {
                finish(.failed(error.localizedDescription))
            }
        default:
            break
        }
    }

    private func finish(_ outcome: TCPConnectOutcome) {
        let continuation: CheckedContinuation<TCPConnectOutcome, Never>? = lock.withLock {
            guard !finished else { return nil }
            finished = true
            defer { self.continuation = nil }
            return self.continuation
        }
        guard let continuation else { return }
        connection.stateUpdateHandler = nil
        connection.cancel()
        continuation.resume(returning: outcome)
    }
}

extension Duration {
    var timeInterval: TimeInterval {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
