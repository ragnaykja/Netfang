import SwiftData
import SwiftUI

struct DevicesView: View {
    @Environment(AppEnvironment.self) private var environment
    @Query(sort: \NetworkDevice.name) private var devices: [NetworkDevice]
    @State private var selection = Set<UUID>()
    @State private var searchText = ""
    @State private var sortOrder = [KeyPathComparator(\NetworkDevice.name, comparator: .localizedStandard)]
    @State private var showInspector = true
    @State private var editorDevice: NetworkDevice?
    @State private var showAddSheet = false
    @State private var devicesToDelete: [NetworkDevice] = []

    private var model: DevicesViewModel { environment.devices }

    private var filtered: [NetworkDevice] {
        let base = searchText.isEmpty ? devices : devices.filter { device in
            [device.name, device.address, device.hostname ?? "", device.macAddress ?? "", device.vendor ?? "", device.deviceType.title]
                .contains { $0.localizedCaseInsensitiveContains(searchText) }
        }
        return base.sorted(using: sortOrder)
    }

    private var selectedDevice: NetworkDevice? {
        guard selection.count == 1, let id = selection.first else { return nil }
        return devices.first { $0.id == id }
    }

    var body: some View {
        VStack(spacing: 0) {
            if model.isDiscovering {
                discoveryBar
            }
            if devices.isEmpty && !model.isDiscovering {
                ContentUnavailableView {
                    Label(String(localized: "No devices yet"), systemImage: "network")
                } description: {
                    Text(String(localized: "Search the local network automatically or add a device by IP address or host name."))
                } actions: {
                    HStack {
                        Button(String(localized: "Search network")) { model.discover() }
                            .buttonStyle(.borderedProminent)
                        Button(String(localized: "Add manually")) { showAddSheet = true }
                    }
                }
            } else {
                table
            }
        }
        .navigationTitle(String(localized: "Network Devices"))
        .navigationSubtitle(String(localized: "\(devices.count) devices"))
        .searchable(text: $searchText, placement: .toolbar, prompt: String(localized: "Name, IP, MAC, vendor"))
        .toolbar {
            ToolbarItemGroup {
                Button {
                    model.isDiscovering ? model.cancelDiscovery() : model.discover()
                } label: {
                    Label(model.isDiscovering ? String(localized: "Stop search") : String(localized: "Search network"),
                          systemImage: model.isDiscovering ? "stop.circle" : "antenna.radiowaves.left.and.right")
                }
                .help(String(localized: "Discover devices via Bonjour/mDNS, the ARP table and optionally a subnet scan"))
                Button { model.checkAll() } label: {
                    Label(String(localized: "Check all"), systemImage: "checkmark.arrow.trianglehead.counterclockwise")
                }
                .help(String(localized: "Check reachability and iPerf3 server of all devices"))
                Button { showAddSheet = true } label: {
                    Label(String(localized: "Add device"), systemImage: "plus")
                }
                Button { showInspector.toggle() } label: {
                    Label(String(localized: "Details"), systemImage: "sidebar.trailing")
                }
            }
        }
        .inspector(isPresented: $showInspector) {
            Group {
                if let device = selectedDevice {
                    DeviceDetailView(device: device, onEdit: { editorDevice = device })
                } else {
                    ContentUnavailableView(String(localized: "No device selected"), systemImage: "sidebar.trailing",
                                           description: Text(String(localized: "Select a device to see details.")))
                }
            }
            .inspectorColumnWidth(min: 280, ideal: 330, max: 420)
        }
        .sheet(isPresented: $showAddSheet) {
            DeviceEditorView(device: nil)
        }
        .sheet(item: $editorDevice) { device in
            DeviceEditorView(device: device)
        }
        .confirmationDialog(
            String(localized: "Delete \(devicesToDelete.count) device(s)?"),
            isPresented: Binding(get: { !devicesToDelete.isEmpty }, set: { if !$0 { devicesToDelete = [] } })
        ) {
            Button(String(localized: "Delete"), role: .destructive) {
                model.delete(devicesToDelete)
                selection.subtract(devicesToDelete.map(\.id))
                devicesToDelete = []
            }
        } message: {
            Text(String(localized: "Saved measurements are kept."))
        }
    }

