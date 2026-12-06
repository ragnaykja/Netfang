import Foundation

/// Descriptive statistics of a throughput series.
struct ThroughputStatistics: Equatable, Sendable {
    var current: Double?
    /// Time-weighted mean (total transferred bits / total time) of the non-omitted intervals.
    var average: Double?
    var maximum: Double?
    var minimum: Double?
    var median: Double?
    var standardDeviation: Double?
    var sampleCount: Int

    static let empty = ThroughputStatistics(sampleCount: 0)

    /// Computes statistics for one series.
    ///
    /// Intervals flagged as omitted (iperf3 `-O`) are excluded. Partial trailing intervals that are
    /// shorter than 25 % of the nominal interval length are excluded from minimum/maximum only,
    /// because iperf3 sometimes reports a final fragment of a few milliseconds whose rate is not
    /// meaningful. They still count towards the time-weighted average. No smoothing is applied.
    static func compute(_ points: [ThroughputPoint], series: ThroughputSeries, nominalInterval: Double? = nil) -> ThroughputStatistics {
        let valid = points.filter { !$0.omitted && $0.value(for: series) != nil }
        guard !valid.isEmpty else { return .empty }

        let values = valid.compactMap { $0.value(for: series) }
        let totalTime = valid.reduce(0) { $0 + max($1.duration, 0) }
        let average: Double
        if totalTime > 0 {
            average = valid.reduce(0) { $0 + ($1.value(for: series) ?? 0) * max($1.duration, 0) } / totalTime
        } else {
            average = values.reduce(0, +) / Double(values.count)
        }

        let nominal = nominalInterval ?? median(of: valid.map(\.duration)) ?? 1
        let extremaCandidates = valid
            .filter { $0.duration >= nominal * 0.25 }
            .compactMap { $0.value(for: series) }
        let extrema = extremaCandidates.isEmpty ? values : extremaCandidates

        return ThroughputStatistics(
            current: valid.last?.value(for: series),
            average: average,
            maximum: extrema.max(),
            minimum: extrema.min(),
            median: median(of: values),
            standardDeviation: standardDeviation(of: values),
            sampleCount: values.count
        )
    }

    static func median(of values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[mid - 1] + sorted[mid]) / 2 : sorted[mid]
    }

    static func standardDeviation(of values: [Double]) -> Double? {
        guard values.count > 1 else { return nil }
        let mean = values.reduce(0, +) / Double(values.count)
        let variance = values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count - 1)
        return variance.squareRoot()
    }
}

/// Statistics of a series of latency probes.
struct LatencyStatistics: Equatable, Sendable {
    var current: Double?
    var average: Double?
    var minimum: Double?
    var maximum: Double?
    /// Mean absolute difference between consecutive successful round trips (RFC 3550 style, unsmoothed).
    var jitter: Double?
    var sent: Int
    var received: Int
    /// Number of transitions from "reachable" to "unreachable" (≥ `outageThreshold` lost probes in a row).
    var outages: Int

    var lost: Int { sent - received }
    var lossPercent: Double? { sent > 0 ? Double(lost) / Double(sent) * 100 : nil }

    static let empty = LatencyStatistics(sent: 0, received: 0, outages: 0)

    static func compute(_ points: [LatencyPoint], outageThreshold: Int = 3) -> LatencyStatistics {
        guard !points.isEmpty else { return .empty }
        let rtts = points.compactMap(\.rttMs)
        var jitterSum = 0.0
        var jitterCount = 0
        var previous: Double?
        var consecutiveLost = 0
        var outages = 0
        for point in points {
            if let rtt = point.rttMs {
                if let previous {
                    jitterSum += abs(rtt - previous)
                    jitterCount += 1
                }
                previous = rtt
                consecutiveLost = 0
            } else {
                consecutiveLost += 1
                if consecutiveLost == outageThreshold { outages += 1 }
            }
        }
        return LatencyStatistics(
            current: points.last?.rttMs,
            average: rtts.isEmpty ? nil : rtts.reduce(0, +) / Double(rtts.count),
            minimum: rtts.min(),
            maximum: rtts.max(),
            jitter: jitterCount > 0 ? jitterSum / Double(jitterCount) : nil,
            sent: points.count,
            received: rtts.count,
            outages: outages
        )
    }
}

