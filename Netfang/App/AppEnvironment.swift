import Foundation
import Observation
import SwiftData

/// Sidebar navigation targets.
enum SidebarItem: String, Hashable, CaseIterable, Identifiable {
    case dashboard
    case devices
    case speedTest
    case fileTransfer
    case latency
    case monitoring
    case history
    case server
    case setupGuide
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .dashboard: String(localized: "Dashboard")
        case .devices: String(localized: "Network Devices")
        case .speedTest: String(localized: "Speed Test")
        case .fileTransfer: String(localized: "File Transfer (SMB)")
        case .latency: String(localized: "Latency")
        case .monitoring: String(localized: "Long-term Monitoring")
        case .history: String(localized: "Results")
        case .server: String(localized: "iPerf3 Server")
        case .setupGuide: String(localized: "Setup Assistant")
        case .settings: String(localized: "Settings")
        }
    }

    var symbolName: String {
        switch self {
        case .dashboard: "gauge.with.dots.needle.67percent"
        case .devices: "network"
        case .speedTest: "speedometer"
        case .fileTransfer: "externaldrive.connected.to.line.below"
        case .latency: "waveform.path.ecg"
        case .monitoring: "chart.xyaxis.line"
        case .history: "list.bullet.rectangle"
        case .server: "server.rack"
        case .setupGuide: "wand.and.stars"
        case .settings: "gearshape"
        }
    }

    enum Section: String, CaseIterable, Identifiable {
        case overview, measure, analyze, tools

        var id: String { rawValue }

        var title: String {
            switch self {
            case .overview: String(localized: "Overview")
            case .measure: String(localized: "Measure")
            case .analyze: String(localized: "Analyze")
            case .tools: String(localized: "Tools")
            }
        }

        var items: [SidebarItem] {
            switch self {
            case .overview: [.dashboard, .devices]
            case .measure: [.speedTest, .fileTransfer, .latency, .monitoring]
            case .analyze: [.history]
            case .tools: [.server, .setupGuide, .settings]
            }
        }
    }
}

/// Dependency container. Services are referenced through protocols so they can be replaced in
/// tests; long-running feature view models live here so measurements continue while the user
/// navigates.
@MainActor
@Observable
final class AppEnvironment {
    let settings: AppSettings
    let store: MeasurementStore
    let iperfClient: IPerfClientServicing
    let iperfProbe: IPerfServerProbing
    let iperfServer: IPerfServerServicing
    let latency: LatencyProbing
    let fileTransfer: FileTransferServicing
    let networkInfo: NetworkInfoProviding
    let discovery: DeviceDiscovering
    let sshThroughput: SSHThroughputTesting
    let httpThroughput: HTTPThroughputTesting
    let methodDetector: ThroughputMethodDetecting

    private(set) var network: NetworkSnapshot = .empty
    var selection: SidebarItem? = .dashboard
    /// Device pre-selected when navigating to a measurement from elsewhere.
    var pendingTargetDeviceID: UUID?
    var setupGuideHost: String?

    @ObservationIgnored private var networkTask: Task<Void, Never>?

    @ObservationIgnored lazy var speedTest = SpeedTestViewModel(environment: self)
    @ObservationIgnored lazy var latencyMonitor = LatencyViewModel(environment: self)
    @ObservationIgnored lazy var monitoring = MonitoringViewModel(environment: self)
    @ObservationIgnored lazy var fileTransferModel = FileTransferViewModel(environment: self)
    @ObservationIgnored lazy var server = ServerViewModel(environment: self)
    @ObservationIgnored lazy var devices = DevicesViewModel(environment: self)

    init(
        modelContext: ModelContext,
        settings: AppSettings = AppSettings(),
        iperfClient: IPerfClientServicing = IPerfClientService(),
        iperfProbe: IPerfServerProbing = IPerfProbe(),
        iperfServer: IPerfServerServicing = IPerfServerService(),
        latency: LatencyProbing = LatencyService(),
        fileTransfer: FileTransferServicing = FileTransferService(),
        networkInfo: NetworkInfoProviding = SystemNetworkInfoProvider(),
        discovery: DeviceDiscovering? = nil,
        sshThroughput: SSHThroughputTesting = SSHThroughputService(),
        httpThroughput: HTTPThroughputTesting = HTTPThroughputService(),
        methodDetector: ThroughputMethodDetecting? = nil
    ) {
        self.settings = settings
        self.store = MeasurementStore(context: modelContext)
        self.iperfClient = iperfClient
        self.iperfProbe = iperfProbe
        self.iperfServer = iperfServer
        self.latency = latency
        self.fileTransfer = fileTransfer
        self.networkInfo = networkInfo
        self.discovery = discovery ?? DiscoveryService(latency: latency)
        self.sshThroughput = sshThroughput
        self.httpThroughput = httpThroughput
        self.methodDetector = methodDetector ?? ThroughputMethodDetector(probe: iperfProbe)
    }

    /// Starts observing network changes (NWPathMonitor) and keeps `network` current.
    func startNetworkObservation() {
        guard networkTask == nil else { return }
        networkTask = Task { [weak self] in
            guard let provider = self?.networkInfo else { return }
            await self?.refreshNetwork()
            for await _ in provider.changes() {
                // Coalesce bursts of path updates.
                try? await Task.sleep(for: .milliseconds(400))
                await self?.refreshNetwork()
            }
        }
    }

    func refreshNetwork() async {
        network = await networkInfo.snapshot()
    }

    /// Context of the local side for storing with a measurement.
    func measurementContext(interfaceName: String?) -> MeasurementContext {
        network.context(forInterface: interfaceName)
    }

    func navigate(to item: SidebarItem, device: UUID? = nil) {
        pendingTargetDeviceID = device
        selection = item
    }

    /// Stops everything that runs in the background (used when quitting).
    func shutdown() {
        speedTest.cancel()
        latencyMonitor.stop()
        monitoring.stop()
        fileTransferModel.cancel()
        server.stop()
        networkTask?.cancel()
        ProcessRegistry.shared.terminateAll()
    }
}
