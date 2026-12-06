import SwiftData
import SwiftUI

struct SpeedTestView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(AppSettings.self) private var settings
    @Query(sort: \NetworkDevice.name) private var devices: [NetworkDevice]

    var body: some View {
        let model = environment.speedTest
        PageScrollView {
            SpeedTestConfigurationCard(model: model, devices: devices)
            statusSection(model)
            SpeedTestMetricsGrid(model: model)
            chartCard(model)
            if settings.measureLatencyDuringTests && (!model.latencyPoints.isEmpty || model.isBusy) {
                latencyCard(model)
            }
            if model.state == .finished || model.state == .cancelled {
                resultCard(model)
            }
        }
        .navigationTitle(String(localized: "Speed Test"))
        .navigationSubtitle(model.activeTarget.map { target in
            [target.name, target.host, model.activeMethod?.title].compactMap { $0 }.joined(separator: " · ")
        } ?? "")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if model.isBusy {
                    Button(role: .cancel) { model.cancel() } label: {
                        Label(String(localized: "Cancel"), systemImage: "stop.fill")
                    }
                    .help(String(localized: "Cancel the measurement (⌘.)"))
                } else {
                    Button { model.start() } label: {
                        Label(String(localized: "Start"), systemImage: "play.fill")
                    }
                    .help(String(localized: "Start the measurement (⌘R)"))
                }
            }
        }
        .onAppear {
            model.applyPendingSelection()
            if model.availability == nil && !model.isBusy { model.scheduleDetection() }
        }
    }

    @ViewBuilder
    private func statusSection(_ model: SpeedTestViewModel) -> some View {
        switch model.state {
        case .checking:
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(model.checkingMessage)
                    .foregroundStyle(.secondary)
            }
            .card()
        case .failed(let message):
            MessageBanner(
                style: .error,
                title: String(localized: "Measurement not possible"),
                message: message,
                actionTitle: model.showSetupHelp ? String(localized: "Open setup assistant") : nil,
                action: model.showSetupHelp ? {
                    environment.setupGuideHost = model.activeTarget?.host
                    environment.selection = .setupGuide
                } : nil
            )
        case .cancelled:
            MessageBanner(style: .warning, title: String(localized: "Measurement cancelled"),
                          message: model.points.isEmpty ? nil : String(localized: "The values measured so far are shown. You can save them as a partial result."),
                          actionTitle: model.points.isEmpty || model.savedRecordID != nil ? nil : String(localized: "Save partial result"),
                          action: { model.savePartialResult() })
        default:
            EmptyView()
        }
    }

    private func chartCard(_ model: SpeedTestViewModel) -> some View {
        @Bindable var settings = settings
        @Bindable var model = model
        return Card(String(localized: "Throughput"), symbol: "chart.xyaxis.line") {
            HStack(spacing: 12) {
                if model.state == .running { LiveIndicator() }
                ChartControls(options: $model.chartOptions, unit: $settings.throughputUnit)
            }
        } content: {
            if model.displayedPoints.isEmpty {
                ContentUnavailableView {
                    Label(model.isBusy ? String(localized: "Waiting for the first measurement …") : String(localized: "No measurement yet"),
                          systemImage: "chart.xyaxis.line")
                } description: {
                    Text(String(localized: "Choose a target device and start the test. Netfang picks a suitable method automatically; values appear in real time."))
                }
                .frame(height: 300)
            } else {
                ThroughputChart(
                    points: model.displayedPoints,
                    series: model.visibleSeries,
                    unit: settings.throughputUnit,
                    preferBytes: settings.preferBytes,
                    options: model.chartOptions,
                    dipThresholdPercent: settings.dipThresholdPercent,
                    movingAverageWindow: settings.movingAverageWindow,
                    isLive: model.state == .running
                )
                .frame(minHeight: 320)
                if model.chartOptions.paused {
                    Label(String(localized: "Display paused – the measurement continues in the background."), systemImage: "pause.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func latencyCard(_ model: SpeedTestViewModel) -> some View {
        Card(String(localized: "Latency under load"), symbol: "waveform.path.ecg") {
            Text(settings.pingMethod.title).font(.caption).foregroundStyle(.secondary)
        } content: {
            if model.latencyPoints.isEmpty {
                Text(String(localized: "Latency is measured in parallel to the throughput test."))
                    .foregroundStyle(.secondary)
                    .frame(height: 120)
            } else {
                LatencyChart(points: model.latencyPoints)
                    .frame(height: 150)
            }
        }
    }

    private func resultCard(_ model: SpeedTestViewModel) -> some View {
        Card(String(localized: "Result"), symbol: "checkmark.seal") {
            if model.savedRecordID != nil {
                Button(String(localized: "Show in results")) { environment.selection = .history }
                    .buttonStyle(.link)
            }
        } content: {
            VStack(alignment: .leading, spacing: 8) {
                if model.activeConfiguration != nil {
                    InfoRow(label: String(localized: "Method"), value: model.methodDescription)
                }
                if let system = model.remoteSystem {
                    InfoRow(label: String(localized: "Remote system"), value: system)
                }
                ForEach(model.connectionNotes, id: \.self) { note in
                    Text(note).font(.caption).foregroundStyle(.secondary)
                }
                if model.activeConfiguration?.direction.includesUpload == true {
                    InfoRow(label: String(localized: "Average upload (receiver)"), value: Formatters.throughput(model.finalUploadBps, unit: settings.throughputUnit, preferBytes: settings.preferBytes))
                }
                if model.activeConfiguration?.direction.includesDownload == true {
                    InfoRow(label: String(localized: "Average download (receiver)"), value: Formatters.throughput(model.finalDownloadBps, unit: settings.throughputUnit, preferBytes: settings.preferBytes))
                }
                if let idle = model.idleLatency?.average {
                    InfoRow(label: String(localized: "Idle latency"), value: Formatters.milliseconds(idle))
                }
                if let loaded = model.latencyStats.average {
                    InfoRow(label: String(localized: "Latency under load"), value: Formatters.milliseconds(loaded))
                }
                if let cpu = model.summary?.cpuLocalPercent {
                    InfoRow(label: String(localized: "CPU load (local / remote)"),
                            value: "\(Formatters.percent(cpu)) / \(Formatters.percent(model.summary?.cpuRemotePercent))")
                }
                if let info = model.startInfo {
                    InfoRow(label: String(localized: "Connection"), value: "\(info.localHost ?? "?") → \(info.remoteHost ?? "?"):\(info.remotePort.map(String.init) ?? "?")", monospaced: true)
                    if let version = info.version {
                        InfoRow(label: String(localized: "Server version"), value: version)
                    }
                }
                if model.activeMethod == .iperf3, let executable = model.executable {
                    InfoRow(label: String(localized: "iperf3 used"), value: "\(executable.version?.description ?? "?") – \(executable.source.title)")
                }
                if model.activeMethod == .ssh {
                    Text(String(localized: "SSH encrypts the data. On slow devices the encryption can limit the result below the network speed – iPerf3 measures without this overhead."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let command = model.equivalentCommand {
                    Divider()
                    Text(String(localized: "Equivalent terminal command"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    CopyableCommand(command: command)
                }
            }
        }
    }
}

// MARK: - Configuration

struct SpeedTestConfigurationCard: View {
    @Bindable var model: SpeedTestViewModel
    var devices: [NetworkDevice]
    @Environment(AppEnvironment.self) private var environment
    @State private var showAdvanced = false

    var body: some View {
        Card(String(localized: "Configuration"), symbol: "slider.horizontal.3") {
            if model.showsIPerfOptions {
            Button {
                withAnimation(.snappy) { showAdvanced.toggle() }
            } label: {
                Label(showAdvanced ? String(localized: "Fewer options") : String(localized: "More options"),
                      systemImage: showAdvanced ? "chevron.up" : "chevron.down")
            }
            .buttonStyle(.borderless)
            }
        } content: {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline, spacing: 16) {
                    TargetPicker(selectedDeviceID: $model.selectedDeviceID, adHocHost: $model.adHocHost, devices: devices)
                    Picker(String(localized: "Method"), selection: $model.method) {
                        ForEach(ThroughputMethod.allCases) { method in
                            Text(method.title).tag(method)
                        }
                    }
                    .pickerStyle(.segmented)
                    .fixedSize()
                }
                .disabled(model.isBusy)

                MethodAvailabilityRow(model: model)

                if model.showsSSHLogin {
                    SSHLoginRow(model: model)
                        .disabled(model.isBusy)
                }
                if model.showsHTTPLink {
                    HTTPLinkRow(model: model)
                        .disabled(model.isBusy)
                }

                Picker(String(localized: "Direction"), selection: $model.configuration.direction) {
                    ForEach(TransferDirection.allCases) { direction in
                        Label(direction.title, systemImage: direction.symbolName).tag(direction)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 420)
                .disabled(model.isBusy || model.plannedMethod == .http)
                .help(model.plannedMethod == .http ? String(localized: "HTTP can only measure the download direction.") : "")

                HStack(spacing: 16) {
                    Picker(String(localized: "Profile"), selection: $model.profile) {
                        ForEach(TestProfile.allCases) { profile in
                            Text("\(profile.title) (\(profile.durationLabel))").tag(profile)
                        }
                    }
                    .frame(maxWidth: 320)
                    if model.profile == .custom {
                        Stepper(value: $model.customDuration, in: 1...86_400, step: model.customDuration >= 60 ? 30 : 5) {
                            Text(String(localized: "Duration: \(Formatters.duration(TimeInterval(model.customDuration)))"))
                                .monospacedDigit()
                        }
                        .fixedSize()
                    }
                    if model.showsIPerfOptions {
                        Picker(String(localized: "Protocol"), selection: $model.configuration.transport) {
                            ForEach(TransportProtocol.allCases) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .fixedSize()
                        Stepper(value: $model.configuration.parallelStreams, in: 1...128) {
                            Text(String(localized: "Streams: \(model.configuration.parallelStreams)")).monospacedDigit()
                        }
                        .fixedSize()
                        .help(String(localized: "Number of parallel connections (iperf3 -P)"))
                    }
                    Spacer()
                    startButton
                }

                if model.showsIPerfOptions && model.configuration.transport == .udp {
                    HStack {
                        Text(String(localized: "UDP target bandwidth"))
                        TextField("", value: $model.configuration.udpBandwidthMbps, format: .number)
                            .frame(width: 90)
                            .textFieldStyle(.roundedBorder)
                        Text("Mbit/s").foregroundStyle(.secondary)
                        Text(String(localized: "UDP sends at exactly this rate; jitter and packet loss are measured by the receiver."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if showAdvanced && model.showsIPerfOptions {
                    advancedOptions
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
        }
    }

    private var startButton: some View {
        Group {
            if model.isBusy {
                Button(role: .cancel) { model.cancel() } label: {
                    Label(String(localized: "Cancel"), systemImage: "stop.fill").frame(minWidth: 110)
                }
                .controlSize(.large)
            } else {
                Button { model.start() } label: {
                    Label(String(localized: "Start test"), systemImage: "play.fill").frame(minWidth: 110)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private var advancedOptions: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
            GridRow {
                Text(String(localized: "Port"))
                TextField("", value: $model.configuration.port, format: .number.grouping(.never))
                    .frame(width: 80)
                    .textFieldStyle(.roundedBorder)
                    .disabled(model.selectedDeviceID != nil)
                    .help(String(localized: "For saved devices the port of the device is used."))
                Text(String(localized: "Measurement interval"))
                Picker("", selection: $model.configuration.reportInterval) {
                    ForEach([0.1, 0.25, 0.5, 1.0, 2.0, 5.0], id: \.self) { value in
                        Text("\(Formatters.number(value)) s").tag(value)
                    }
                }
                .labelsHidden()
                .frame(width: 100)
            }
            GridRow {
                Text(String(localized: "Network interface"))
                Picker("", selection: $model.interfaceName) {
                    Text(String(localized: "Automatic (system routing)")).tag(String?.none)
                    ForEach(environment.network.activeInterfaces) { interface in
                        Text(interface.menuTitle).tag(Optional(interface.name))
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 360)
                Text(String(localized: "IP version"))
                Picker("", selection: $model.configuration.ipVersion) {
                    ForEach(IPVersionPreference.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 220)
            }
            GridRow {
                Text(String(localized: "Omit start phase"))
                Stepper(value: $model.configuration.omitSeconds, in: 0...30) {
                    Text("\(model.configuration.omitSeconds) s").monospacedDigit()
                }
                .help(String(localized: "Excludes the first seconds (TCP slow start) from the statistics (iperf3 -O)."))
                Text(String(localized: "TCP bandwidth limit"))
                HStack {
                    TextField("", value: $model.configuration.tcpBandwidthLimitMbps, format: .number)
                        .frame(width: 80)
                        .textFieldStyle(.roundedBorder)
                    Text(String(localized: "Mbit/s (0 = unlimited)")).foregroundStyle(.secondary)
                }
                .disabled(model.configuration.transport == .udp)
            }
            GridRow {
                Text(String(localized: "Command"))
                    .foregroundStyle(.secondary)
                CopyableCommand(command: model.commandPreview)
                    .gridCellColumns(3)
            }
        }
        .font(.callout)
    }
}

/// Picker for a saved device or a free address.
struct TargetPicker: View {
    @Binding var selectedDeviceID: UUID?
    @Binding var adHocHost: String
    var devices: [NetworkDevice]

    var body: some View {
        HStack(spacing: 8) {
            Picker(String(localized: "Target"), selection: $selectedDeviceID) {
                Text(String(localized: "Enter address …")).tag(UUID?.none)
                if !devices.isEmpty { Divider() }
                ForEach(devices.sorted { $0.isFavorite && !$1.isFavorite }) { device in
                    Label("\(device.name) (\(device.address))", systemImage: device.symbolName).tag(Optional(device.id))
                }
            }
            .frame(minWidth: 260, maxWidth: 380)
            if selectedDeviceID == nil {
                TextField(String(localized: "IP address or host name"), text: $adHocHost)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 200)
            }
        }
    }
}

// MARK: - Metrics

struct SpeedTestMetricsGrid: View {
    var model: SpeedTestViewModel
    @Environment(AppSettings.self) private var settings

    var body: some View {
        let config = model.activeConfiguration ?? model.configuration
        let up = model.uploadStats
        let down = model.downloadStats
        let primary = config.direction == .upload ? up : down
        let latency = model.latencyStats
        let isUDP = config.transport == .udp
        let finished = model.state == .finished

        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], spacing: 10) {
            if config.direction.includesUpload {
                tile(String(localized: "Current upload"), up.current, symbol: "arrow.up", tint: Theme.upload)
            }
            if config.direction.includesDownload {
                tile(String(localized: "Current download"), down.current, symbol: "arrow.down", tint: Theme.download)
            }
            tile(String(localized: "Average"), finished ? (config.direction == .upload ? model.finalUploadBps : model.finalDownloadBps) : primary.average,
                 symbol: "equal", footnote: config.direction == .bidirectional ? String(localized: "Download direction") : nil)
            tile(String(localized: "Maximum"), primary.maximum, symbol: "arrow.up.to.line")
            tile(String(localized: "Minimum"), primary.minimum, symbol: "arrow.down.to.line")

            if settings.measureLatencyDuringTests || model.latencyPoints.count > 0 {
                MetricTile(title: String(localized: "Latency"), value: latency.current.map { Formatters.number($0, significant: true) } ?? "–", unit: "ms",
                           symbol: "waveform.path.ecg", tint: Theme.latency,
                           footnote: latency.average.map { String(localized: "Ø \(Formatters.milliseconds($0)) under load") },
                           isPlaceholder: latency.current == nil)
            }
            if isUDP {
                MetricTile(title: String(localized: "Jitter (UDP)"), value: model.udpJitterMs.map { Formatters.number($0, significant: true) } ?? "–", unit: "ms",
                           symbol: "waveform", footnote: config.direction == .upload && !finished ? String(localized: "Available at the end of the test") : nil,
                           isPlaceholder: model.udpJitterMs == nil)
                MetricTile(title: String(localized: "Packet loss (UDP)"), value: model.udpLossPercent.map { Formatters.number($0) } ?? "–", unit: "%",
                           symbol: "drop.triangle", tint: (model.udpLossPercent ?? 0) > 1 ? Theme.loss : .primary,
                           isPlaceholder: model.udpLossPercent == nil)
            } else if latency.sent > 0 {
                MetricTile(title: String(localized: "Jitter (ping)"), value: latency.jitter.map { Formatters.number($0, significant: true) } ?? "–", unit: "ms",
                           symbol: "waveform", isPlaceholder: latency.jitter == nil)
                MetricTile(title: String(localized: "Packet loss (ping)"), value: latency.lossPercent.map { Formatters.number($0) } ?? "–", unit: "%",
                           symbol: "drop.triangle", tint: (latency.lossPercent ?? 0) > 1 ? Theme.loss : .primary,
                           footnote: "\(latency.lost)/\(latency.sent)")
            }
            if !isUDP && config.direction.includesUpload, let retransmits = model.totalRetransmits {
                MetricTile(title: String(localized: "TCP retransmits"), value: "\(retransmits)", symbol: "arrow.triangle.2.circlepath",
                           tint: retransmits > 0 ? Theme.warning : .primary)
            }
            MetricTile(title: String(localized: "Elapsed time"), value: Formatters.clock(model.elapsed),
                       symbol: "timer", footnote: model.activeConfiguration.map { String(localized: "of \(Formatters.clock(TimeInterval($0.duration)))") })
        }
    }

    private func tile(_ title: String, _ value: Double?, symbol: String, tint: Color = .primary, footnote: String? = nil) -> some View {
        let text = ThroughputText(value, unit: settings.throughputUnit, preferBytes: settings.preferBytes)
        return MetricTile(title: title, value: text.value, unit: text.unit, symbol: symbol, tint: tint, footnote: footnote, isPlaceholder: value == nil)
    }
}