/// Detects speed drops ("Geschwindigkeitseinbrüche") in a throughput series.
enum DipDetector {
    /// Returns the timestamps of samples whose value lies more than `thresholdPercent` below the
    /// median of the preceding `window` samples (or of all preceding samples if fewer exist).
    /// At least three preceding samples are required before a dip can be detected.
    static func dips(in points: [ThroughputPoint], series: ThroughputSeries, thresholdPercent: Double, window: Int = 10) -> Set<Double> {
        var result = Set<Double>()
        var history: [Double] = []
        let factor = max(0, 1 - thresholdPercent / 100)
        for point in points where !point.omitted {
            guard let value = point.value(for: series) else { continue }
            if history.count >= 3, let reference = ThroughputStatistics.median(of: Array(history.suffix(window))) {
                if value < reference * factor {
                    result.insert(point.t)
                }
            }
            history.append(value)
        }
        return result
    }
}

/// Simple moving average (display aid only; raw values remain untouched).
enum MovingAverage {
    static func compute(_ points: [ThroughputPoint], series: ThroughputSeries, window: Int) -> [(t: Double, value: Double)] {
        guard window > 1 else {
            return points.compactMap { p in p.value(for: series).map { (p.t, $0) } }
        }
        var output: [(t: Double, value: Double)] = []
        var buffer: [Double] = []
        var sum = 0.0
        for point in points {
            guard let value = point.value(for: series) else { continue }
            buffer.append(value)
            sum += value
            if buffer.count > window {
                sum -= buffer.removeFirst()
            }
            output.append((point.t, sum / Double(buffer.count)))
        }
        return output
    }
}

/// Reduces large series for display. Every bucket keeps minimum, maximum and mean, so that
/// short drops and spikes stay visible even when thousands of samples are condensed.
enum Downsampler {
    struct Bucket: Identifiable, Hashable, Sendable {
        var t: Double
        var mean: Double
        var minimum: Double
        var maximum: Double
        var lostCount: Int
        var count: Int
        var id: Double { t }
    }

    static func latencyBuckets(_ points: [LatencyPoint], maxBuckets: Int) -> [Bucket] {
        guard !points.isEmpty, maxBuckets > 0 else { return [] }
        if points.count <= maxBuckets {
            return points.map { p in
                Bucket(t: p.t, mean: p.rttMs ?? .nan, minimum: p.rttMs ?? .nan, maximum: p.rttMs ?? .nan, lostCount: p.rttMs == nil ? 1 : 0, count: 1)
            }
        }
        let first = points.first!.t
        let last = points.last!.t
        let width = max((last - first) / Double(maxBuckets), 1e-9)
        var buckets: [Int: (sum: Double, n: Int, lo: Double, hi: Double, lost: Int, count: Int)] = [:]
        for p in points {
            let index = min(Int((p.t - first) / width), maxBuckets - 1)
            var b = buckets[index] ?? (0, 0, .infinity, -.infinity, 0, 0)
            b.count += 1
            if let rtt = p.rttMs {
                b.sum += rtt
                b.n += 1
                b.lo = min(b.lo, rtt)
                b.hi = max(b.hi, rtt)
            } else {
                b.lost += 1
            }
            buckets[index] = b
        }
        return buckets.keys.sorted().map { index in
            let b = buckets[index]!
            let mean = b.n > 0 ? b.sum / Double(b.n) : .nan
            return Bucket(
                t: first + (Double(index) + 0.5) * width,
                mean: mean,
                minimum: b.n > 0 ? b.lo : .nan,
                maximum: b.n > 0 ? b.hi : .nan,
                lostCount: b.lost,
                count: b.count
            )
        }
    }
}

/// Incremental version of `LatencyStatistics` for long-running measurements (O(1) per sample).
struct LatencyAccumulator: Sendable {
    private(set) var statistics = LatencyStatistics.empty
    private var sum = 0.0
    private var jitterSum = 0.0
    private var jitterCount = 0
    private var previous: Double?
    private(set) var consecutiveLost = 0
    let outageThreshold: Int

    init(outageThreshold: Int = 3) {
        self.outageThreshold = outageThreshold
    }

    /// Adds a sample. Returns `true` if this sample started a new outage.
    @discardableResult
    mutating func add(_ point: LatencyPoint) -> Bool {
        statistics.sent += 1
        statistics.current = point.rttMs
        guard let rtt = point.rttMs else {
            consecutiveLost += 1
            if consecutiveLost == outageThreshold {
                statistics.outages += 1
                return true
            }
            return false
        }
        consecutiveLost = 0
        statistics.received += 1
        sum += rtt
        statistics.average = sum / Double(statistics.received)
        statistics.minimum = min(statistics.minimum ?? rtt, rtt)
        statistics.maximum = max(statistics.maximum ?? rtt, rtt)
        if let previous {
            jitterSum += abs(rtt - previous)
            jitterCount += 1
            statistics.jitter = jitterSum / Double(jitterCount)
        }
        previous = rtt
        return false
    }

    var isInOutage: Bool { consecutiveLost >= outageThreshold }
}