    private var discoveryBar: some View {
        HStack(spacing: 10) {
            if let progress = model.discoveryProgress {
                ProgressView(value: progress).frame(width: 160)
            } else {
                ProgressView().controlSize(.small)
            }
            Text(model.discoveryPhase ?? String(localized: "Searching …"))
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer()
            Button(String(localized: "Stop")) { model.cancelDiscovery() }
                .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private var table: some View {
        Table(filtered, selection: $selection, sortOrder: $sortOrder) {
            TableColumn(String(localized: "Name"), value: \.name, comparator: .localizedStandard) { device in
                HStack(spacing: 8) {
                    DeviceIcon(symbol: device.symbolName, size: 22)
                    Text(device.name).lineLimit(1)
                    if device.isFavorite {
                        Image(systemName: "star.fill").foregroundStyle(.yellow).imageScale(.small)
                    }
                }
            }
            .width(min: 160, ideal: 210)
            TableColumn(String(localized: "IP address"), value: \.address) { device in
                Text(device.address).font(.callout.monospaced())
            }
            .width(min: 100, ideal: 130)
            TableColumn(String(localized: "Host name")) { device in
                Text(device.hostname ?? "–").foregroundStyle(device.hostname == nil ? .tertiary : .primary).lineLimit(1)
            }
            .width(min: 100, ideal: 160)
            TableColumn(String(localized: "MAC address")) { device in
                Text(device.macAddress ?? "–").font(.callout.monospaced()).foregroundStyle(device.macAddress == nil ? .tertiary : .primary)
            }
            .width(min: 120, ideal: 140)
            TableColumn(String(localized: "Vendor")) { device in
                Text(device.vendor ?? "–").foregroundStyle(device.vendor == nil ? .tertiary : .primary).lineLimit(1)
            }
            .width(min: 80, ideal: 120)
            TableColumn(String(localized: "Type"), value: \.deviceTypeRaw) { device in
                Text(device.deviceType.title)
            }
            .width(min: 70, ideal: 100)
            TableColumn(String(localized: "Reachable")) { device in
                reachability(device)
            }
            .width(min: 80, ideal: 100)
            TableColumn(String(localized: "iPerf3")) { device in
                HStack(spacing: 4) {
                    if model.checkingDeviceIDs.contains(device.id) {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: device.iperfStatus.symbolName).foregroundStyle(device.iperfStatus.color)
                    }
                    Text(device.iperfStatus == .ready ? String(localized: "Ready") : device.iperfStatus.title)
                        .lineLimit(1)
                }
                .help(device.iperfStatus.title)
            }
            .width(min: 90, ideal: 130)
            TableColumn(String(localized: "Last measurement")) { device in
                if let date = device.lastMeasurementAt {
                    Text(date, format: .relative(presentation: .named)).foregroundStyle(.secondary)
                } else {
                    Text("–").foregroundStyle(.tertiary)
                }
            }
            .width(min: 90, ideal: 120)
        }
        .contextMenu(forSelectionType: UUID.self) { ids in
            contextMenu(for: devices.filter { ids.contains($0.id) })
        } primaryAction: { ids in
            if let id = ids.first { environment.navigate(to: .speedTest, device: id) }
        }
    }

    @ViewBuilder
    private func reachability(_ device: NetworkDevice) -> some View {
        switch device.isReachable {
        case .some(true):
            Label(device.lastLatencyMs.map(Formatters.milliseconds) ?? String(localized: "Yes"), systemImage: "circle.fill")
                .foregroundStyle(.green)
                .labelStyle(ReachabilityLabelStyle())
        case .some(false):
            Label(String(localized: "No"), systemImage: "circle.fill")
                .foregroundStyle(.red)
                .labelStyle(ReachabilityLabelStyle())
        case .none:
            Text(String(localized: "Unknown")).foregroundStyle(.tertiary)
        }
    }

    @ViewBuilder
    private func contextMenu(for selected: [NetworkDevice]) -> some View {
        if selected.count == 1, let device = selected.first {
            Button(String(localized: "Start speed test")) { environment.navigate(to: .speedTest, device: device.id) }
            Button(String(localized: "Measure latency")) { environment.navigate(to: .latency, device: device.id) }
            Button(String(localized: "Long-term monitoring")) { environment.navigate(to: .monitoring, device: device.id) }
            Divider()
            Button(String(localized: "Edit …")) { editorDevice = device }
            Button(device.isFavorite ? String(localized: "Remove from favorites") : String(localized: "Add to favorites")) {
                device.isFavorite.toggle()
                environment.store.save()
            }
        }
        if !selected.isEmpty {
            Button(String(localized: "Check status")) { selected.forEach(model.check) }
            Divider()
            Button(String(localized: "Delete …"), role: .destructive) { devicesToDelete = selected }
        }
    }
}

private struct ReachabilityLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            configuration.icon.font(.system(size: 7))
            configuration.title.foregroundStyle(.primary)
        }
    }
}

// MARK: - Detail

