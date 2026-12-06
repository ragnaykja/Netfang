import Foundation

/// Parameters of an iperf3 client test.
struct SpeedTestConfiguration: Codable, Hashable, Sendable {
    var host: String
    var port: Int = 5201
    /// Test duration in seconds.
    var duration: Int = 10
    var parallelStreams: Int = 1
    var transport: TransportProtocol = .tcp
    var direction: TransferDirection = .download
    /// Target bandwidth for UDP in Mbit/s (iperf3 `-b`). Required for UDP.
    var udpBandwidthMbps: Double = 100
    /// Optional target bandwidth limit for TCP in Mbit/s (0 = unlimited).
    var tcpBandwidthLimitMbps: Double = 0
    /// Reporting interval in seconds (iperf3 `-i`).
    var reportInterval: Double = 1.0
    /// BSD name of the local interface to use (e.g. `en0`); `nil` = system routing.
    var interfaceName: String?
    /// Local address to bind to (derived from the interface).
    var bindAddress: String?
    var ipVersion: IPVersionPreference = .automatic
    /// Seconds to omit at the start (TCP slow start), iperf3 `-O`.
    var omitSeconds: Int = 0
    var connectTimeoutMs: Int = 3000

    static let minimumInterval = 0.1
    static let maximumDuration = 86_400

    /// Validates the configuration and returns user-facing problems.
    func validationErrors() -> [String] {
        var errors: [String] = []
        if host.trimmingCharacters(in: .whitespaces).isEmpty {
            errors.append(String(localized: "Please choose a target device."))
        }
        if !(1...65535).contains(port) {
            errors.append(String(localized: "The port must be between 1 and 65535."))
        }
        if !(1...Self.maximumDuration).contains(duration) {
            errors.append(String(localized: "The duration must be between 1 second and 24 hours."))
        }
        if !(1...128).contains(parallelStreams) {
            errors.append(String(localized: "The number of parallel streams must be between 1 and 128."))
        }
        if reportInterval < Self.minimumInterval || reportInterval > 60 {
            errors.append(String(localized: "The measurement interval must be between 0.1 and 60 seconds."))
        }
        if transport == .udp && udpBandwidthMbps <= 0 {
            errors.append(String(localized: "UDP requires a target bandwidth greater than 0."))
        }
        if omitSeconds < 0 || omitSeconds >= duration {
            errors.append(String(localized: "The omitted start phase must be shorter than the test."))
        }
        return errors
    }

    /// Human readable short description, e.g. "TCP · Download · 4 Streams · 30 s".
    var summary: String {
        var parts = [transport.title, direction.title]
        if parallelStreams > 1 {
            parts.append(String(localized: "\(parallelStreams) streams"))
        }
        if transport == .udp {
            parts.append(String(localized: "\(Formatters.number(udpBandwidthMbps)) Mbit/s target"))
        }
        parts.append(Formatters.duration(TimeInterval(duration)))
        return parts.joined(separator: " · ")
    }

    var jsonString: String {
        guard let data = try? JSONEncoder().encode(self) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Mode of the SMB / network share file transfer test.
enum FileTransferMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case write
    case read
    case readWrite

    var id: String { rawValue }

    var title: String {
        switch self {
        case .write: String(localized: "Sequential write")
        case .read: String(localized: "Sequential read")
        case .readWrite: String(localized: "Write and read")
        }
    }
}

enum FileTransferPhase: String, Codable, Sendable {
    case preparing
    case write
    case read
    case cleanup

    var title: String {
        switch self {
        case .preparing: String(localized: "Preparing test file")
        case .write: String(localized: "Writing")
        case .read: String(localized: "Reading")
        case .cleanup: String(localized: "Removing test files")
        }
    }
}

/// Predefined file sizes for the file transfer test.
enum FileSizePreset: Int64, CaseIterable, Identifiable, Sendable {
    case mb100 = 100_000_000
    case mb500 = 500_000_000
    case gb1 = 1_000_000_000
    case gb5 = 5_000_000_000
    case gb10 = 10_000_000_000

    var id: Int64 { rawValue }
    var title: String { Formatters.bytes(rawValue) }
}

struct FileTransferConfiguration: Codable, Hashable, Sendable {
    /// Directory on the mounted network volume where test files are created.
    var directory: URL
    var fileSizeBytes: Int64 = FileSizePreset.gb1.rawValue
    var mode: FileTransferMode = .readWrite
    var repetitions: Int = 1
    /// Size of one I/O request.
    var blockSize: Int = 8 * 1024 * 1024
    /// Disable the local unified buffer cache (`F_NOCACHE`).
    var bypassLocalCache: Bool = true

    var jsonString: String {
        guard let data = try? JSONEncoder().encode(self) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Duration options for long-term monitoring.
enum MonitoringDuration: Int, CaseIterable, Identifiable, Codable, Sendable {
    case minutes5 = 300
    case minutes15 = 900
    case minutes30 = 1800
    case hour1 = 3600
    case hours6 = 21_600
    case hours12 = 43_200
    case hours24 = 86_400
    case unlimited = 0

    var id: Int { rawValue }
    var seconds: TimeInterval? { self == .unlimited ? nil : TimeInterval(rawValue) }
    var title: String {
        self == .unlimited ? String(localized: "Unlimited") : Formatters.duration(TimeInterval(rawValue))
    }
}

struct MonitoringConfiguration: Codable, Hashable, Sendable {
    var host: String
    var iperfPort: Int = 5201
    var duration: MonitoringDuration = .hour1
    var pingMethod: PingMethod = .icmp
    var pingInterval: Double = 1.0
    /// Interval between active iperf3 tests in seconds; `nil` = passive monitoring only.
    var activeTestInterval: TimeInterval? = 900
    var activeTestDuration: Int = 10
    var activeTestDirection: TransferDirection = .download
    var activeTestStreams: Int = 1
    var latencyThresholdMs: Double = 50
    /// A speed test result below this share of the first result counts as a drop.
    var speedDropThresholdPercent: Double = 30
    /// Consecutive lost probes until the connection is considered lost.
    var outageThreshold: Int = 3
    var preventSleep: Bool = true

    var jsonString: String {
        guard let data = try? JSONEncoder().encode(self) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}
