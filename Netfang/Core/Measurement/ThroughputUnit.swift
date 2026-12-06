import Foundation

/// Display unit for throughput values. All units are decimal (SI): 1 Mbit/s = 1 000 000 bit/s,
/// 1 MB/s = 1 000 000 Byte/s – the same convention iperf3 uses for its JSON output.
enum ThroughputUnit: String, CaseIterable, Identifiable, Codable, Sendable {
    case automatic
    case kbitPerSecond
    case mbitPerSecond
    case gbitPerSecond
    case kBytePerSecond
    case mBytePerSecond
    case gBytePerSecond

    var id: String { rawValue }

    static let fixedUnits: [ThroughputUnit] = [
        .kbitPerSecond, .mbitPerSecond, .gbitPerSecond, .kBytePerSecond, .mBytePerSecond, .gBytePerSecond,
    ]

    /// Number of bits per second that make up one unit.
    var bitsPerUnit: Double {
        switch self {
        case .automatic, .mbitPerSecond: 1e6
        case .kbitPerSecond: 1e3
        case .gbitPerSecond: 1e9
        case .kBytePerSecond: 8e3
        case .mBytePerSecond: 8e6
        case .gBytePerSecond: 8e9
        }
    }

    var symbol: String {
        switch self {
        case .automatic: String(localized: "Automatic")
        case .kbitPerSecond: "Kbit/s"
        case .mbitPerSecond: "Mbit/s"
        case .gbitPerSecond: "Gbit/s"
        case .kBytePerSecond: "KB/s"
        case .mBytePerSecond: "MB/s"
        case .gBytePerSecond: "GB/s"
        }
    }

    var isByteBased: Bool {
        switch self {
        case .kBytePerSecond, .mBytePerSecond, .gBytePerSecond: true
        default: false
        }
    }

    /// Converts bits per second into this unit.
    func convert(_ bitsPerSecond: Double) -> Double {
        bitsPerSecond / bitsPerUnit
    }

    /// Chooses the most readable fixed unit for a value.
    /// - Parameter bytes: choose a byte-based unit instead of a bit-based one.
    static func best(for bitsPerSecond: Double, bytes: Bool = false) -> ThroughputUnit {
        let value = abs(bitsPerSecond)
        if bytes {
            if value >= 8e9 { return .gBytePerSecond }
            if value >= 8e6 { return .mBytePerSecond }
            return .kBytePerSecond
        }
        if value >= 1e9 { return .gbitPerSecond }
        if value >= 1e6 { return .mbitPerSecond }
        return .kbitPerSecond
    }

    /// Resolves `.automatic` to a concrete unit for the given value.
    func resolved(for bitsPerSecond: Double, preferBytes: Bool = false) -> ThroughputUnit {
        self == .automatic ? Self.best(for: bitsPerSecond, bytes: preferBytes) : self
    }
}

/// Formatting helpers shared by the whole app.
enum Formatters {
    /// Formats a throughput value, e.g. "941 Mbit/s" or "2.35 Gbit/s".
    static func throughput(_ bitsPerSecond: Double?, unit: ThroughputUnit = .automatic, preferBytes: Bool = false) -> String {
        guard let bitsPerSecond, bitsPerSecond.isFinite else { return "–" }
        let resolved = unit.resolved(for: bitsPerSecond, preferBytes: preferBytes)
        let value = resolved.convert(bitsPerSecond)
        return "\(number(value, significant: true)) \(resolved.symbol)"
    }

    /// Value only (without unit) for a given resolved unit.
    static func throughputValue(_ bitsPerSecond: Double?, unit: ThroughputUnit) -> String {
        guard let bitsPerSecond, bitsPerSecond.isFinite else { return "–" }
        return number(unit.convert(bitsPerSecond), significant: true)
    }

    /// Formats numbers with sensible precision: 3 significant digits for small values.
    static func number(_ value: Double, significant: Bool = false, maxFractionDigits: Int = 2) -> String {
        guard value.isFinite else { return "–" }
        if significant {
            let magnitude = abs(value)
            let digits: Int = magnitude >= 100 ? 0 : (magnitude >= 10 ? 1 : 2)
            return value.formatted(.number.precision(.fractionLength(digits)))
        }
        return value.formatted(.number.precision(.fractionLength(0...maxFractionDigits)))
    }

    static func milliseconds(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "–" }
        let digits = value < 1 ? 3 : (value < 10 ? 2 : 1)
        return "\(value.formatted(.number.precision(.fractionLength(digits)))) ms"
    }

    static func percent(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "–" }
        let digits = value == 0 ? 0 : (value < 1 ? 2 : 1)
        return "\(value.formatted(.number.precision(.fractionLength(digits)))) %"
    }

    static func bytes(_ count: Int64) -> String {
        count.formatted(.byteCount(style: .decimal))
    }

    /// Formats a duration like "1:05:03", "4:12" or "30 s".
    static func duration(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "–" }
        let total = Int(seconds.rounded())
        if total < 60 { return "\(total) s" }
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if total % 3600 == 0 { return "\(hours) h" }
        if hours == 0 && secs == 0 { return "\(minutes) min" }
        if hours > 0 { return String(format: "%d:%02d:%02d h", hours, minutes, secs) }
        return String(format: "%d:%02d min", minutes, secs)
    }

    /// Elapsed time as a clock, e.g. "00:42" or "1:02:03".
    static func clock(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "00:00" }
        let total = Int(seconds)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 { return String(format: "%d:%02d:%02d", hours, minutes, secs) }
        return String(format: "%02d:%02d", minutes, secs)
    }

    static func linkSpeed(_ bitsPerSecond: UInt64?) -> String {
        guard let bitsPerSecond, bitsPerSecond > 0 else { return String(localized: "Not available") }
        return throughput(Double(bitsPerSecond))
    }
}
