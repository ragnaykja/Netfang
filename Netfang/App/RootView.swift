import SwiftUI

struct RootView: View {
    @Environment(AppEnvironment.self) private var environment
    @State private var columnVisibility = NavigationSplitViewVisibility.all

    var body: some View {
        @Bindable var environment = environment
        NavigationSplitView(columnVisibility: $columnVisibility) {
            List(selection: $environment.selection) {
                ForEach(SidebarItem.Section.allCases) { section in
                    Section(section.title) {
                        ForEach(section.items) { item in
                            SidebarRow(item: item)
                                .tag(item)
                        }
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 300)
            .safeAreaInset(edge: .bottom) {
                SidebarStatusFooter()
            }
        } detail: {
            NavigationStack {
                detail(for: environment.selection ?? .dashboard)
            }
        }
        .task {
            environment.startNetworkObservation()
        }
    }

    @ViewBuilder
    private func detail(for item: SidebarItem) -> some View {
        switch item {
        case .dashboard: DashboardView()
        case .devices: DevicesView()
        case .speedTest: SpeedTestView()
        case .fileTransfer: FileTransferView()
        case .latency: LatencyView()
        case .monitoring: MonitoringView()
        case .history: HistoryView()
        case .server: ServerView()
        case .setupGuide: SetupGuideView()
        case .settings: SettingsView().navigationTitle(String(localized: "Settings"))
        }
    }
}

/// Sidebar row with live activity badges for running measurements.
private struct SidebarRow: View {
    var item: SidebarItem
    @Environment(AppEnvironment.self) private var environment

    var body: some View {
        HStack {
            Label(item.title, systemImage: item.symbolName)
            Spacer()
            if isActive {
                Image(systemName: "circle.fill")
                    .font(.system(size: 7))
                    .foregroundStyle(.green)
                    .symbolEffect(.pulse, options: .repeating)
                    .help(String(localized: "Running"))
            }
        }
    }

    private var isActive: Bool {
        switch item {
        case .speedTest: environment.speedTest.isBusy
        case .fileTransfer: environment.fileTransferModel.isRunning
        case .latency: environment.latencyMonitor.isRunning
        case .monitoring: environment.monitoring.isRunning
        case .server: environment.server.isRunning
        case .devices: environment.devices.isDiscovering
        default: false
        }
    }
}

/// Compact network status at the bottom of the sidebar.
private struct SidebarStatusFooter: View {
    @Environment(AppEnvironment.self) private var environment

    static let projectURL = URL(string: "https://github.com/ragnaykja/Netfang")!

    /// Version from the app bundle (e.g. "0.2"); empty when running without an Info.plist.
    static var versionText: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    }

    var body: some View {
        let primary = environment.network.primary
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: primary?.connectionType.symbolName ?? "network.slash")
                    .foregroundStyle(primary == nil ? Color.secondary : Color.green)
                VStack(alignment: .leading, spacing: 1) {
                    Text(primary.map { "\($0.displayName) (\($0.name))" } ?? String(localized: "No connection"))
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                    Text(primary?.preferredAddress ?? "–")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }

            Divider()

            HStack(spacing: 4) {
                Text(Self.versionText.isEmpty ? "Netfang" : "Netfang \(Self.versionText)")
                Text(verbatim: "·")
                Link("GitHub", destination: Self.projectURL)
                    .buttonStyle(.plain)
                    .help(Self.projectURL.absoluteString)
                Spacer(minLength: 0)
            }
            .font(.caption2)
            .foregroundStyle(.tertiary)
            .lineLimit(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}
