import Foundation

/// One throughput sample (typically one iperf3 interval).
/// Values are always stored in bits per second, exactly as measured.
struct ThroughputPoint: Codable, Hashable, Sendable, Identifiable {
    /// Seconds since the start of the measurement (end of the interval).
    var t: Double
    /// Length of the interval in seconds.
    var duration: Double
    /// Mac → target (or "write" for file transfers).
    var uploadBps: Double?
    /// Target → Mac (or "read" for file transfers).
    var downloadBps: Double?
    var retransmits: Int?
    var jitterMs: Double?
    var lostPercent: Double?
    /// iperf3 marks the first `-O` seconds as omitted (TCP slow start).
    var omitted: Bool = false

    var id: Double { t }

    func value(for series: ThroughputSeries) -> Double? {
        switch series {
        case .upload: uploadBps
        case .download: downloadBps
        }
    }
}

enum ThroughputSeries: String, CaseIterable, Identifiable, Sendable, Codable {
    case upload
    case download

    var id: String { rawValue }

    func title(for kind: MeasurementKind) -> String {
        switch (self, kind) {
        case (.upload, .fileTransfer): String(localized: "Write")
        case (.download, .fileTransfer): String(localized: "Read")
        case (.upload, _): String(localized: "Upload")
        case (.download, _): String(localized: "Download")
        }
    }
}

/// One latency sample. `rttMs == nil` means the probe was lost / timed out.
struct LatencyPoint: Codable, Hashable, Sendable, Identifiable {
    var t: Double
    var date: Date
    var rttMs: Double?

    var id: Double { t }
    var isLost: Bool { rttMs == nil }
}

/// Noteworthy event during a monitoring session.
struct MonitoringEvent: Codable, Hashable, Sendable, Identifiable {
    enum Kind: String, Codable, Sendable, CaseIterable {
        case started
        case speedDrop
        case latencySpike
        case packetLoss
        case connectionLost
        case connectionRestored
        case activeTestCompleted
        case activeTestFailed
        case settingsChanged
        case finished

        var title: String {
            switch self {
            case .started: String(localized: "Started")
            case .speedDrop: String(localized: "Speed drop")
            case .latencySpike: String(localized: "Increased latency")
            case .packetLoss: String(localized: "Packet loss")
            case .connectionLost: String(localized: "Connection lost")
            case .connectionRestored: String(localized: "Connection restored")
            case .activeTestCompleted: String(localized: "Speed test")
            case .activeTestFailed: String(localized: "Speed test failed")
            case .settingsChanged: String(localized: "Settings changed")
            case .finished: String(localized: "Finished")
            }
        }

        var symbolName: String {
            switch self {
            case .started: "play.circle"
            case .speedDrop: "arrow.down.right.circle"
            case .latencySpike: "tortoise"
            case .packetLoss: "drop.triangle"
            case .connectionLost: "bolt.horizontal.circle"
            case .connectionRestored: "checkmark.circle"
            case .activeTestCompleted: "speedometer"
            case .activeTestFailed: "exclamationmark.triangle"
            case .settingsChanged: "slider.horizontal.3"
            case .finished: "stop.circle"
            }
        }

        var isProblem: Bool {
            switch self {
            case .speedDrop, .latencySpike, .packetLoss, .connectionLost, .activeTestFailed: true
            default: false
            }
        }
    }

    var id: UUID = UUID()
    var t: Double
    var date: Date
    var kind: Kind
    var message: String
    var value: Double?
}

/// Result of one active speed test performed during long-term monitoring.
struct MonitoringSpeedSample: Codable, Hashable, Sendable, Identifiable {
    var t: Double
    var date: Date
    var uploadBps: Double?
    var downloadBps: Double?
    var error: String?
    var id: Double { t }
}

/// JSON (de)coding helpers for blobs stored in SwiftData.
enum SampleCoding {
    static func encode<T: Encodable>(_ value: T) -> Data? {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try? encoder.encode(value)
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data?) -> T? {
        guard let data else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(type, from: data)
    }
}
