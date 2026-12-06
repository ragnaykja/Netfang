import Foundation

// MARK: - Neutral event model

/// Throughput figures of one direction for one interval or for the whole test,
/// seen from the local iperf3 process.
struct IPerfRate: Sendable, Hashable {
    var start: Double
    var end: Double
    var seconds: Double
    var bytes: Double
    var bitsPerSecond: Double
    var retransmits: Int?
    var jitterMs: Double?
    var lostPackets: Int?
    var packets: Int?
    var lostPercent: Double?
    var omitted: Bool
}

/// One reporting interval. `sending` is data this process sends, `receiving` data it receives.
struct IPerfInterval: Sendable, Hashable {
    var sending: IPerfRate?
    var receiving: IPerfRate?
    var streamCount: Int

    var end: Double { max(sending?.end ?? 0, receiving?.end ?? 0) }
    var seconds: Double { sending?.seconds ?? receiving?.seconds ?? 0 }
    var omitted: Bool { (sending?.omitted ?? false) || (receiving?.omitted ?? false) }
}

/// Summary of one direction at the end of a test. Throughput is the value measured by the
/// receiving side, as iperf3 itself reports it.
struct IPerfDirectionSummary: Sendable, Hashable {
    var localIsSender: Bool
    var bitsPerSecond: Double
    var bytesReceived: Double
    var bytesSent: Double
    var seconds: Double
    var retransmits: Int?
    var jitterMs: Double?
    var lostPackets: Int?
    var packets: Int?
    var lostPercent: Double?
}

struct IPerfSummary: Sendable, Hashable {
    var directions: [IPerfDirectionSummary]
    var cpuLocalPercent: Double?
    var cpuRemotePercent: Double?

    var isEmpty: Bool { directions.isEmpty }
    var sending: IPerfDirectionSummary? { directions.first { $0.localIsSender } }
    var receiving: IPerfDirectionSummary? { directions.first { !$0.localIsSender } }
}

struct IPerfStartInfo: Sendable, Hashable {
    var version: String?
    var systemInfo: String?
    var localHost: String?
    var localPort: Int?
    var remoteHost: String?
    var remotePort: Int?
    var transport: TransportProtocol
    var streams: Int
    var duration: Int?
    var reverse: Bool
    var bidirectional: Bool
    var omitSeconds: Int
    var tcpMSS: Int?
}

enum IPerfEvent: Sendable, Hashable {
    case started(IPerfStartInfo)
    case interval(IPerfInterval)
    case finished(IPerfSummary)
    /// iperf3 reported an error (`{"event":"error","data":"…"}`).
    case error(String)
    /// Non-JSON output such as warnings on stderr.
    case diagnostic(String)
}

// MARK: - Parser

/// Parses the line-delimited JSON produced by `iperf3 --json-stream`.
struct IPerfStreamParser: Sendable {
    private let decoder = JSONDecoder()

    init() {}

