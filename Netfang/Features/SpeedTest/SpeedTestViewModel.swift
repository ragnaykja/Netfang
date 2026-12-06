import Foundation
import Observation

/// Target of a measurement: a stored device or an ad-hoc address.
struct MeasurementTarget: Hashable, Sendable {
    var deviceID: UUID?
    var name: String
    var host: String
    var port: Int
}

enum RunState: Equatable {
    case idle
    case checking
    case running
    case finished
    case cancelled
    case failed(String)

    var isBusy: Bool { self == .checking || self == .running }
}

@MainActor
@Observable
final class SpeedTestViewModel {
    // MARK: Configuration
    var selectedDeviceID: UUID?
    var adHocHost = ""
    var profile: TestProfile
    var customDuration = 20
    var configuration: SpeedTestConfiguration
    /// BSD name of the interface to bind to; `nil` = automatic routing.
    var interfaceName: String?

    // MARK: Run state
    private(set) var state: RunState = .idle
    private(set) var points: [ThroughputPoint] = []
    private(set) var displayedPoints: [ThroughputPoint] = []
    private(set) var latencyPoints: [LatencyPoint] = []
    private(set) var idleLatency: LatencyStatistics?
    private(set) var startInfo: IPerfStartInfo?
    private(set) var summary: IPerfSummary?
    private(set) var diagnostics: [String] = []
    private(set) var elapsed: TimeInterval = 0
    private(set) var activeConfiguration: SpeedTestConfiguration?
    private(set) var activeTarget: MeasurementTarget?
    private(set) var probeStatus: IPerfServerStatus?
    private(set) var savedRecordID: UUID?
    private(set) var executable: IPerfExecutable?
    var showSetupHelp = false
    var chartOptions = ChartOptions() {
        didSet {
            if !chartOptions.paused { displayedPoints = points }
        }
    }

    @ObservationIgnored private weak var environment: AppEnvironment?
    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private var latencyTask: Task<Void, Never>?
    @ObservationIgnored private var clockTask: Task<Void, Never>?
    @ObservationIgnored private var runStart = Date()

    init(environment: AppEnvironment) {
        self.environment = environment
        let settings = environment.settings
        profile = settings.defaultProfile
        configuration = SpeedTestConfiguration(host: "", port: settings.defaultPort, duration: settings.defaultProfile.duration ?? 20)
        configuration.omitSeconds = settings.omitSeconds
    }

    var isBusy: Bool { state.isBusy }

    var effectiveDuration: Int { profile.duration ?? customDuration }

    // MARK: Derived metrics

    var uploadStats: ThroughputStatistics {
        ThroughputStatistics.compute(points, series: .upload, nominalInterval: activeConfiguration?.reportInterval)
    }

    var downloadStats: ThroughputStatistics {
        ThroughputStatistics.compute(points, series: .download, nominalInterval: activeConfiguration?.reportInterval)
    }

    var latencyStats: LatencyStatistics { LatencyStatistics.compute(latencyPoints) }

    var visibleSeries: [ThroughputSeries] {
        let direction = activeConfiguration?.direction ?? configuration.direction
        var series: [ThroughputSeries] = []
        if direction.includesUpload { series.append(.upload) }
        if direction.includesDownload { series.append(.download) }
        return series
    }

    /// Final average per direction: the receiver-side value reported by iperf3 when the test
    /// finished, otherwise the time-weighted mean of the intervals so far.
    var finalUploadBps: Double? { summary?.sending?.bitsPerSecond ?? uploadStats.average }
    var finalDownloadBps: Double? { summary?.receiving?.bitsPerSecond ?? downloadStats.average }

    var totalRetransmits: Int? {
        if let value = summary?.sending?.retransmits { return value }
        let values = points.compactMap(\.retransmits)
        return values.isEmpty ? nil : values.reduce(0, +)
    }

    var udpJitterMs: Double? {
        guard (activeConfiguration ?? configuration).transport == .udp else { return nil }
        if let summary { return summary.receiving?.jitterMs ?? summary.sending?.jitterMs }
        return points.last(where: { $0.jitterMs != nil })?.jitterMs
    }

    var udpLossPercent: Double? {
        guard (activeConfiguration ?? configuration).transport == .udp else { return nil }
        if let summary { return summary.receiving?.lostPercent ?? summary.sending?.lostPercent }
        let values = points.compactMap(\.lostPercent)
        return values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
    }

    var commandPreview: String {
        var config = configuration
        config.host = currentTarget(devices: environment?.store.devices() ?? [])?.host ?? "<host>"
        config.duration = effectiveDuration
        return IPerfArguments.commandLine(config)
    }

    // MARK: Actions

