import Charts
import SwiftUI
import UniformTypeIdentifiers

struct MeasurementDetailView: View {
    @Bindable var record: MeasurementRecord
    @Environment(AppSettings.self) private var settings
    @Environment(AppEnvironment.self) private var environment
    @Environment(\.dismiss) private var dismiss
    @State private var options = ChartOptions()
    @State private var samples: [ThroughputPoint] = []
    @State private var latency: [LatencyPoint] = []
    @State private var events: [MonitoringEvent] = []

    private var series: [ThroughputSeries] {
        [.upload, .download].filter { s in samples.contains { $0.value(for: s) != nil } }
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.spacing) {
                    header
                    if record.kind == .fileTransfer {
                        MessageBanner(style: .info, title: String(localized: "SMB file transfer"),
                                      message: String(localized: "Influenced by storage, file system, caching, CPU and the SMB protocol – not directly comparable with iPerf3 results."))
                    }
                    metrics
                    if !samples.isEmpty {
                        @Bindable var settings = settings
                        Card(record.kind == .monitoring ? String(localized: "Speed tests") : String(localized: "Throughput"), symbol: "chart.xyaxis.line") {
                            ChartControls(options: $options, unit: $settings.throughputUnit, showPause: false)
                        } content: {
                            chartView
                                .frame(height: 280)
                        }
                    }
                    if !latency.isEmpty {
                        Card(String(localized: "Latency"), symbol: "waveform.path.ecg") {
                            EmptyView()
                        } content: {
                            LatencyChart(points: latency)
                                .frame(height: 200)
                        }
                    }
                    if !events.isEmpty {
                        Card(String(localized: "Events"), symbol: "list.bullet") {
                            EmptyView()
                        } content: {
                            EventList(events: events)
                        }
                    }
                    detailsCard
                }
                .padding(Theme.contentPadding)
            }
            Divider()
            HStack {
                Menu {
                    Button(String(localized: "Chart as PNG …")) { exportPNG() }
                        .disabled(samples.isEmpty && latency.isEmpty)
                    Button(String(localized: "Measurement as CSV …")) {
                        ExportService.save(Data(ExportService.samplesCSV([record]).utf8), suggestedName: ExportService.fileName(prefix: "measurement", date: record.date) + ".csv", type: .commaSeparatedText)
                    }
                    Button(String(localized: "Measurement as JSON …")) {
                        if let data = try? ExportService.json([record]) {
                            ExportService.save(data, suggestedName: ExportService.fileName(prefix: "measurement", date: record.date) + ".json", type: .json)
                        }
                    }
                } label: {
                    Label(String(localized: "Export"), systemImage: "square.and.arrow.up")
                }
                .fixedSize()
                Spacer()
                Button(String(localized: "Done")) { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding()
        }
        .frame(minWidth: 820, idealWidth: 940, minHeight: 640, idealHeight: 760)
        .task {
            samples = record.samples
            latency = record.latencySamples
            events = record.events
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            DeviceIcon(symbol: record.kind.symbolName, size: 40)
            VStack(alignment: .leading, spacing: 4) {
                Text(record.title).font(.title2.weight(.semibold))
                Text("\(record.date.formatted(date: .complete, time: .standard)) · \(record.methodDescription)")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            StatusBadge(text: record.status.title, symbol: nil, color: record.status == .completed ? .green : (record.status == .cancelled ? .orange : .red))
        }
    }

    private var chartView: some View {
        ThroughputChart(
            points: samples,
            kind: record.kind,
            series: series,
            unit: settings.throughputUnit,
            preferBytes: settings.preferBytes || record.kind == .fileTransfer,
            options: options,
            dipThresholdPercent: settings.dipThresholdPercent,
            movingAverageWindow: settings.movingAverageWindow
        )
    }

    private var metrics: some View {
        let preferBytes = settings.preferBytes || record.kind == .fileTransfer
        return LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], spacing: 10) {
            if let up = record.avgUploadBps {
                let text = ThroughputText(up, unit: settings.throughputUnit, preferBytes: preferBytes)
                MetricTile(title: String(localized: "Ø \(record.seriesTitle(.upload))"), value: text.value, unit: text.unit, symbol: "arrow.up", tint: Theme.upload)
            }
            if let down = record.avgDownloadBps {
                let text = ThroughputText(down, unit: settings.throughputUnit, preferBytes: preferBytes)
                MetricTile(title: String(localized: "Ø \(record.seriesTitle(.download))"), value: text.value, unit: text.unit, symbol: "arrow.down", tint: Theme.download)
            }
            if let max = record.maxBps {
                let text = ThroughputText(max, unit: settings.throughputUnit, preferBytes: preferBytes)
                MetricTile(title: String(localized: "Maximum"), value: text.value, unit: text.unit, symbol: "arrow.up.to.line")
            }
            if let min = record.minBps {
                let text = ThroughputText(min, unit: settings.throughputUnit, preferBytes: preferBytes)
                MetricTile(title: String(localized: "Minimum"), value: text.value, unit: text.unit, symbol: "arrow.down.to.line")
            }
            if let latency = record.latencyAvgMs {
                MetricTile(title: String(localized: "Ø Latency"), value: Formatters.number(latency, significant: true), unit: "ms", symbol: "waveform.path.ecg", tint: Theme.latency,
                           footnote: record.latencyMinMs.map { min in "\(Formatters.milliseconds(min)) – \(Formatters.milliseconds(record.latencyMaxMs))" })
            }
            if let jitter = record.jitterMs {
                MetricTile(title: String(localized: "Jitter"), value: Formatters.number(jitter, significant: true), unit: "ms", symbol: "waveform")
            }
            if let loss = record.packetLossPercent {
                MetricTile(title: String(localized: "Packet loss"), value: Formatters.number(loss), unit: "%", symbol: "drop.triangle", tint: loss > 0 ? Theme.loss : .primary)
            }
            if let retransmits = record.retransmits {
                MetricTile(title: String(localized: "TCP retransmits"), value: "\(retransmits)", symbol: "arrow.triangle.2.circlepath")
            }
            MetricTile(title: String(localized: "Duration"), value: Formatters.clock(record.duration), symbol: "timer")
        }
    }

    private var detailsCard: some View {
        Card(String(localized: "Details"), symbol: "info.circle") {
            EmptyView()
        } content: {
            VStack(alignment: .leading, spacing: 6) {
                InfoRow(label: String(localized: "Target device"), value: record.targetName)
                InfoRow(label: String(localized: "Target address"), value: record.targetAddress, monospaced: true)
                InfoRow(label: String(localized: "Source device"), value: record.sourceHostName)
                InfoRow(label: String(localized: "Network interface"), value: record.interfaceName.isEmpty ? nil : "\(record.interfaceDisplayName) (\(record.interfaceName))")
                InfoRow(label: String(localized: "Connection type"), value: record.connectionType.title)
                InfoRow(label: String(localized: "Method"), value: record.methodDescription)
                InfoRow(label: String(localized: "Measurement points"), value: "\(samples.count + latency.count)")
                if !record.errorMessages.isEmpty {
                    Divider()
                    Text(String(localized: "Errors and warnings")).font(.callout.weight(.semibold))
                    ForEach(record.errorMessages, id: \.self) { message in
                        Label(message, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.secondary)
                    }
                }
                Divider()
                Text(String(localized: "Notes")).font(.callout.weight(.semibold))
                TextField(String(localized: "Add a note, e.g. \"after replacing the switch\""), text: $record.notes, axis: .vertical)
                    .lineLimit(2...5)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { environment.store.save() }
                DisclosureGroup(String(localized: "Parameters (JSON)")) {
                    Text(record.parametersJSON)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.callout)
            }
        }
        .onDisappear { environment.store.save() }
    }

    private func exportPNG() {
        let view = VStack(alignment: .leading, spacing: 12) {
            Text(record.title).font(.title2.weight(.semibold))
            Text("\(record.date.formatted(date: .abbreviated, time: .shortened)) · \(record.methodDescription) · \(record.connectionType.title)")
                .foregroundStyle(.secondary)
            if !samples.isEmpty {
                chartView.frame(height: 360)
            }
            if !latency.isEmpty {
                LatencyChart(points: latency).frame(height: samples.isEmpty ? 360 : 160)
            }
            Text("Netfang").font(.caption).foregroundStyle(.tertiary)
        }
        .environment(settings)
        let height: CGFloat = (!samples.isEmpty && !latency.isEmpty) ? 620 : 460
        if let data = ExportService.png(of: view, size: CGSize(width: 1000, height: height)) {
            ExportService.save(data, suggestedName: ExportService.fileName(prefix: "chart", date: record.date) + ".png", type: .png)
        }
    }
}
