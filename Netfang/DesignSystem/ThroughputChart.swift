import Charts
import SwiftUI

/// Display options of throughput charts.
struct ChartOptions: Equatable {
    var showPoints = false
    var showAverage = true
    var showMovingAverage = false
    var highlightDips = true
    var autoScale = true
    /// Manual upper bound of the y axis in bit/s (used when `autoScale` is false).
    var manualMaxBps: Double = 1e9
    /// Visible time window in seconds; `nil` shows the whole measurement.
    var visibleSeconds: Double?
    var paused = false

    static let zoomLevels: [Double?] = [nil, 10, 30, 60, 300, 900, 3600]

    static func zoomTitle(_ seconds: Double?) -> String {
        guard let seconds else { return String(localized: "All") }
        return Formatters.duration(seconds)
    }
}

/// Interactive real-time throughput chart (Swift Charts).
///
/// Values are drawn exactly as measured; the optional moving average is drawn as an additional,
/// clearly labelled dashed line. Large series are never resampled here – callers pass at most a
/// few thousand interval points.
struct ThroughputChart: View {
    var points: [ThroughputPoint]
    var kind: MeasurementKind = .iperf
    var series: [ThroughputSeries]
    var unit: ThroughputUnit
    var preferBytes: Bool
    var options: ChartOptions
    var dipThresholdPercent: Double
    var movingAverageWindow: Int
    var isLive: Bool = false
    var xAxisTitle: String = String(localized: "Elapsed time")

    @State private var selectedTime: Double?
    @State private var scrollPosition: Double = 0

    private struct PlotPoint: Identifiable {
        var t: Double
        var value: Double
        var seriesName: String
        var isDip: Bool
        var id: String { "\(seriesName)-\(t)" }
    }

    private var resolvedUnit: ThroughputUnit {
        let maxValue = points.flatMap { p in series.compactMap { p.value(for: $0) } }.max() ?? 0
        return unit.resolved(for: maxValue, preferBytes: preferBytes)
    }

    /// Series may be stored one after another (e.g. write then read with their own time axis),
    /// so the end of the chart is the largest time, not the last point.
    private var lastTime: Double { points.map(\.t).max() ?? 0 }

    private var axisTitle: String {
        kind == .fileTransfer ? String(localized: "Time within the phase") : xAxisTitle
    }