    func currentTarget(devices: [NetworkDevice]) -> MeasurementTarget? {
        if let id = selectedDeviceID, let device = devices.first(where: { $0.id == id }) {
            return MeasurementTarget(deviceID: device.id, name: device.name, host: device.address, port: device.iperfPort)
        }
        let host = adHocHost.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty else { return nil }
        return MeasurementTarget(deviceID: nil, name: host, host: host, port: configuration.port)
    }

    func applyPendingSelection() {
        guard let environment, let id = environment.pendingTargetDeviceID else { return }
        selectedDeviceID = id
        environment.pendingTargetDeviceID = nil
    }

    func start() {
        guard !isBusy, let environment else { return }
        guard let target = currentTarget(devices: environment.store.devices()) else {
            state = .failed(String(localized: "Please choose a target device or enter an address."))
            return
        }
        var config = configuration
        config.host = target.host
        config.port = target.port
        config.duration = effectiveDuration
        config.interfaceName = interfaceName
        config.bindAddress = interfaceName.flatMap { environment.network.interface(named: $0)?.preferredAddress }
        if config.ipVersion == .ipv6, let interface = interfaceName.flatMap({ environment.network.interface(named: $0) }) {
            config.bindAddress = interface.primaryIPv6
        }
        let problems = config.validationErrors()
        guard problems.isEmpty else {
            state = .failed(problems.joined(separator: "\n"))
            return
        }

        resetRun()
        activeConfiguration = config
        activeTarget = target
        runTask = Task { [weak self] in
            await self?.run(config: config, target: target)
        }
    }

    func cancel() {
        runTask?.cancel()
        latencyTask?.cancel()
    }

    /// Saves a cancelled (partial) result manually.
    func savePartialResult() {
        guard savedRecordID == nil, !points.isEmpty, let config = activeConfiguration, let target = activeTarget else { return }
        persist(config: config, target: target, status: .cancelled, errors: [])
    }

    // MARK: Run

    private func resetRun() {
        points = []
        displayedPoints = []
        latencyPoints = []
        idleLatency = nil
        startInfo = nil
        summary = nil
        diagnostics = []
        elapsed = 0
        probeStatus = nil
        savedRecordID = nil
        showSetupHelp = false
        chartOptions.paused = false
    }

    private func run(config: SpeedTestConfiguration, target: MeasurementTarget) async {
        guard let environment else { return }
        state = .checking

        do {
            executable = try await environment.iperfClient.locateExecutable()
        } catch {
            state = .failed(error.localizedDescription)
            return
        }

        // 1. Is an iperf3 server reachable on the target?
        let status = await environment.iperfProbe.probe(host: config.host, port: config.port, timeout: .seconds(4))
        probeStatus = status
        updateDevice(target.deviceID) { $0.iperfStatus = status; $0.lastIperfCheck = .now }
        guard !Task.isCancelled else { state = .cancelled; return }
        guard status == .ready else {
            state = .failed(Self.message(for: status, host: config.host, port: config.port))
            showSetupHelp = status == .portClosed || status == .notIperf || status == .unreachable
            return
        }

        // 2. Idle latency before the load starts.
        let measureLatency = environment.settings.measureLatencyDuringTests
        let pingMethod = environment.settings.pingMethod
        if measureLatency {
            var samples: [LatencyPoint] = []
            for index in 0..<3 {
                let result = await environment.latency.measure(host: config.host, method: pingMethod, port: config.port, timeout: .seconds(1))
                samples.append(LatencyPoint(t: Double(index), date: .now, rttMs: result.rttMs))
            }
            idleLatency = LatencyStatistics.compute(samples)
        } else {
            // Give the server a moment to reset after the probe.
            try? await Task.sleep(for: .milliseconds(300))
        }
        guard !Task.isCancelled else { state = .cancelled; return }

        // 3. Run iperf3 with live JSON output.
        state = .running
        runStart = .now
        startClock()
        if measureLatency {
            startLatencyMonitor(host: config.host, method: pingMethod, port: config.port)
        }

        var errors: [String] = []
        var attempt = 0
        while true {
            attempt += 1
            do {
                for try await event in environment.iperfClient.run(config) {
                    handle(event)
                }
                state = .finished
                break
            } catch is CancellationError {
                state = .cancelled
                break
            } catch IPerfError.serverBusy where attempt == 1 && points.isEmpty {
                // The server may still be resetting after the reachability probe.
                try? await Task.sleep(for: .seconds(1.5))
                if Task.isCancelled { state = .cancelled; break }
                continue
            } catch {
                if Task.isCancelled {
                    state = .cancelled
                } else {
                    state = .failed(error.localizedDescription)
                    errors.append(error.localizedDescription)
                }
                break
            }
        }

        latencyTask?.cancel()
        clockTask?.cancel()
        if !chartOptions.paused { displayedPoints = points }

        switch state {
        case .finished:
            updateDevice(target.deviceID) { $0.lastSeen = .now; $0.isReachable = true }
            if environment.settings.autoSaveResults {
                persist(config: config, target: target, status: .completed, errors: errors)
            }
        case .failed where !points.isEmpty:
            persist(config: config, target: target, status: .failed, errors: errors)
        default:
            break
        }
    }

