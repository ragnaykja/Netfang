import SwiftUI

struct ServerView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(AppSettings.self) private var settings

    var body: some View {
        @Bindable var model = environment.server
        PageScrollView {
            Card(String(localized: "Integrated iPerf3 server"), symbol: "server.rack") {
                if model.isRunning {
                    StatusBadge(text: String(localized: "Running on port \(String(model.listeningPort ?? model.port))"), symbol: "dot.radiowaves.left.and.right", color: .green)
                } else {
                    StatusBadge(text: String(localized: "Stopped"), symbol: "stop.circle", color: .secondary)
                }
            } content: {
                VStack(alignment: .leading, spacing: 12) {
                    Text(String(localized: "Lets other devices measure against this Mac. The server only runs while you have started it here and stops when Netfang quits."))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 16) {
                        HStack {
                            Text(String(localized: "Port"))
                            TextField("", value: $model.port, format: .number.grouping(.never))
                                .frame(width: 80)
                                .textFieldStyle(.roundedBorder)
                        }
                        Picker(String(localized: "Network interface"), selection: $model.interfaceName) {
                            Text(String(localized: "All interfaces")).tag(String?.none)
                            ForEach(environment.network.activeInterfaces) { interface in
                                Text(interface.menuTitle).tag(Optional(interface.name))
                            }
                        }
                        .frame(maxWidth: 380)
                        Toggle(String(localized: "Announce via Bonjour"), isOn: $model.advertiseBonjour)
                            .help(String(localized: "Announces the server as _iperf3._tcp so other Netfang installations find it automatically."))
                        Spacer()
                        if model.isRunning || model.isStarting {
                            Button(role: .cancel) { model.stop() } label: {
                                Label(String(localized: "Stop server"), systemImage: "stop.fill")
                            }
                            .controlSize(.large)
                        } else {
                            Button { model.start() } label: {
                                Label(String(localized: "Start server"), systemImage: "play.fill")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                        }
                    }
                    .disabled(model.isStarting)
                    if let error = model.errorMessage {
                        MessageBanner(style: .error, title: String(localized: "Server error"), message: error)
                    }
                    Text(String(localized: "macOS may ask once whether Netfang may accept incoming connections (firewall)."))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }

            if let session = model.activeSession {
                Card(String(localized: "Active connection"), symbol: "arrow.left.arrow.right") {
                    LiveIndicator()
                } content: {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 10) {
                            MetricTile(title: String(localized: "Client"), value: session.remoteHost, symbol: "desktopcomputer")
                            MetricTile(title: String(localized: "Test"), value: "\(session.transport.title) · \(session.clientDirection.title)", symbol: session.clientDirection.symbolName,
                                       footnote: String(localized: "\(session.streams) stream(s)"))
                            let current = ThroughputText(session.currentBps, unit: settings.throughputUnit, preferBytes: settings.preferBytes)
                            MetricTile(title: String(localized: "Current"), value: current.value, unit: current.unit, symbol: "speedometer", tint: Theme.download)
                            MetricTile(title: String(localized: "Running for"), value: Formatters.clock(Date().timeIntervalSince(session.startedAt)), symbol: "timer")
                        }
                        if !session.points.isEmpty {
                            ThroughputChart(
                                points: session.points,
                                series: [.upload, .download].filter { s in session.points.contains { ($0.value(for: s) ?? 0) > 0 } },
                                unit: settings.throughputUnit,
                                preferBytes: settings.preferBytes,
                                options: ChartOptions(showAverage: false, highlightDips: false),
                                dipThresholdPercent: settings.dipThresholdPercent,
                                movingAverageWindow: settings.movingAverageWindow,
                                isLive: true
                            )
                            .frame(height: 200)
                        }
                    }
                }
            }

            Card(String(localized: "Connection information"), symbol: "info.circle") {
                EmptyView()
            } content: {
                VStack(alignment: .leading, spacing: 12) {
                    InfoRow(label: String(localized: "Computer name"), value: environment.network.computerName)
                    InfoRow(label: String(localized: "Bonjour name"), value: environment.network.localHostName, monospaced: true)
                    if model.reachableAddresses.isEmpty {
                        Text(String(localized: "No active network interface.")).foregroundStyle(.secondary)
                    }
                    ForEach(model.reachableAddresses, id: \.address) { entry in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Image(systemName: entry.interface.connectionType.symbolName)
                                Text("\(entry.interface.displayName) (\(entry.interface.name))").font(.callout.weight(.semibold))
                                Text(entry.address).font(.callout.monospaced()).textSelection(.enabled)
                            }
                            if IPv4.isValid(entry.address) {
                                ForEach(model.commands(for: entry.address), id: \.command) { item in
                                    HStack(alignment: .top) {
                                        Text(item.title)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .frame(width: 170, alignment: .leading)
                                        CopyableCommand(command: item.command)
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }

            Card(String(localized: "Incoming measurements"), symbol: "list.bullet.rectangle") {
                if !model.sessions.isEmpty || !model.log.isEmpty {
                    Button(String(localized: "Clear")) { model.clearLog() }
                        .buttonStyle(.link)
                }
            } content: {
                if model.sessions.isEmpty {
                    Text(String(localized: "No measurements received yet.")).foregroundStyle(.secondary)
                } else {
                    VStack(spacing: 6) {
                        ForEach(model.sessions) { session in
                            HStack {
                                Image(systemName: session.clientDirection.symbolName).foregroundStyle(.secondary).frame(width: 18)
                                Text(session.startedAt.formatted(date: .omitted, time: .standard)).monospacedDigit().foregroundStyle(.secondary)
                                Text(session.remoteHost).font(.callout.monospaced())
                                Text("\(session.transport.title) · \(session.clientDirection.title) · \(session.streams)×").foregroundStyle(.secondary)
                                Spacer()
                                if let up = session.receivedBps, up > 0 {
                                    Text("↑ \(Formatters.throughput(up, unit: settings.throughputUnit, preferBytes: settings.preferBytes))").foregroundStyle(Theme.upload)
                                }
                                if let down = session.sentBps, down > 0 {
                                    Text("↓ \(Formatters.throughput(down, unit: settings.throughputUnit, preferBytes: settings.preferBytes))").foregroundStyle(Theme.download)
                                }
                            }
                            .font(.callout.monospacedDigit())
                        }
                    }
                }
            }

            Card(String(localized: "Server log"), symbol: "doc.text") {
                if let executable = model.executable {
                    Text("iperf3 \(executable.version?.description ?? "?") · \(executable.source.title)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } content: {
                if model.log.isEmpty {
                    Text(String(localized: "Empty")).foregroundStyle(.tertiary)
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(model.log.prefix(100)) { entry in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Image(systemName: entry.level == .error ? "xmark.octagon" : (entry.level == .warning ? "exclamationmark.triangle" : "info.circle"))
                                    .foregroundStyle(entry.level == .error ? .red : (entry.level == .warning ? .orange : .secondary))
                                Text(entry.date.formatted(date: .omitted, time: .standard)).monospacedDigit().foregroundStyle(.secondary)
                                Text(entry.message).textSelection(.enabled)
                            }
                            .font(.caption)
                        }
                    }
                }
            }
        }
        .navigationTitle(String(localized: "iPerf3 Server"))
    }
}