    /// Parses one output line. Returns `.diagnostic` for non-JSON lines and `nil` for empty lines
    /// or unknown event types.
    func parse(_ line: String) -> IPerfEvent? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8) else {
            return .diagnostic(trimmed)
        }
        guard let header = try? decoder.decode(Header.self, from: data) else {
            return .diagnostic(trimmed)
        }
        do {
            switch header.event {
            case "start":
                let envelope = try decoder.decode(Envelope<StartData>.self, from: data)
                return .started(Self.makeStartInfo(envelope.data))
            case "interval":
                let envelope = try decoder.decode(Envelope<IntervalData>.self, from: data)
                return .interval(Self.makeInterval(envelope.data))
            case "end":
                // After an error iperf3 emits `"data":{}`.
                let envelope = try decoder.decode(Envelope<EndData>.self, from: data)
                return .finished(Self.makeSummary(envelope.data))
            case "error":
                let envelope = try decoder.decode(Envelope<String>.self, from: data)
                return .error(envelope.data)
            default:
                return nil
            }
        } catch {
            return .diagnostic(trimmed)
        }
    }

    // MARK: Mapping

    static func makeStartInfo(_ data: StartData) -> IPerfStartInfo {
        let connection = data.connected?.first
        let test = data.test_start
        return IPerfStartInfo(
            version: data.version,
            systemInfo: data.system_info,
            localHost: connection?.local_host,
            localPort: connection?.local_port,
            remoteHost: connection?.remote_host ?? data.connecting_to?.host ?? data.accepted_connection?.host,
            remotePort: connection?.remote_port ?? data.connecting_to?.port,
            transport: test?.protocol?.uppercased() == "UDP" ? .udp : .tcp,
            streams: test?.num_streams ?? data.connected?.count ?? 1,
            duration: test?.duration,
            reverse: (test?.reverse ?? 0) != 0,
            bidirectional: (test?.bidir ?? 0) != 0,
            omitSeconds: test?.omit ?? 0,
            tcpMSS: data.tcp_mss_default
        )
    }

    static func makeInterval(_ data: IntervalData) -> IPerfInterval {
        var interval = IPerfInterval(sending: nil, receiving: nil, streamCount: data.streams?.count ?? 0)
        for sum in [data.sum, data.sum_bidir_reverse].compactMap({ $0 }) {
            let rate = makeRate(sum)
            if sum.sender ?? true {
                interval.sending = rate
            } else {
                interval.receiving = rate
            }
        }
        return interval
    }

    static func makeRate(_ sum: Sum) -> IPerfRate {
        IPerfRate(
            start: sum.start ?? 0,
            end: sum.end ?? 0,
            seconds: sum.seconds ?? 0,
            bytes: sum.bytes ?? 0,
            bitsPerSecond: sum.bits_per_second ?? 0,
            retransmits: sum.retransmits,
            jitterMs: sum.jitter_ms,
            lostPackets: sum.lost_packets,
            packets: sum.packets,
            lostPercent: sum.lost_percent,
            omitted: sum.omitted ?? false
        )
    }

    static func makeSummary(_ data: EndData) -> IPerfSummary {
        var directions: [IPerfDirectionSummary] = []
        if let forward = makeDirection(sent: data.sum_sent, received: data.sum_received, udp: data.sum) {
            directions.append(forward)
        }
        if let reverse = makeDirection(sent: data.sum_sent_bidir_reverse, received: data.sum_received_bidir_reverse, udp: nil) {
            directions.append(reverse)
        }
        return IPerfSummary(
            directions: directions,
            cpuLocalPercent: data.cpu_utilization_percent?.host_total,
            cpuRemotePercent: data.cpu_utilization_percent?.remote_total
        )
    }

    private static func makeDirection(sent: Sum?, received: Sum?, udp: Sum?) -> IPerfDirectionSummary? {
        // The "sender" flag is reliable in `sum` (UDP) and `sum_sent` (TCP); for UDP iperf3 marks
        // `sum_received` as receiver even when the local side sends.
        guard let reference = udp ?? sent ?? received else { return nil }
        // UDP: "sum" carries the receiver statistics (jitter, loss) as seen at the end of the test.
        let lossSource = udp ?? received
        return IPerfDirectionSummary(
            localIsSender: reference.sender ?? true,
            bitsPerSecond: received?.bits_per_second ?? reference.bits_per_second ?? 0,
            bytesReceived: received?.bytes ?? 0,
            bytesSent: sent?.bytes ?? 0,
            seconds: received?.seconds ?? reference.seconds ?? 0,
            retransmits: sent?.retransmits,
            jitterMs: lossSource?.jitter_ms,
            lostPackets: lossSource?.lost_packets,
            packets: lossSource?.packets,
            lostPercent: lossSource?.lost_percent
        )
    }

    // MARK: Raw JSON

    struct Header: Decodable { let event: String }

    struct Envelope<T: Decodable>: Decodable {
        let event: String
        let data: T
    }

    struct HostPort: Decodable {
        let host: String?
        let port: Int?
    }

    struct Connected: Decodable {
        let local_host: String?
        let local_port: Int?
        let remote_host: String?
        let remote_port: Int?
    }

    struct TestStart: Decodable {
        let `protocol`: String?
        let num_streams: Int?
        let omit: Int?
        let duration: Int?
        let reverse: Int?
        let bidir: Int?
    }

    struct StartData: Decodable {
        let connected: [Connected]?
        let version: String?
        let system_info: String?
        let connecting_to: HostPort?
        let accepted_connection: HostPort?
        let test_start: TestStart?
        let tcp_mss_default: Int?
    }

    struct Sum: Decodable {
        let start: Double?
        let end: Double?
        let seconds: Double?
        let bytes: Double?
        let bits_per_second: Double?
        let retransmits: Int?
        let jitter_ms: Double?
        let lost_packets: Int?
        let packets: Int?
        let lost_percent: Double?
        let omitted: Bool?
        let sender: Bool?
    }

    struct StreamItem: Decodable {}

    struct IntervalData: Decodable {
        let streams: [StreamItem]?
        let sum: Sum?
        let sum_bidir_reverse: Sum?
    }

    struct CPU: Decodable {
        let host_total: Double?
        let remote_total: Double?
    }

    struct EndData: Decodable {
        let sum: Sum?
        let sum_sent: Sum?
        let sum_received: Sum?
        let sum_sent_bidir_reverse: Sum?
        let sum_received_bidir_reverse: Sum?
        let cpu_utilization_percent: CPU?
    }
}

// MARK: - Client perspective

extension IPerfInterval {
    /// Converts an interval reported by the *client* into a throughput point.
    func clientPoint() -> ThroughputPoint {
        let receivingRate = receiving
        return ThroughputPoint(
            t: end,
            duration: seconds,
            uploadBps: sending?.bitsPerSecond,
            downloadBps: receivingRate?.bitsPerSecond,
            retransmits: sending?.retransmits,
            jitterMs: receivingRate?.jitterMs,
            lostPercent: receivingRate?.lostPercent,
            omitted: omitted
        )
    }
}
