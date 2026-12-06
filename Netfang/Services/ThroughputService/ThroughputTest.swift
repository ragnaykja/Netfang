import Darwin
import Foundation

/// How the throughput between this Mac and a target is measured.
enum ThroughputMethod: String, CaseIterable, Identifiable, Codable, Sendable {
    /// Netfang checks the target and picks the best available method.
    case automatic
    /// iperf3 server on the target – most precise, supports UDP and parallel streams.
    case iperf3
    /// Uses the SSH login of the target (NAS, Raspberry Pi, Linux, Mac). Nothing to install.
    case ssh
    /// Downloads a large file from a web server on the target. Download direction only.
    case http

    var id: String { rawValue }

    var title: String {
        switch self {
        case .automatic: String(localized: "Automatic")
        case .iperf3: "iPerf3"
        case .ssh: "SSH"
        case .http: "HTTP"
        }
    }

    var symbolName: String {
        switch self {
        case .automatic: "wand.and.stars"
        case .iperf3: "speedometer"
        case .ssh: "terminal"
        case .http: "globe"
        }
    }

    var explanation: String {
        switch self {
        case .automatic:
            String(localized: "Netfang checks which services the device offers and picks the best way to measure.")
        case .iperf3:
            String(localized: "Most precise method. Requires an iPerf3 server on the device.")
        case .ssh:
            String(localized: "Uses the SSH login of the device – nothing needs to be installed. Works with most NAS, Raspberry Pi, Linux computers and Macs.")
        case .http:
            String(localized: "Downloads a large file from a web server on the device. Measures the download direction only.")
        }
    }

    var supportedDirections: [TransferDirection] {
        switch self {
        case .http: [.download]
        default: TransferDirection.allCases
        }
    }
}

/// Events of an SSH or HTTP throughput test.
enum ThroughputTestEvent: Sendable, Equatable {
    /// Information about the connection, e.g. the remote system or the file size.
    case info(String)
    /// One measurement interval. Values are measured, never smoothed.
    case sample(ThroughputPoint)
    /// Final result per direction. `nil` if the direction was not measured.
    case finished(ThroughputResult)
}

struct ThroughputResult: Sendable, Equatable {
    var uploadBps: Double?
    var downloadBps: Double?
    var uploadBytes: Int64 = 0
    var downloadBytes: Int64 = 0
    var seconds: Double = 0
}

/// Thread-safe byte counter for one direction. I/O threads add, the sampler reads.
final class ByteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Int64 = 0

    func add(_ count: Int) {
        lock.withLock { bytes += Int64(count) }
    }

    var value: Int64 { lock.withLock { bytes } }
}

/// Converts byte counters into throughput samples at a fixed interval.
/// The rate of every interval is (bytes in the interval × 8) / (exact elapsed time).
struct RateSampler {
    private(set) var startTime: UInt64
    private var lastTime: UInt64
    private var lastUpload: Int64 = 0
    private var lastDownload: Int64 = 0

    init(now: UInt64 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) {
        startTime = now
        lastTime = now
    }

    /// Returns the sample for the interval since the previous call.
    mutating func sample(upload: Int64?, download: Int64?, now: UInt64 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) -> ThroughputPoint {
        let seconds = max(Double(now &- lastTime) / 1e9, 1e-6)
        var point = ThroughputPoint(t: Double(now &- startTime) / 1e9, duration: seconds)
        if let upload {
            point.uploadBps = Double(upload - lastUpload) * 8 / seconds
            lastUpload = upload
        }
        if let download {
            point.downloadBps = Double(download - lastDownload) * 8 / seconds
            lastDownload = download
        }
        lastTime = now
        return point
    }

    func elapsed(now: UInt64 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) -> Double {
        Double(now &- startTime) / 1e9
    }
}

/// Host names that belong to the local network (used to decide whether a self-signed
/// certificate may be accepted).
enum LocalAddress {
    static func isLocal(_ host: String) -> Bool {
        let lower = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if IPv4.isValid(lower) { return IPv4.isLocalNetwork(lower) || lower.hasPrefix("127.") }
        if IPv6.isValid(lower) {
            return lower == "::1" || lower.hasPrefix("fe80") || lower.hasPrefix("fc") || lower.hasPrefix("fd")
        }
        // Single-label names and mDNS/home domains resolve inside the LAN.
        if !lower.contains(".") { return true }
        return [".local", ".lan", ".home", ".home.arpa", ".fritz.box", ".localdomain", ".internal"].contains { lower.hasSuffix($0) }
    }
}
