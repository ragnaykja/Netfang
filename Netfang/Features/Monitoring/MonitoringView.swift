import Charts
import SwiftData
import SwiftUI

struct MonitoringView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(AppSettings.self) private var settings
    @Query(sort: \NetworkDevice.name) private var devices: [NetworkDevice]

    var body: some View {
        let model = environment.monitoring
        PageScrollView {
            configurationCard(model)
            if let error = model.errorMessage {
                MessageBanner(style: .error, title: String(localized: "Monitoring could not be started"), message: error)
            }
            if model.isRunning || !model.latencyPoints.isEmpty {
                statusTiles(model)
                latencyCard(model)
                speedCard(model)
                eventsCard(model)
            }
        }
        .navigationTitle(String(localized: "Long-term Monitoring"))
        .navigationSubtitle(model.target.map { "\($0.name) · \($0.host)" } ?? "")
        .onAppear {
            if let id = environment.pendingTargetDeviceID {
                model.selectedDeviceID = id
                environment.pendingTargetDeviceID = nil
            }
        }
    }

    private func configurationCard(_ model: MonitoringViewModel) -> some View {
        @Bindable var model = model
        return Card(String(localized: "Configuration"), symbol: "slider.horizontal.3") {
            if model.isRunning {
                Button(role: .cancel) { model.stop() } label: {
                    Label(String(localized: "Stop monitoring"), systemImage: "stop.fill")
                }
                .controlSize(.large)
            } else {
                Button { model.start(devices: devices) } label: {
                    Label(String(localized: "Start monitoring"), systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
        } content: {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 16) {
                    TargetPicker(selectedDeviceID: $model.selectedDeviceID, adHocHost: $model.adHocHost, devices: devices)
                    Picker(String(localized: "Duration"), selection: $model.configuration.duration) {
                        ForEach(MonitoringDuration.allCases) { Text($0.title).tag($0) }
                    }
                    .frame(maxWidth: 220)
                }
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
                    GridRow {
                        Text(String(localized: "Passive monitoring"))
                            .font(.callout.weight(.semibold))
                        HStack {
                            Picker("", selection: $model.configuration.pingMethod) {
                                ForEach(PingMethod.allCases) { Text($0.title).tag($0) }
                            }
                            .labelsHidden()
                            .fixedSize()
                            Picker(String(localized: "every"), selection: $model.configuration.pingInterval) {
                                ForEach([0.5, 1.0, 2.0, 5.0, 10.0], id: \.self) { Text("\(Formatters.number($0)) s").tag($0) }
                            }
                            .fixedSize()
                            Text(String(localized: "Latency threshold"))
                            TextField("", value: $model.configuration.latencyThresholdMs, format: .number)
                                .frame(width: 60)
                                .textFieldStyle(.roundedBorder)
                            Text("ms").foregroundStyle(.secondary)
                        }
                    }
                    GridRow {
                        Toggle(String(localized: "Active speed tests"), isOn: $model.activeTestsEnabled)
                            .font(.callout.weight(.semibold))
                        HStack {
                            Picker(String(localized: "every"), selection: $model.activeTestIntervalMinutes) {
                                ForEach([1.0, 5, 10, 15, 30, 60, 120, 360], id: \.self) { Text(Formatters.duration($0 * 60)).tag($0) }
                            }
                            .fixedSize()
                            Picker(String(localized: "Duration"), selection: $model.configuration.activeTestDuration) {
                                ForEach([5, 10, 20, 30, 60], id: \.self) { Text("\($0) s").tag($0) }
                            }
                            .fixedSize()
                            Picker("", selection: $model.configuration.activeTestDirection) {
                                ForEach(TransferDirection.allCases) { Text($0.title).tag($0) }
                            }
                            .labelsHidden()
                            .fixedSize()
                            Text(String(localized: "Drop below"))
                            TextField("", value: $model.configuration.speedDropThresholdPercent, format: .number)
                                .frame(width: 50)
                                .textFieldStyle(.roundedBorder)
                            Text(String(localized: "% of the first test")).foregroundStyle(.secondary)
                        }
                        .disabled(!model.activeTestsEnabled)
                    }
                    GridRow {
                        Text(String(localized: "Energy"))
                            .font(.callout.weight(.semibold))
                        Toggle(String(localized: "Prevent idle sleep during monitoring"), isOn: $model.configuration.preventSleep)
                    }
                }
                .font(.callout)
                Text(String(localized: "Passive monitoring only sends small probe packets. Active speed tests load the network for their duration (iPerf3 server required on the target). After a connection loss, monitoring continues automatically as soon as the target answers again."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .disabled(model.isRunning)
        }
    }

    private func statusTiles(_ model: MonitoringViewModel) -> some View {
        let stats = model.latencyStatistics
        let lastSpeed = model.speedSamples.last(where: { $0.error == nil })
        let speedValue = ThroughputText(lastSpeed?.downloadBps ?? lastSpeed?.uploadBps, unit: settings.throughputUnit, preferBytes: settings.preferBytes)
        return LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], spacing: 10) {
            MetricTile(title: String(localized: "Status"), value: activityTitle(model.activity), symbol: activitySymbol(model.activity),
                       tint: model.activity == .waitingForConnection ? Theme.loss : .green,
                       footnote: model.isSleepPrevented ? String(localized: "Idle sleep prevented") : nil)
            MetricTile(title: String(localized: "Elapsed time"), value: Formatters.clock(model.elapsed), symbol: "timer",
                       footnote: model.remaining.map { String(localized: "\(Formatters.clock($0)) remaining") } ?? String(localized: "Unlimited"))
            MetricTile(title: String(localized: "Latency"), value: stats.current.map { Formatters.number($0, significant: true) } ?? "–", unit: "ms",
                       symbol: "waveform.path.ecg", tint: Theme.latency, footnote: stats.average.map { "Ø \(Formatters.milliseconds($0))" })
            MetricTile(title: String(localized: "Jitter"), value: stats.jitter.map { Formatters.number($0, significant: true) } ?? "–", unit: "ms", symbol: "waveform")
            MetricTile(title: String(localized: "Packet loss"), value: stats.lossPercent.map { Formatters.number($0) } ?? "–", unit: "%",
                       symbol: "drop.triangle", tint: (stats.lossPercent ?? 0) > 0 ? Theme.loss : .primary, footnote: "\(stats.lost) / \(stats.sent)")
            MetricTile(title: String(localized: "Connection drops"), value: "\(stats.outages)", symbol: "bolt.horizontal.circle", tint: stats.outages > 0 ? Theme.loss : .primary)
            MetricTile(title: String(localized: "Last speed test"), value: speedValue.value, unit: speedValue.unit, symbol: "speedometer", tint: Theme.download,
                       footnote: model.nextTestDate.map { date in
                           date > .now ? String(localized: "Next in \(Formatters.clock(date.timeIntervalSinceNow))") : String(localized: "Running …")
                       }, isPlaceholder: lastSpeed == nil)
            MetricTile(title: String(localized: "Problems"), value: "\(model.problemCount)", symbol: "exclamationmark.triangle", tint: model.problemCount > 0 ? Theme.warning : .primary)
        }
    }

    private func latencyCard(_ model: MonitoringViewModel) -> some View {
        Card(String(localized: "Latency"), symbol: "waveform.path.ecg") {
            if model.isRunning { LiveIndicator() }
        } content: {
            LatencyChart(points: model.latencyPoints, thresholdMs: model.configuration.latencyThresholdMs)
                .frame(height: 240)
            if model.latencyPoints.count > 600 {
                Text(String(localized: "Long series are shown as min/max range with mean per time slot; drops remain visible. All raw values are stored."))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    @ViewBuilder
    private func speedCard(_ model: MonitoringViewModel) -> some View {
        if model.activeTestsEnabled || !model.speedSamples.isEmpty {
            Card(String(localized: "Speed tests"), symbol: "speedometer") {
                if model.isRunning {
                    Button(String(localized: "Test now")) { model.runSpeedTestNow() }
                        .disabled(model.activity == .speedTest || model.activity == .waitingForConnection)
                }
            } content: {
                if model.activity == .speedTest {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(String(localized: "Speed test running …"))
                        if let last = model.currentTestPoints.last {
                            Text(Formatters.throughput(last.downloadBps ?? last.uploadBps, unit: settings.throughputUnit, preferBytes: settings.preferBytes))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if model.speedSamples.isEmpty {
                    Text(String(localized: "The first speed test starts a few seconds after the start."))
                        .foregroundStyle(.secondary)
                } else {
                    let unit = settings.throughputUnit.resolved(for: model.speedSamples.compactMap { $0.downloadBps ?? $0.uploadBps }.max() ?? 0, preferBytes: settings.preferBytes)
                    Chart {
                        ForEach(model.speedSamples) { sample in
                            if let down = sample.downloadBps {
                                LineMark(x: .value("Time", sample.t), y: .value(unit.symbol, unit.convert(down)), series: .value("Series", "Download"))
                                    .foregroundStyle(Theme.download)
                                PointMark(x: .value("Time", sample.t), y: .value(unit.symbol, unit.convert(down)))
                                    .foregroundStyle(Theme.download)
                            }
                            if let up = sample.uploadBps {
                                LineMark(x: .value("Time", sample.t), y: .value(unit.symbol, unit.convert(up)), series: .value("Series", "Upload"))
                                    .foregroundStyle(Theme.upload)
                                PointMark(x: .value("Time", sample.t), y: .value(unit.symbol, unit.convert(up)))
                                    .foregroundStyle(Theme.upload)
                            }
                            if sample.error != nil {
                                RuleMark(x: .value("Time", sample.t))
                                    .foregroundStyle(Theme.loss.opacity(0.5))
                                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                            }
                        }
                    }
                    .chartYAxisLabel(unit.symbol)
                    .chartXAxis {
                        AxisMarks(values: .automatic(desiredCount: 8)) { value in
                            AxisGridLine()
                            AxisValueLabel {
                                if let seconds = value.as(Double.self) { Text(Formatters.clock(seconds)) }
                            }
                        }
                    }
                    .frame(height: 200)
                }
            }
        }
    }

    private func eventsCard(_ model: MonitoringViewModel) -> some View {
        Card(String(localized: "Event log"), symbol: "list.bullet.clipboard") {
            if let id = model.recordID, !model.isRunning {
                Button(String(localized: "Show in results")) {
                    _ = id
                    environment.selection = .history
                }
                .buttonStyle(.link)
            }
        } content: {
            if model.events.isEmpty {
                Text(String(localized: "No events yet.")).foregroundStyle(.secondary)
            } else {
                EventList(events: model.events.reversed())
            }
        }
    }

    private func activityTitle(_ activity: MonitoringViewModel.Activity) -> String {
        switch activity {
        case .idle: String(localized: "Stopped")
        case .monitoring: String(localized: "Monitoring")
        case .speedTest: String(localized: "Speed test")
        case .waitingForConnection: String(localized: "Waiting for connection")
        }
    }

    private func activitySymbol(_ activity: MonitoringViewModel.Activity) -> String {
        switch activity {
        case .idle: "stop.circle"
        case .monitoring: "eye"
        case .speedTest: "speedometer"
        case .waitingForConnection: "wifi.exclamationmark"
        }
    }
}