struct DeviceDetailView: View {
    @Bindable var device: NetworkDevice
    var onEdit: () -> Void
    @Environment(AppEnvironment.self) private var environment

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 12) {
                    DeviceIcon(symbol: device.symbolName, size: 44)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(device.name).font(.title3.weight(.semibold))
                        Text(device.deviceType.title).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button { onEdit() } label: { Image(systemName: "pencil") }
                        .buttonStyle(.borderless)
                        .help(String(localized: "Edit"))
                }
                if !device.userDescription.isEmpty {
                    Text(device.userDescription).foregroundStyle(.secondary)
                }

                HStack {
                    Button {
                        environment.navigate(to: .speedTest, device: device.id)
                    } label: {
                        Label(String(localized: "Speed test"), systemImage: "speedometer")
                    }
                    .buttonStyle(.borderedProminent)
                    Button {
                        environment.devices.check(device)
                    } label: {
                        Label(String(localized: "Check"), systemImage: "arrow.clockwise")
                    }
                    .disabled(environment.devices.checkingDeviceIDs.contains(device.id))
                }

                GroupBox(String(localized: "Network")) {
                    VStack(spacing: 6) {
                        InfoRow(label: String(localized: "Host name"), value: device.hostname)
                        InfoRow(label: String(localized: "IP address"), value: device.address, monospaced: true)
                        InfoRow(label: String(localized: "MAC address"), value: device.macAddress, monospaced: true)
                        InfoRow(label: String(localized: "Vendor"), value: device.vendor)
                        InfoRow(label: String(localized: "Model"), value: device.bonjourModel)
                    }
                    .padding(4)
                }

                GroupBox(String(localized: "Status")) {
                    VStack(spacing: 6) {
                        InfoRow(label: String(localized: "Reachable"), value: device.isReachable.map { $0 ? String(localized: "Yes") : String(localized: "No") })
                        InfoRow(label: String(localized: "Latency"), value: device.lastLatencyMs.map(Formatters.milliseconds))
                        InfoRow(label: String(localized: "iPerf3 server"), value: "\(device.iperfStatus.title) (Port \(device.iperfPort))")
                        InfoRow(label: String(localized: "Last checked"), value: device.lastReachabilityCheck?.formatted(date: .abbreviated, time: .shortened))
                        InfoRow(label: String(localized: "Last seen"), value: device.lastSeen?.formatted(date: .abbreviated, time: .shortened))
                    }
                    .padding(4)
                }

                GroupBox(String(localized: "Measurements")) {
                    VStack(alignment: .leading, spacing: 6) {
                        InfoRow(label: String(localized: "Supported methods"), value: device.supportedMethods.isEmpty ? nil : device.supportedMethods.joined(separator: ", "),
                                unavailableText: String(localized: "Check the device first"))
                        InfoRow(label: String(localized: "Last measurement"), value: device.lastMeasurementAt?.formatted(date: .abbreviated, time: .shortened))
                        InfoRow(label: String(localized: "Result"), value: device.lastMeasurementSummary)
                    }
                    .padding(4)
                }

                if device.iperfStatus == .portClosed || device.iperfStatus == .notIperf {
                    MessageBanner(style: .info, title: String(localized: "No iPerf3 server found"),
                                  message: String(localized: "To measure the speed to this device, iperf3 must run there in server mode."),
                                  actionTitle: String(localized: "Instructions")) {
                        environment.setupGuideHost = device.address
                        environment.selection = .setupGuide
                    }
                }

                GroupBox(String(localized: "Discovery")) {
                    VStack(alignment: .leading, spacing: 6) {
                        InfoRow(label: String(localized: "Sources"), value: device.discoverySources.map(\.title).joined(separator: ", "))
                        if !device.bonjourServices.isEmpty {
                            Text(String(localized: "Services")).foregroundStyle(.secondary).font(.callout)
                            FlowTags(tags: device.bonjourServices.sorted())
                        }
                        InfoRow(label: String(localized: "Added"), value: device.createdAt.formatted(date: .abbreviated, time: .shortened))
                    }
                    .padding(4)
                }
            }
            .padding(16)
        }
    }
}

/// Simple wrapping list of tags.
struct FlowTags: View {
    var tags: [String]

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 90), spacing: 6, alignment: .leading)], alignment: .leading, spacing: 6) {
            ForEach(tags, id: \.self) { tag in
                Text(Self.title(for: tag))
                    .font(.caption)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(.quaternary))
                    .help(tag)
            }
        }
    }

    static func title(for service: String) -> String {
        let names: [String: String] = [
            "_iperf3._tcp": "iPerf3", "tcp/5201": "iPerf3 (5201)", "_smb._tcp": "SMB", "tcp/445": "SMB (445)",
            "_ssh._tcp": "SSH", "tcp/22": "SSH (22)", "_sftp-ssh._tcp": "SFTP", "_afpovertcp._tcp": "AFP",
            "_nfs._tcp": "NFS", "_adisk._tcp": "Time Machine", "_device-info._tcp": "Device info",
            "_workstation._tcp": "Workstation", "_http._tcp": "HTTP", "tcp/80": "HTTP (80)", "_https._tcp": "HTTPS",
            "_rfb._tcp": "VNC", "_airplay._tcp": "AirPlay", "_raop._tcp": "AirPlay Audio", "_companion-link._tcp": "Companion",
            "_ipp._tcp": "IPP", "_printer._tcp": "LPD", "_googlecast._tcp": "Chromecast", "_hap._tcp": "HomeKit",
            "_sonos._tcp": "Sonos", "_qdiscover._tcp": "QNAP", "tcp/3389": "RDP (3389)",
        ]
        return names[service] ?? service
    }
}
