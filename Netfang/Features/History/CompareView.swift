import Charts
import SwiftUI
import UniformTypeIdentifiers

/// Compares several measurements in one chart (e.g. Wi-Fi vs. Ethernet, before/after).
struct CompareView: View {
    var records: [MeasurementRecord]
    @Environment(AppSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss
    @State private var series: ThroughputSeries = .download
    @State private var metric: Metric = .throughput
    @State private var alignStart = true
    @State private var data: [UUID: [ThroughputPoint]] = [:]
    @State private var latencyData: [UUID: [LatencyPoint]] = [:]

    enum Metric: String, CaseIterable, Identifiable {
        case throughput, latency
        var id: String { rawValue }
        var title: String {
            switch self {
            case .throughput: String(localized: "Throughput")
            case .latency: String(localized: "Latency")
            }
        }
    }

    private struct Line: Identifiable {
        var id: String
        var t: Double
        var value: Double
        var label: String
    }

    private func label(for record: MeasurementRecord, index: Int) -> String {
        "\(index + 1). \(record.targetName) · \(record.connectionType.title) · \(record.date.formatted(date: .numeric, time: .shortened))"
    }

    private var labels: [String] {
        records.enumerated().map { label(for: $1, index: $0) }
    }

    private var unit: ThroughputUnit {
        let maxValue = records.compactMap { data[$0.id]?.compactMap { $0.value(for: series) }.max() }.max() ?? 0
        return settings.throughputUnit.resolved(for: maxValue, preferBytes: settings.preferBytes)
    }

    private var lines: [Line] {
        var result: [Line] = []
        for (index, record) in records.enumerated() {
            let name = label(for: record, index: index)
            switch metric {
            case .throughput:
                for point in data[record.id] ?? [] {
                    guard let value = point.value(for: series) else { continue }
                    result.append(Line(id: "\(index)-\(point.t)", t: point.t, value: unit.convert(value), label: name))
                }
            case .latency:
                let points = latencyData[record.id] ?? []
                let buckets = Downsampler.latencyBuckets(points, maxBuckets: 400)
                for bucket in buckets where !bucket.mean.isNaN {
                    result.append(Line(id: "\(index)-\(bucket.t)", t: bucket.t, value: bucket.mean, label: name))
                }
            }
        }
        return result
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.spacing) {
                    Text(String(localized: "Comparison of \(records.count) measurements"))
                        .font(.title2.weight(.semibold))
                    HStack(spacing: 16) {
                        Picker(String(localized: "Metric"), selection: $metric) {
                            ForEach(Metric.allCases) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .fixedSize()
                        if metric == .throughput {
                            Picker(String(localized: "Direction"), selection: $series) {
                                Text(String(localized: "Download / Read")).tag(ThroughputSeries.download)
                                Text(String(localized: "Upload / Write")).tag(ThroughputSeries.upload)
                            }
                            .pickerStyle(.segmented)
                            .fixedSize()
                        }
                        Spacer()
                    }
                    if Set(records.map(\.kind)).count > 1 {
                        MessageBanner(style: .warning, title: String(localized: "Different measurement methods"),
                                      message: String(localized: "iPerf3 measures the pure network throughput. SSH additionally depends on the encryption performance of both devices, HTTP on the web server, and SMB file transfers on storage and protocol – compare such results with care."))
                    }
                    chart
                        .frame(height: 340)
                        .card()
                    summaryTable
                }
                .padding(Theme.contentPadding)
            }
            Divider()
            HStack {
                Button {
                    exportPNG()
                } label: {
                    Label(String(localized: "Export chart as PNG …"), systemImage: "photo")
                }
                Spacer()
                Button(String(localized: "Done")) { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding()
        }
        .frame(minWidth: 900, idealWidth: 1000, minHeight: 640, idealHeight: 760)
        .task {
            for record in records {
                data[record.id] = record.samples
                latencyData[record.id] = record.latencySamples
            }
        }
    }

    private var chart: some View {
        Chart(lines) { line in
            LineMark(x: .value(String(localized: "Elapsed time"), line.t), y: .value(metric == .throughput ? unit.symbol : "ms", line.value))
                .foregroundStyle(by: .value(String(localized: "Measurement"), line.label))
                .interpolationMethod(.linear)
        }
        .chartForegroundStyleScale(domain: labels, range: Array(Theme.comparePalette.prefix(max(labels.count, 1))))
        .chartYAxisLabel(metric == .throughput ? unit.symbol : "ms")
        .chartXAxisLabel(String(localized: "Elapsed time"), alignment: .trailing)
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 8)) { value in
                AxisGridLine()
                AxisValueLabel {
                    if let seconds = value.as(Double.self) { Text(Formatters.clock(seconds)) }
                }
            }
        }
        .chartLegend(position: .bottom, alignment: .leading)
    }

    private var summaryTable: some View {
        Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 8) {
            GridRow {
                Text(String(localized: "Measurement")).bold()
                Text(String(localized: "Method")).bold()
                Text(String(localized: "Ø Download")).bold()
                Text(String(localized: "Ø Upload")).bold()
                Text(String(localized: "Max")).bold()
                Text(String(localized: "Min")).bold()
                Text(String(localized: "Latency")).bold()
                Text(String(localized: "Loss")).bold()
            }
            .font(.callout)
            Divider()
            ForEach(Array(records.enumerated()), id: \.element.id) { index, record in
                let preferBytes = settings.preferBytes || record.kind == .fileTransfer
                GridRow {
                    HStack(spacing: 6) {
                        Circle().fill(Theme.comparePalette[index % Theme.comparePalette.count]).frame(width: 9, height: 9)
                        Text(label(for: record, index: index)).lineLimit(1)
                    }
                    Text(record.methodDescription).lineLimit(1).foregroundStyle(.secondary)
                    Text(Formatters.throughput(record.avgDownloadBps, unit: settings.throughputUnit, preferBytes: preferBytes))
                    Text(Formatters.throughput(record.avgUploadBps, unit: settings.throughputUnit, preferBytes: preferBytes))
                    Text(Formatters.throughput(record.maxBps, unit: settings.throughputUnit, preferBytes: preferBytes))
                    Text(Formatters.throughput(record.minBps, unit: settings.throughputUnit, preferBytes: preferBytes))
                    Text(Formatters.milliseconds(record.latencyAvgMs))
                    Text(Formatters.percent(record.packetLossPercent))
                }
                .font(.callout.monospacedDigit())
            }
            if records.count == 2, let first = records.first?.headlineBps, let second = records.last?.headlineBps, first > 0 {
                Divider()
                let change = (second - first) / first * 100
                Text(String(localized: "Change from 1. to 2.: \(change >= 0 ? "+" : "")\(Formatters.number(change, maxFractionDigits: 1)) %"))
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(change >= 0 ? .green : Theme.loss)
            }
        }
        .card()
    }

    private func exportPNG() {
        let view = VStack(alignment: .leading, spacing: 10) {
            Text(String(localized: "Netfang comparison – \(metric.title)")).font(.title2.weight(.semibold))
            chart.frame(height: 420)
        }
        if let data = ExportService.png(of: view, size: CGSize(width: 1100, height: 520)) {
            ExportService.save(data, suggestedName: ExportService.fileName(prefix: "comparison") + ".png", type: .png)
        }
    }
}