    var body: some View {
        let unit = resolvedUnit
        let plotData = makePlotData(unit: unit)
        let averages = makeAverages(unit: unit)
        let movingAverages = options.showMovingAverage ? makeMovingAverages(unit: unit) : []
        let yMax = yAxisMax(unit: unit, plotData: plotData)

        Chart {
            ForEach(plotData) { point in
                LineMark(
                    x: .value(xAxisTitle, point.t),
                    y: .value(unit.symbol, point.value),
                    series: .value("Series", point.seriesName)
                )
                .foregroundStyle(by: .value("Series", point.seriesName))
                .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                .interpolationMethod(.linear)

                if options.showPoints {
                    PointMark(x: .value(xAxisTitle, point.t), y: .value(unit.symbol, point.value))
                        .foregroundStyle(by: .value("Series", point.seriesName))
                        .symbolSize(18)
                }
                if options.highlightDips && point.isDip {
                    PointMark(x: .value(xAxisTitle, point.t), y: .value(unit.symbol, point.value))
                        .foregroundStyle(Theme.loss)
                        .symbol(.circle)
                        .symbolSize(70)
                }
            }

            ForEach(movingAverages, id: \.id) { point in
                LineMark(
                    x: .value(xAxisTitle, point.t),
                    y: .value(unit.symbol, point.value),
                    series: .value("Series", point.seriesName)
                )
                .foregroundStyle(by: .value("Series", point.seriesName))
                .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
            }

            if options.showAverage {
                ForEach(averages, id: \.name) { average in
                    RuleMark(y: .value(unit.symbol, average.value))
                        .foregroundStyle(average.color.opacity(0.7))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 3]))
                        .annotation(position: .top, alignment: .leading, spacing: 2) {
                            Text("Ø \(Formatters.number(average.value, significant: true)) \(unit.symbol)")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(average.color)
                                .padding(.horizontal, 4)
                                .background(.background.opacity(0.8), in: Capsule())
                        }
                }
            }

            if let selectedTime, let nearest = nearestPoint(to: selectedTime) {
                RuleMark(x: .value(xAxisTitle, nearest.t))
                    .foregroundStyle(.secondary.opacity(0.5))
                    .lineStyle(StrokeStyle(lineWidth: 1))
                    .annotation(position: .top, alignment: .center, spacing: 4, overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                        tooltip(for: nearest, unit: unit)
                    }
            }
        }
        .chartForegroundStyleScale(domain: seriesDomain, range: seriesColors)
        .chartYScale(domain: 0...yMax)
        .chartXAxisLabel(axisTitle, alignment: .trailing)
        .chartYAxisLabel(unit.symbol)
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 8)) { value in
                AxisGridLine()
                AxisTick()
                AxisValueLabel {
                    if let seconds = value.as(Double.self) {
                        Text(Formatters.clock(seconds))
                    }
                }
            }
        }
        .chartLegend(position: .top, alignment: .leading)
        .chartXSelection(value: $selectedTime)
        .modifier(ZoomModifier(visibleSeconds: options.visibleSeconds, totalSeconds: lastTime, isLive: isLive && !options.paused, scrollPosition: $scrollPosition))
        .animation(.easeOut(duration: 0.25), value: points.count)
    }

    // MARK: Data preparation

    private var seriesDomain: [String] {
        var names = series.map { $0.title(for: kind) }
        if options.showMovingAverage {
            names += series.map { movingAverageName($0) }
        }
        return names
    }

    private var seriesColors: [Color] {
        var colors = series.map(Theme.color(for:))
        if options.showMovingAverage {
            colors += series.map { Theme.color(for: $0).opacity(0.55) }
        }
        return colors
    }

    private func movingAverageName(_ series: ThroughputSeries) -> String {
        String(localized: "\(series.title(for: kind)) (moving avg. \(movingAverageWindow))")
    }

    private func makePlotData(unit: ThroughputUnit) -> [PlotPoint] {
        var result: [PlotPoint] = []
        for s in series {
            let dips = options.highlightDips ? DipDetector.dips(in: points, series: s, thresholdPercent: dipThresholdPercent) : []
            let name = s.title(for: kind)
            for point in points {
                guard let value = point.value(for: s) else { continue }
                result.append(PlotPoint(t: point.t, value: unit.convert(value), seriesName: name, isDip: dips.contains(point.t)))
            }
        }
        return result
    }

    private func makeMovingAverages(unit: ThroughputUnit) -> [PlotPoint] {
        series.flatMap { s in
            MovingAverage.compute(points, series: s, window: movingAverageWindow).map {
                PlotPoint(t: $0.t, value: unit.convert($0.value), seriesName: movingAverageName(s), isDip: false)
            }
        }
    }

    private func makeAverages(unit: ThroughputUnit) -> [(name: String, value: Double, color: Color)] {
        series.compactMap { s in
            guard let average = ThroughputStatistics.compute(points, series: s).average else { return nil }
            return (s.title(for: kind), unit.convert(average), Theme.color(for: s))
        }
    }

    private func yAxisMax(unit: ThroughputUnit, plotData: [PlotPoint]) -> Double {
        if !options.autoScale {
            return max(unit.convert(options.manualMaxBps), 0.001)
        }
        let maxValue = plotData.map(\.value).max() ?? 0
        return maxValue > 0 ? maxValue * 1.12 : 1
    }

    private func nearestPoint(to time: Double) -> ThroughputPoint? {
        points.min { abs($0.t - time) < abs($1.t - time) }
    }

    /// Nearest sample of every visible series – the series may not share timestamps.
    private func nearestValues(to time: Double) -> [(series: ThroughputSeries, point: ThroughputPoint)] {
        series.compactMap { s in
            points.filter { $0.value(for: s) != nil }
                .min { abs($0.t - time) < abs($1.t - time) }
                .map { (s, $0) }
        }
    }

    @ViewBuilder
    private func tooltip(for point: ThroughputPoint, unit: ThroughputUnit) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(Formatters.clock(point.t))
                .font(.caption.weight(.semibold))
            ForEach(nearestValues(to: point.t), id: \.series) { entry in
                if let value = entry.point.value(for: entry.series), abs(entry.point.t - point.t) <= max(entry.point.duration, 0.5) * 1.5 {
                    HStack(spacing: 4) {
                        Circle().fill(Theme.color(for: entry.series)).frame(width: 7, height: 7)
                        Text("\(entry.series.title(for: kind)): \(Formatters.throughput(value, unit: unit))")
                    }
                    .font(.caption)
                }
            }
            if let retransmits = point.retransmits, retransmits > 0 {
                Text(String(localized: "Retransmits: \(retransmits)")).font(.caption2).foregroundStyle(.secondary)
            }
            if let jitter = point.jitterMs {
                Text(String(localized: "Jitter: \(Formatters.milliseconds(jitter))")).font(.caption2).foregroundStyle(.secondary)
            }
            if let lost = point.lostPercent {
                Text(String(localized: "Loss: \(Formatters.percent(lost))")).font(.caption2).foregroundStyle(.secondary)
            }
            if point.omitted {
                Text(String(localized: "Omitted (slow start)")).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(.separator, lineWidth: 0.5))
    }
}

