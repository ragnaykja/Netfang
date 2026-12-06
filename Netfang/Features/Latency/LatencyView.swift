import SwiftData
import SwiftUI

struct LatencyView: View {
    @Environment(AppEnvironment.self) private var environment
    @Query(sort: \NetworkDevice.name) private var devices: [NetworkDevice]

    var body: some View {
        @Bindable var model = environment.latencyMonitor
        let stats = model.statistics
        PageScrollView {
            MessageBanner(
                style: .info,
                title: String(localized: "Passive reachability monitoring"),
                message: String(localized: "Only small probe packets are sent here – the network is practically not loaded. Active bandwidth measurements (speed test, long-term monitoring with iPerf3) put additional load on the network.")
            )
            Card(String(localized: "Target and method"), symbol: "scope") {
                EmptyView()
            } content: {
                VStack(alignment: .leading, spacing: 12) {
                    TargetPicker(selectedDeviceID: $model.selectedDeviceID, adHocHost: $model.adHocHost, devices: devices)
                        .disabled(model.isRunning)
                    HStack(spacing: 16) {
                        Picker(String(localized: "Method"), selection: $model.method) {
                            ForEach(PingMethod.allCases) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .fixedSize()
                        if model.method == .tcp {
                            HStack {
                                Text(String(localized: "Port"))
                                TextField("", value: $model.tcpPort, format: .number.grouping(.never))
                                    .frame(width: 70)
                                    .textFieldStyle(.roundedBorder)
                            }
                        }
                        Picker(String(localized: "Interval"), selection: $model.interval) {
                            ForEach([0.2, 0.5, 1.0, 2.0, 5.0, 10.0], id: \.self) { Text("\(Formatters.number($0)) s").tag($0) }
                        }
                        .fixedSize()
                        HStack {
                            Text(String(localized: "Threshold"))
                            TextField("", value: $model.thresholdMs, format: .number)
                                .frame(width: 60)
                                .textFieldStyle(.roundedBorder)
                            Text("ms").foregroundStyle(.secondary)
                        }
                        Spacer()
                        if model.isRunning {
                            Button(role: .cancel) { model.stop() } label: {
                                Label(String(localized: "Stop"), systemImage: "stop.fill").frame(minWidth: 90)
                            }
                            .controlSize(.large)
                        } else {
                            Button { model.start(devices: devices) } label: {
                                Label(String(localized: "Start"), systemImage: "play.fill").frame(minWidth: 90)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                        }
                    }
                    if model.method == .tcp {
                        Text(String(localized: "TCP mode measures the duration of the TCP handshake. A refused connection also counts as an answer. Useful if the target blocks ICMP."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if model.isRunning {
                        Text(String(localized: "Method, interval and port can be changed during the measurement and apply immediately. To measure another target, stop the measurement first."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let error = model.errorMessage {
                        Text(error).foregroundStyle(.red).font(.callout)
                    }
                }
            }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 10)], spacing: 10) {
                MetricTile(title: String(localized: "Current"), value: number(stats.current), unit: "ms", symbol: "waveform.path.ecg", tint: Theme.latency, isPlaceholder: stats.current == nil)
                MetricTile(title: String(localized: "Average"), value: number(stats.average), unit: "ms", symbol: "equal", isPlaceholder: stats.average == nil)
                MetricTile(title: String(localized: "Minimum"), value: number(stats.minimum), unit: "ms", symbol: "arrow.down.to.line", isPlaceholder: stats.minimum == nil)
                MetricTile(title: String(localized: "Maximum"), value: number(stats.maximum), unit: "ms", symbol: "arrow.up.to.line", isPlaceholder: stats.maximum == nil)
                MetricTile(title: String(localized: "Jitter"), value: number(stats.jitter), unit: "ms", symbol: "waveform", isPlaceholder: stats.jitter == nil)
                MetricTile(title: String(localized: "Packet loss"), value: stats.lossPercent.map { Formatters.number($0) } ?? "–", unit: "%", symbol: "drop.triangle",
                           tint: (stats.lossPercent ?? 0) > 0 ? Theme.loss : .primary, footnote: "\(stats.lost) / \(stats.sent)")
                MetricTile(title: String(localized: "Connection drops"), value: "\(stats.outages)", symbol: "bolt.horizontal.circle", tint: stats.outages > 0 ? Theme.loss : .primary)
                MetricTile(title: String(localized: "Reachability"),
                           value: model.isReachable.map { $0 ? String(localized: "Reachable") : String(localized: "Unreachable") } ?? "–",
                           symbol: "dot.radiowaves.left.and.right",
                           tint: model.isReachable == false ? Theme.loss : (model.isReachable == true ? .green : .primary),
                           footnote: Formatters.clock(model.duration))
            }

            Card(String(localized: "Latency over time"), symbol: "chart.xyaxis.line") {
                if model.isRunning { LiveIndicator() }
            } content: {
                if model.points.isEmpty {
                    ContentUnavailableView(String(localized: "No data yet"), systemImage: "waveform.path.ecg",
                                           description: Text(String(localized: "Start the monitoring to see the latency in real time.")))
                        .frame(height: 260)
                } else {
                    LatencyChart(points: model.points, thresholdMs: model.thresholdMs)
                        .frame(height: 280)
                }
            }

            if !model.events.isEmpty {
                Card(String(localized: "Events"), symbol: "list.bullet") {
                    if !model.isRunning && !model.points.isEmpty {
                        if model.savedRecordID == nil {
                            Button(String(localized: "Save result")) { model.save() }
                        } else {
                            StatusBadge(text: String(localized: "Saved"), symbol: "checkmark", color: .green)
                        }
                    }
                } content: {
                    EventList(events: model.events.reversed())
                }
            }
        }
        .navigationTitle(String(localized: "Latency"))
        .navigationSubtitle(model.target.map { "\($0.name) · \($0.host)" } ?? "")
        .onAppear { model.applyPendingSelection() }
    }

    private func number(_ value: Double?) -> String {
        value.map { Formatters.number($0, significant: true) } ?? "–"
    }
}

/// List of monitoring events.
struct EventList: View {
    var events: [MonitoringEvent]
    var limit = 200

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(events.prefix(limit)) { event in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: event.kind.symbolName)
                        .foregroundStyle(event.kind.isProblem ? Theme.loss : .secondary)
                        .frame(width: 18)
                    Text(event.date.formatted(date: .omitted, time: .standard))
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Text(event.kind.title)
                        .font(.callout.weight(.medium))
                    Text(event.message)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                }
            }
            if events.count > limit {
                Text(String(localized: "… and \(events.count - limit) more"))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
    }
}