    private func handle(_ event: IPerfEvent) {
        switch event {
        case .started(let info):
            startInfo = info
        case .interval(let interval):
            let point = interval.clientPoint()
            points.append(point)
            elapsed = max(elapsed, point.t)
            if !chartOptions.paused { displayedPoints = points }
        case .finished(let summary):
            if !summary.isEmpty { self.summary = summary }
        case .error(let message):
            diagnostics.append(message)
        case .diagnostic(let text):
            if diagnostics.count < 50 { diagnostics.append(text) }
        }
    }

    private func startClock() {
        clockTask?.cancel()
        clockTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, self.state == .running else { return }
                self.elapsed = max(self.elapsed, Date().timeIntervalSince(self.runStart))
            }
        }
    }

    private func startLatencyMonitor(host: String, method: PingMethod, port: Int) {
        guard let environment else { return }
        latencyTask?.cancel()
        let stream = environment.latency.monitor(host: host, method: method, port: port, interval: .milliseconds(500), timeout: .seconds(1))
        latencyTask = Task { [weak self] in
            for await point in stream {
                guard let self, !Task.isCancelled else { break }
                self.latencyPoints.append(point)
            }
        }
    }

    private func updateDevice(_ id: UUID?, _ change: (NetworkDevice) -> Void) {
        guard let environment, let device = environment.store.device(id: id) else { return }
        change(device)
        environment.store.save()
    }

    private func persist(config: SpeedTestConfiguration, target: MeasurementTarget, status: MeasurementStatus, errors: [String]) {
        guard let environment else { return }
        let record = MeasurementRecord(kind: .iperf, title: "\(target.name) · \(config.summary)", targetName: target.name, targetAddress: target.host)
        record.date = runStart
        record.targetDeviceID = target.deviceID
        record.apply(context: environment.measurementContext(interfaceName: config.interfaceName))
        record.methodDescription = config.summary
        record.parametersJSON = config.jsonString
        record.status = status
        record.duration = points.last?.t ?? elapsed

        record.avgUploadBps = config.direction.includesUpload ? finalUploadBps : nil
        record.avgDownloadBps = config.direction.includesDownload ? finalDownloadBps : nil
        let primary = config.direction.includesDownload ? downloadStats : uploadStats
        record.avgBps = config.direction.includesDownload ? record.avgDownloadBps : record.avgUploadBps
        record.maxBps = primary.maximum
        record.minBps = primary.minimum

        let latency = latencyStats
        record.latencyAvgMs = latency.average
        record.latencyMinMs = latency.minimum
        record.latencyMaxMs = latency.maximum
        if config.transport == .udp {
            record.jitterMs = udpJitterMs
            record.packetLossPercent = udpLossPercent
        } else {
            record.jitterMs = latency.jitter
            record.packetLossPercent = latency.sent > 0 ? latency.lossPercent : nil
            record.retransmits = totalRetransmits
        }
        record.samples = points
        record.latencySamples = latencyPoints
        record.errorMessages = errors + diagnostics.filter { $0.lowercased().contains("error") || $0.lowercased().contains("warning") }
        if let idle = idleLatency?.average {
            record.notes = String(localized: "Idle latency before the test: \(Formatters.milliseconds(idle))")
        }

        environment.store.insert(record)
        savedRecordID = record.id
        let headline = Formatters.throughput(record.avgBps)
        environment.store.noteMeasurement(deviceID: target.deviceID, summary: "\(headline) · \(config.direction.title)")
    }

    static func message(for status: IPerfServerStatus, host: String, port: Int) -> String {
        switch status {
        case .portClosed:
            String(localized: "No iPerf3 server is running on \(host):\(String(port)). Start iperf3 in server mode on the target device (iperf3 -s) – the setup assistant shows how.")
        case .unreachable:
            String(localized: "\(host) could not be reached. Check the address, the network connection and whether a firewall blocks port \(String(port)).")
        case .notIperf:
            String(localized: "Port \(String(port)) on \(host) is used by another service that does not speak the iPerf3 protocol.")
        case .busy:
            String(localized: "The iPerf3 server on \(host) is currently running another test. Please wait a moment and try again.")
        case .unknown, .ready:
            String(localized: "The iPerf3 server could not be checked.")
        }
    }
}