/// Applies a horizontal zoom window. While live, the window follows the newest data.
private struct ZoomModifier: ViewModifier {
    var visibleSeconds: Double?
    var totalSeconds: Double
    var isLive: Bool
    @Binding var scrollPosition: Double

    func body(content: Content) -> some View {
        if let visibleSeconds, totalSeconds > visibleSeconds {
            content
                .chartScrollableAxes(.horizontal)
                .chartXVisibleDomain(length: visibleSeconds)
                .chartScrollPosition(x: $scrollPosition)
                .onChange(of: totalSeconds) { _, newValue in
                    if isLive { scrollPosition = max(0, newValue - visibleSeconds) }
                }
                .onAppear { scrollPosition = max(0, totalSeconds - visibleSeconds) }
        } else {
            content
        }
    }
}

/// Toolbar-like controls for a throughput chart.
struct ChartControls: View {
    @Binding var options: ChartOptions
    var unit: Binding<ThroughputUnit>
    var showPause = true

    var body: some View {
        HStack(spacing: 12) {
            Picker(String(localized: "Unit"), selection: unit) {
                ForEach(ThroughputUnit.allCases) { unit in
                    Text(unit.symbol).tag(unit)
                }
            }
            .pickerStyle(.menu)
            .fixedSize()
            .help(String(localized: "Unit of the y axis"))

            Picker(String(localized: "Zoom"), selection: $options.visibleSeconds) {
                ForEach(ChartOptions.zoomLevels, id: \.self) { level in
                    Text(ChartOptions.zoomTitle(level)).tag(level)
                }
            }
            .pickerStyle(.menu)
            .fixedSize()
            .help(String(localized: "Visible time range"))

            Menu {
                Toggle(String(localized: "Show measurement points"), isOn: $options.showPoints)
                Toggle(String(localized: "Average line"), isOn: $options.showAverage)
                Toggle(String(localized: "Moving average"), isOn: $options.showMovingAverage)
                Toggle(String(localized: "Highlight speed drops"), isOn: $options.highlightDips)
                Divider()
                Toggle(String(localized: "Automatic y-axis scaling"), isOn: $options.autoScale)
                if !options.autoScale {
                    Menu(String(localized: "Y-axis maximum")) {
                        ForEach([1e8, 5e8, 1e9, 2.5e9, 5e9, 1e10, 2.5e10], id: \.self) { value in
                            Button(Formatters.throughput(value)) { options.manualMaxBps = value }
                        }
                    }
                }
            } label: {
                Label(String(localized: "Display"), systemImage: "slider.horizontal.3")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            if showPause {
                Button {
                    options.paused.toggle()
                } label: {
                    Label(options.paused ? String(localized: "Resume display") : String(localized: "Pause display"),
                          systemImage: options.paused ? "play.fill" : "pause.fill")
                }
                .help(String(localized: "Pauses only the chart; the measurement continues."))
            }
        }
        .controlSize(.small)
    }
}

/// Latency chart with lost probes marked. Long series are condensed into min/max/mean buckets.
struct LatencyChart: View {
    var points: [LatencyPoint]
    var maxBuckets = 600
    var thresholdMs: Double?
    var useDates = false

