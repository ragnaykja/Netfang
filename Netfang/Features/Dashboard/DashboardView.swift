import Charts
import SwiftData
import SwiftUI

struct DashboardView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(AppSettings.self) private var settings
    @Query(sort: \NetworkDevice.name) private var devices: [NetworkDevice]
    @Query(filter: #Predicate<MeasurementRecord> { $0.kindRaw == "iperf" || $0.kindRaw == "sshTransfer" || $0.kindRaw == "httpDownload" }, sort: \MeasurementRecord.date, order: .reverse)
    private var speedTests: [MeasurementRecord]

    @State private var latencyPoints: [LatencyPoint] = []
    @State private var isRefreshing = false

    private var network: NetworkSnapshot { environment.network }

    private var target: NetworkDevice? {
        if let id = UUID(uuidString: settings.dashboardTargetID), let device = devices.first(where: { $0.id == id }) {
            return device
        }
        return devices.first(where: \.isFavorite) ?? devices.first(where: { $0.iperfStatus == .ready }) ?? devices.first
    }

    var body: some View {
        PageScrollView {
            overviewTiles
            quickSpeedCard
            LazyVGrid(columns: [GridItem(.flexible(), spacing: Theme.spacing, alignment: .top), GridItem(.flexible(), spacing: Theme.spacing, alignment: .top)], spacing: Theme.spacing) {
                connectionCard
                if network.primary?.connectionType == .wifi || network.wifi != nil {
                    wifiCard
                } else {
                    gatewayCard
                }
                latencyCard
                recentTestsCard
                devicesCard
                interfacesCard
            }
        }
        .navigationTitle(String(localized: "Dashboard"))
        .navigationSubtitle(network.computerName)
        .toolbar {
            ToolbarItem {
                Button {
                    Task {
                        isRefreshing = true
                        await environment.refreshNetwork()
                        isRefreshing = false
                    }
                } label: {
                    Label(String(localized: "Refresh"), systemImage: "arrow.clockwise")
                }
                .disabled(isRefreshing)
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    environment.navigate(to: .speedTest, device: target?.id)
                } label: {
                    Label(String(localized: "Speed test"), systemImage: "speedometer")
                }
            }
        }
        .task(id: target?.id) {
            await runLatencyLoop()
        }
    }

    // MARK: Tiles

    private var overviewTiles: some View {
        let primary = network.primary
        let recent = speedTests.prefix(10)
        let averageDownload = average(recent.compactMap(\.avgDownloadBps))
        let averageUpload = average(recent.compactMap(\.avgUploadBps))
        let latest = latencyPoints.last?.rttMs
        let speed = ThroughputText(averageDownload ?? averageUpload, unit: settings.throughputUnit, preferBytes: settings.preferBytes)

        return LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), spacing: 10)], spacing: 10) {
            MetricTile(
                title: String(localized: "Connection"),
                value: primary?.connectionType.title ?? String(localized: "Offline"),
                symbol: primary?.connectionType.symbolName ?? "network.slash",
                tint: primary == nil ? .red : .green,
                footnote: primary.map { "\($0.displayName) · \($0.name)" }
            )
            MetricTile(
                title: String(localized: "Link speed"),
                value: linkSpeedText(primary),
                symbol: "bolt.horizontal",
                footnote: primary?.connectionType == .wifi ? String(localized: "Current Wi-Fi transmit rate") : String(localized: "Negotiated"),
                isPlaceholder: linkSpeedText(primary) == String(localized: "Not available")
            )
            MetricTile(
                title: String(localized: "Average speed"),
                value: speed.value,
                unit: speed.unit,
                symbol: "speedometer",
                tint: Theme.download,
                footnote: recent.isEmpty ? String(localized: "No tests yet") : String(localized: "Last \(recent.count) speed tests"),
                isPlaceholder: averageDownload == nil && averageUpload == nil
            )
            MetricTile(
                title: String(localized: "Current latency"),
                value: latest.map { Formatters.number($0, significant: true) } ?? "–",
                unit: latest == nil ? nil : "ms",
                symbol: "waveform.path.ecg",
                tint: Theme.latency,
                footnote: target.map { String(localized: "to \($0.name)") } ?? String(localized: "No target device"),
                isPlaceholder: latest == nil
            )
        }
    }

    private func linkSpeedText(_ interface: InterfaceDetails?) -> String {
        guard let interface else { return String(localized: "Not available") }
        if interface.connectionType == .wifi, let rate = network.wifi?.transmitRateMbps {
            return Formatters.throughput(rate * 1e6)
        }
        return Formatters.linkSpeed(interface.linkSpeedBps)
    }

    // MARK: Cards

    private var connectionCard: some View {
        let primary = network.primary
        return Card(String(localized: "Network connection"), symbol: "network") {
            if let primary {
                StatusBadge(text: primary.connectionType.title, symbol: primary.connectionType.symbolName, color: .green)
            } else {
                StatusBadge(text: String(localized: "Offline"), symbol: "network.slash", color: .red)
            }
        } content: {
            VStack(spacing: 7) {
                InfoRow(label: String(localized: "Active interface"), value: primary.map { "\($0.displayName) (\($0.name))" })
                InfoRow(label: String(localized: "Connection type"), value: primary?.connectionType.title)
                InfoRow(label: String(localized: "Local IPv4 address"), value: primary?.primaryIPv4.map { address in
                    let prefix = primary?.ipv4.first?.prefixLength ?? 0
                    return prefix > 0 ? "\(address)/\(prefix)" : address
                }, monospaced: true)
                InfoRow(label: String(localized: "IPv6 address"), value: primary?.primaryIPv6, monospaced: true)
                InfoRow(label: String(localized: "MAC address"), value: primary?.macAddress, monospaced: true)
                InfoRow(label: String(localized: "Negotiated speed"), value: primary?.connectionType == .wifi ? network.wifi?.transmitRateMbps.map { Formatters.throughput($0 * 1e6) } : primary?.linkSpeedBps.map { Formatters.linkSpeed($0) })
                InfoRow(label: "MTU", value: primary?.mtu.map { "\($0) Byte" })
                InfoRow(label: String(localized: "Default gateway"), value: network.gatewayIPv4, monospaced: true)
                if let gateway6 = network.gatewayIPv6 {
                    InfoRow(label: String(localized: "IPv6 gateway"), value: gateway6, monospaced: true)
                }
                InfoRow(label: String(localized: "DNS servers"), value: network.dnsServers.isEmpty ? nil : network.dnsServers.prefix(3).joined(separator: ", "), monospaced: true)
            }
        }
    }

    private var wifiCard: some View {
        let wifi = network.wifi
        return Card(String(localized: "Wi-Fi"), symbol: "wifi") {
            if let quality = wifi?.signalQuality {
                StatusBadge(text: quality.title, symbol: "wifi", color: quality.level >= 0.75 ? .green : (quality.level >= 0.5 ? .orange : .red))
            }
        } content: {
            if let wifi {
                VStack(spacing: 7) {
                    InfoRow(label: String(localized: "Network (SSID)"), value: wifi.ssid, unavailableText: String(localized: "Hidden by macOS (location permission)"))
                    InfoRow(label: "BSSID", value: wifi.bssid, monospaced: true, unavailableText: String(localized: "Hidden by macOS (location permission)"))
                    if let rssi = wifi.rssi {
                        HStack {
                            Text(String(localized: "Signal strength")).foregroundStyle(.secondary)
                            Spacer()
                            Gauge(value: Double(min(max(rssi, -90), -30) + 90), in: 0...60) { EmptyView() }
                                .gaugeStyle(.accessoryLinearCapacity)
                                .tint(Gradient(colors: [.red, .orange, .green]))
                                .frame(width: 90)
                            Text("\(rssi) dBm").monospacedDigit()
                        }
                        .font(.callout)
                    } else {
                        InfoRow(label: String(localized: "Signal strength"), value: nil)
                    }
                    InfoRow(label: String(localized: "Noise"), value: wifi.noise.map { "\($0) dBm" })
                    InfoRow(label: String(localized: "Signal-to-noise ratio"), value: wifi.snr.map { "\($0) dB" })
                    InfoRow(label: String(localized: "Signal quality"), value: wifi.signalQuality?.title)
                    InfoRow(label: String(localized: "Frequency band"), value: wifi.band)
                    InfoRow(label: String(localized: "Channel"), value: wifi.channel.map { channel in
                        wifi.channelWidthMHz.map { "\(channel) (\($0) MHz)" } ?? "\(channel)"
                    })
                    InfoRow(label: String(localized: "Standard"), value: wifi.phyMode)
                    InfoRow(label: String(localized: "Transmit rate"), value: wifi.transmitRateMbps.map { "\(Formatters.number($0)) Mbit/s" })
                    InfoRow(label: String(localized: "Security"), value: wifi.security)
                }
            } else {
                Text(String(localized: "Wi-Fi information is not available."))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var gatewayCard: some View {
        Card(String(localized: "Router"), symbol: "wifi.router") {
            EmptyView()
        } content: {
            VStack(spacing: 7) {
                InfoRow(label: String(localized: "Default gateway"), value: network.gatewayIPv4, monospaced: true)
                InfoRow(label: String(localized: "Gateway vendor"), value: gatewayDevice?.vendor)
                InfoRow(label: String(localized: "Wi-Fi"), value: nil, unavailableText: String(localized: "Not connected via Wi-Fi"))
                Text(String(localized: "Connected via cable – Wi-Fi values such as signal strength, band and channel do not apply."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Quick speed test

    private struct QuickTarget: Identifiable {
        var id: String { host }
        var deviceID: UUID?
        var title: String
        var host: String
        var symbol: String
    }

    /// Router plus NAS-like devices – the typical "how fast is my network?" targets.
    private var quickTargets: [QuickTarget] {
        var targets: [QuickTarget] = []
        if let gateway = network.gatewayIPv4 {
            targets.append(QuickTarget(deviceID: gatewayDevice?.id, title: String(localized: "Router"), host: gateway, symbol: "wifi.router"))
        }
        let candidates = devices.filter { device in
            device.address != network.gatewayIPv4
                && ([.nas, .raspberryPi].contains(device.deviceType) || device.isFavorite)
        }
        for device in candidates.prefix(4) where !device.address.isEmpty {
            targets.append(QuickTarget(deviceID: device.id, title: device.name, host: device.address, symbol: device.symbolName))
        }
        return targets
    }

    private var quickSpeedCard: some View {
        Card(String(localized: "How fast is my network?"), symbol: "speedometer") {
            EmptyView()
        } content: {
            VStack(alignment: .leading, spacing: 10) {
                Text(String(localized: "Measures the real throughput between this Mac and a device. Netfang finds out by itself whether iPerf3, SSH or a web server can be used."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if quickTargets.isEmpty {
                    Text(String(localized: "No router or NAS found yet – search for devices or enter an address in the speed test."))
                        .font(.callout)
                }
                HStack(spacing: 10) {
                    ForEach(quickTargets) { target in
                        Button {
                            environment.speedTest.quickTest(deviceID: target.deviceID, host: target.host)
                            environment.selection = .speedTest
                        } label: {
                            Label {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(String(localized: "Test \(target.title)"))
                                    Text(target.host).font(.caption).foregroundStyle(.secondary).monospaced()
                                }
                            } icon: {
                                Image(systemName: target.symbol)
                            }
                            .padding(.vertical, 2)
                        }
                        .controlSize(.large)
                        .disabled(environment.speedTest.isBusy)
                    }
                    Button(String(localized: "Other device …")) {
                        environment.navigate(to: .speedTest, device: target?.id)
                    }
                    .controlSize(.large)
                }
            }
        }
    }

    private var gatewayDevice: NetworkDevice? {
        guard let gateway = network.gatewayIPv4 else { return nil }
        return devices.first { $0.address == gateway }
    }

    private var latencyCard: some View {
        @Bindable var settings = settings
        let stats = LatencyStatistics.compute(latencyPoints)
        return Card(String(localized: "Latency to target device"), symbol: "waveform.path.ecg") {
            Picker("", selection: $settings.dashboardTargetID) {
                ForEach(devices) { device in
                    Text(device.name).tag(device.id.uuidString)
                }
            }
            .labelsHidden()
            .frame(maxWidth: 200)
            .disabled(devices.isEmpty)
        } content: {
            if let target {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 18) {
                        stat(String(localized: "Current"), Formatters.milliseconds(stats.current))
                        stat(String(localized: "Average"), Formatters.milliseconds(stats.average))
                        stat(String(localized: "Jitter"), Formatters.milliseconds(stats.jitter))
                        stat(String(localized: "Loss"), Formatters.percent(stats.lossPercent))
                    }
                    if latencyPoints.isEmpty {
                        ProgressView().frame(maxWidth: .infinity, minHeight: 90)
                    } else {
                        LatencyChart(points: latencyPoints)
                            .frame(height: 110)
                    }
                    Text(String(localized: "\(settings.pingMethod.title) to \(target.address) every 2 s while the dashboard is visible"))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            } else {
                Text(String(localized: "Add a device to see its latency here."))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func stat(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.callout.weight(.semibold)).monospacedDigit()
        }
    }

    private var recentTestsCard: some View {
        Card(String(localized: "Recent speed tests"), symbol: "clock.arrow.circlepath") {
            Button(String(localized: "All results")) { environment.selection = .history }
                .buttonStyle(.link)
        } content: {
            if speedTests.isEmpty {
                Text(String(localized: "No speed tests yet."))
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 8) {
                    ForEach(speedTests.prefix(5)) { record in
                        HStack(spacing: 10) {
                            Image(systemName: record.connectionType.symbolName)
                                .foregroundStyle(.secondary)
                                .frame(width: 18)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(record.targetName).font(.callout).lineLimit(1)
                                Text(record.date.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if let down = record.avgDownloadBps {
                                Label(Formatters.throughput(down, unit: settings.throughputUnit, preferBytes: settings.preferBytes), systemImage: "arrow.down")
                                    .foregroundStyle(Theme.download)
                            }
                            if let up = record.avgUploadBps {
                                Label(Formatters.throughput(up, unit: settings.throughputUnit, preferBytes: settings.preferBytes), systemImage: "arrow.up")
                                    .foregroundStyle(Theme.upload)
                            }
                        }
                        .font(.callout.monospacedDigit())
                    }
                }
            }
        }
    }

    private var devicesCard: some View {
        let reachable = devices.filter { $0.isReachable == true }.count
        let iperf = devices.filter { $0.iperfStatus == .ready }.count
        return Card(String(localized: "Network devices"), symbol: "network") {
            Button(String(localized: "Manage")) { environment.selection = .devices }
                .buttonStyle(.link)
        } content: {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 24) {
                    stat(String(localized: "Known"), "\(devices.count)")
                    stat(String(localized: "Reachable"), "\(reachable)")
                    stat(String(localized: "iPerf3 server"), "\(iperf)")
                }
                if devices.isEmpty {
                    Button {
                        environment.selection = .devices
                        environment.devices.discover()
                    } label: {
                        Label(String(localized: "Search for devices"), systemImage: "magnifyingglass")
                    }
                } else {
                    ForEach(devices.sorted { $0.isFavorite && !$1.isFavorite }.prefix(5)) { device in
                        HStack(spacing: 8) {
                            DeviceIcon(symbol: device.symbolName, size: 22)
                            Text(device.name).font(.callout).lineLimit(1)
                            Spacer()
                            Text(device.address).font(.caption.monospaced()).foregroundStyle(.secondary)
                            Image(systemName: device.iperfStatus.symbolName)
                                .foregroundStyle(device.iperfStatus.color)
                                .help(device.iperfStatus.title)
                        }
                    }
                }
            }
        }
    }

    private var interfacesCard: some View {
        Card(String(localized: "Network interfaces"), symbol: "point.3.connected.trianglepath.dotted") {
            EmptyView()
        } content: {
            VStack(spacing: 8) {
                ForEach(network.interfaces.filter { $0.isActive || $0.connectionType == .ethernet || $0.connectionType == .wifi }) { interface in
                    HStack(spacing: 8) {
                        Image(systemName: interface.connectionType.symbolName)
                            .foregroundStyle(interface.isActive ? .green : .secondary)
                            .frame(width: 18)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("\(interface.displayName) (\(interface.name))").font(.callout).lineLimit(1)
                            Text(interface.preferredAddress ?? String(localized: "Not connected"))
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if interface.isPrimary {
                            StatusBadge(text: String(localized: "Primary"), symbol: nil, color: .accentColor)
                        }
                        Text(interface.connectionType == .wifi ? "" : Formatters.linkSpeed(interface.linkSpeedBps))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    // MARK: Helpers

    private func average(_ values: [Double]) -> Double? {
        values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
    }

    private func runLatencyLoop() async {
        latencyPoints = []
        guard let target else { return }
        let host = target.address
        let port = target.iperfPort
        let method = settings.pingMethod
        let stream = environment.latency.monitor(host: host, method: method, port: port, interval: .seconds(2), timeout: .seconds(1))
        for await point in stream {
            latencyPoints.append(point)
            if latencyPoints.count > 90 { latencyPoints.removeFirst(latencyPoints.count - 90) }
        }
    }
}
