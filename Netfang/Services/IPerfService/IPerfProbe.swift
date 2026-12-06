import Foundation
import Network

/// Checks whether an iperf3 server is listening on a host without running a test.
protocol IPerfServerProbing: Sendable {
    func probe(host: String, port: Int, timeout: Duration) async -> IPerfServerStatus
}

/// Probe based on the iperf3 control protocol:
/// 1. open a TCP connection to the control port,
/// 2. send a 37-byte cookie (36 characters + NUL),
/// 3. read one state byte: `PARAM_EXCHANGE` (9) means the server is ready, `ACCESS_DENIED` (-1)
///    means it is busy with another test.
/// The connection is closed afterwards; the server logs an aborted parameter exchange and
/// returns to listening.
struct IPerfProbe: IPerfServerProbing {
    static let paramExchange: UInt8 = 9
    static let accessDenied: UInt8 = 0xFF
    static let cookieLength = 37

    func probe(host: String, port: Int, timeout: Duration = .seconds(3)) async -> IPerfServerStatus {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)), !host.isEmpty else {
            return .unreachable
        }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        let operation = ProbeOperation(connection: connection)
        return await operation.run(timeout: timeout)
    }

    /// A random cookie in iperf3's alphabet.
    static func makeCookie() -> Data {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567".utf8)
        var bytes = (0..<(cookieLength - 1)).map { _ in alphabet.randomElement()! }
        bytes.append(0)
        return Data(bytes)
    }

    static func interpret(stateByte: UInt8) -> IPerfServerStatus {
        switch stateByte {
        case paramExchange: .ready
        case accessDenied: .busy
        default: .notIperf
        }
    }
}

/// Wraps the callback-based NWConnection flow and guarantees a single result.
private final class ProbeOperation: @unchecked Sendable {
    private let connection: NWConnection
    private let lock = NSLock()
    private var continuation: CheckedContinuation<IPerfServerStatus, Never>?
    private var finished = false
    private var connected = false
    private let queue = DispatchQueue(label: "app.netfang.iperf-probe")

    init(connection: NWConnection) {
        self.connection = connection
    }

    func run(timeout: Duration) async -> IPerfServerStatus {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let alreadyFinished = lock.withLock {
                    if finished { return true }
                    self.continuation = continuation
                    return false
                }
                if alreadyFinished {
                    continuation.resume(returning: .unknown)
                    return
                }
                connection.stateUpdateHandler = { [weak self] state in
                    self?.handle(state)
                }
                connection.start(queue: queue)
                let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
                queue.asyncAfter(deadline: .now() + seconds) { [weak self] in
                    guard let self else { return }
                    let wasConnected = self.lock.withLock { self.connected }
                    self.finish(wasConnected ? .notIperf : .unreachable)
                }
            }
        } onCancel: {
            finish(.unknown)
        }
    }

    private func handle(_ state: NWConnection.State) {
        switch state {
        case .ready:
            lock.withLock { connected = true }
            connection.send(content: IPerfProbe.makeCookie(), completion: .contentProcessed { [weak self] error in
                if error != nil {
                    self?.finish(.notIperf)
                    return
                }
                self?.receiveState()
            })
        case .waiting(let error), .failed(let error):
            finish(Self.status(for: error))
        default:
            break
        }
    }

    private func receiveState() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] data, _, isComplete, error in
            if let byte = data?.first {
                self?.finish(IPerfProbe.interpret(stateByte: byte))
            } else if isComplete || error != nil {
                // Connection closed without an answer – something else is listening.
                self?.finish(.notIperf)
            }
        }
    }

    static func status(for error: NWError) -> IPerfServerStatus {
        if case .posix(let code) = error, code == .ECONNREFUSED {
            return .portClosed
        }
        return .unreachable
    }

    private func finish(_ status: IPerfServerStatus) {
        let continuation: CheckedContinuation<IPerfServerStatus, Never>? = lock.withLock {
            guard !finished else { return nil }
            finished = true
            defer { self.continuation = nil }
            return self.continuation
        }
        guard let continuation else { return }
        connection.stateUpdateHandler = nil
        connection.cancel()
        continuation.resume(returning: status)
    }
}