    @State private var selected: Double?

    var body: some View {
        let buckets = Downsampler.latencyBuckets(points, maxBuckets: maxBuckets)
        let isCondensed = points.count > maxBuckets
        let maxValue = buckets.compactMap { $0.maximum.isNaN ? nil : $0.maximum }.max() ?? 1
        let yMax = max(maxValue * 1.15, thresholdMs.map { $0 * 1.1 } ?? 0, 1)

        Chart {
            ForEach(buckets) { bucket in
                if isCondensed, !bucket.minimum.isNaN {
                    AreaMark(
                        x: .value("Time", bucket.t),
                        yStart: .value("Min", bucket.minimum),
                        yEnd: .value("Max", bucket.maximum)
                    )
                    .foregroundStyle(Theme.latency.opacity(0.2))
                }
                if !bucket.mean.isNaN {
                    LineMark(x: .value("Time", bucket.t), y: .value("ms", bucket.mean))
                        .foregroundStyle(Theme.latency)
                        .interpolationMethod(.linear)
                }
                if bucket.lostCount > 0 {
                    RuleMark(x: .value("Time", bucket.t), yStart: .value("ms", 0), yEnd: .value("ms", yMax * 0.08))
                        .foregroundStyle(Theme.loss)
                        .lineStyle(StrokeStyle(lineWidth: 2))
                }
            }
            if let thresholdMs {
                RuleMark(y: .value("ms", thresholdMs))
                    .foregroundStyle(Theme.warning.opacity(0.7))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    .annotation(position: .top, alignment: .trailing) {
                        Text(String(localized: "Threshold \(Formatters.milliseconds(thresholdMs))"))
                            .font(.caption2)
                            .foregroundStyle(Theme.warning)
                    }
            }
            if let selected, let bucket = buckets.min(by: { abs($0.t - selected) < abs($1.t - selected) }) {
                RuleMark(x: .value("Time", bucket.t))
                    .foregroundStyle(.secondary.opacity(0.5))
                    .annotation(position: .top, overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(Formatters.clock(bucket.t)).font(.caption.weight(.semibold))
                            if bucket.mean.isNaN {
                                Text(String(localized: "No answer")).font(.caption).foregroundStyle(Theme.loss)
                            } else if isCondensed {
                                Text("Ø \(Formatters.milliseconds(bucket.mean))").font(.caption)
                                Text("\(Formatters.milliseconds(bucket.minimum)) – \(Formatters.milliseconds(bucket.maximum))")
                                    .font(.caption2).foregroundStyle(.secondary)
                            } else {
                                Text(Formatters.milliseconds(bucket.mean)).font(.caption)
                            }
                            if bucket.lostCount > 0 {
                                Text(String(localized: "Lost: \(bucket.lostCount) of \(bucket.count)"))
                                    .font(.caption2).foregroundStyle(Theme.loss)
                            }
                        }
                        .padding(6)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                    }
            }
        }
        .chartYScale(domain: 0...yMax)
        .chartYAxisLabel("ms")
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 8)) { value in
                AxisGridLine()
                AxisValueLabel {
                    if let seconds = value.as(Double.self) {
                        Text(Formatters.clock(seconds))
                    }
                }
            }
        }
        .chartXSelection(value: $selected)
    }
}
