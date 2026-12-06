import Foundation
import Observation

/// Continuous latency and reachability monitoring (passive – only small probe packets, no load).
@MainActor
@Observable
final class LatencyViewModel {
    var selectedDeviceID: UUID?
    var adHocHost = ""
    /// Method, interval and port take effect immediately – also while a measurement is running.
    var method: PingMethod { didSet { if method != oldValue { probeSettingsChanged() } } }
    var interval: Double = 1.0 { didSet { if interval != oldValue { probeSettingsChanged() } } }
    var tcpPort = 443 { didSet { if tcpPort != oldValue { probeSettingsChanged() } } }
    var thresholdMs: Double = 50

    private(set) var isRunning = false
    private(set) var points: [LatencyPoint] = []
    private(set) var accumulator = LatencyAccumulator()
    private(set) var target: MeasurementTarget?
    private(set) var startDate: Date?
    private(set) var events: [MonitoringEvent] = []
    private(set) var savedRecordID: UUID?
    private(set) var errorMessage: String?

    @ObservationIgnored private weak var environment: AppEnvironment?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var activeMethod: PingMethod = .icmp
    @ObservationIgnored private var restartTask: Task<Void, Never>?
    @ObservationIgnored private var settingsChangedDuringRun = false

    init(environment: AppEnvironment) {
        self.environment = environment
        method = environment.settings.pingMethod
    }

    var statistics: LatencyStatistics { accumulator.statistics }

    var isReachable: Bool? {
        guard !points.isEmpty else { return nil }
        return !accumulator.isInOutage && points.suffix(accumulator.outageThreshold).contains { $0.rttMs != nil }
    }

    var duration: TimeInterval { points.last?.t ?? 0 }

    func applyPendingSelection() {
        guard let environment, let id = environment.pendingTargetDeviceID else { return }
        selectedDeviceID = id
        environment.pendingTargetDeviceID = nil
    }

    func start(devices: [NetworkDevice]) {
        guard !isRunning, environment != nil else { return }
        let target: MeasurementTarget
        if let id = selectedDeviceID, let device = devices.first(where: { $0.id == id }) {
            target = MeasurementTarget(deviceID: id, name: device.name, host: device.address, port: tcpPort)
        } else {
            let host = adHocHost.trimmingCharacters(in: .whitespaces)
            guard !host.isEmpty else {
                errorMessage = String(localized: "Please choose a target device or enter an address.")
                return
            }
            target = MeasurementTarget(deviceID: nil, name: host, host: host, port: tcpPort)
        }
        errorMessage = nil
        points = []
        events = []
        accumulator = LatencyAccumulator()
        savedRecordID = nil
        self.target = target
        startDate = .now
        activeMethod = method
        settingsChangedDuringRun = false
        isRunning = true
        events.append(MonitoringEvent(t: 0, date: .now, kind: .started, message: String(localized: "Monitoring of \(target.name) started (\(method.title))")))
        startProbing()
    }

    /// (Re)starts the probe stream with the current settings. Collected data is kept.
    private func startProbing() {
        guard let environment, let target else { return }
        task?.cancel()
        activeMethod = method
        let stream = environment.latency.monitor(
            host: target.host, method: method, port: tcpPort,
            interval: .milliseconds(Int(interval * 1000)), timeout: .seconds(max(1, interval))
        )
        task = Task { [weak self] in
            for await point in stream {
                guard let self, !Task.isCancelled else { break }
                self.add(point)
            }
        }
    }

    /// Applies changed settings to a running measurement. Coalesces quick successive edits
    /// (e.g. typing a port number) so the probe is restarted only once.
    private func probeSettingsChanged() {
        guard isRunning else { return }
        restartTask?.cancel()
        restartTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, !Task.isCancelled, self.isRunning else { return }
            self.settingsChangedDuringRun = true
            let description = self.method == .tcp
                ? "\(self.method.title) (Port \(self.tcpPort)) · \(Formatters.number(self.interval)) s"
                : "\(self.method.title) · \(Formatters.number(self.interval)) s"
            self.events.append(MonitoringEvent(t: self.elapsed, date: .now, kind: .settingsChanged, message: description))
            self.startProbing()
        }
    }

    /// Seconds since the start of the measurement.
    private var elapsed: TimeInterval {
        startDate.map { Date().timeIntervalSince($0) } ?? 0
    }

    func stop() {
        guard isRunning else { return }
        restartTask?.cancel()
        restartTask = nil
        task?.cancel()
        task = nil
        isRunning = false
        events.append(MonitoringEvent(t: duration, date: .now, kind: .finished, message: String(localized: "Monitoring stopped")))
    }

    func save() {
        guard let environment, let target, !points.isEmpty, savedRecordID == nil else { return }
        let stats = statistics
        let record = MeasurementRecord(kind: .latency, title: String(localized: "Latency · \(target.name)"), targetName: target.name, targetAddress: target.host)
        record.date = startDate ?? .now
        record.targetDeviceID = target.deviceID
        record.apply(context: environment.measurementContext(interfaceName: nil))
        var description = activeMethod == .tcp ? "\(activeMethod.title) (Port \(tcpPort)) · \(Formatters.number(interval)) s" : "\(activeMethod.title) · \(Formatters.number(interval)) s"
        if settingsChangedDuringRun {
            description += " · " + String(localized: "settings changed during the measurement")
        }
        record.methodDescription = description
        record.parametersJSON = "{\"method\":\"\(activeMethod.rawValue)\",\"interval\":\(interval),\"port\":\(tcpPort),\"settingsChangedDuringRun\":\(settingsChangedDuringRun)}"
        record.duration = duration
        record.latencyAvgMs = stats.average
        record.latencyMinMs = stats.minimum
        record.latencyMaxMs = stats.maximum
        record.jitterMs = stats.jitter
        record.packetLossPercent = stats.lossPercent
        record.latencySamples = points
        record.events = events
        record.status = .completed
        environment.store.insert(record)
        savedRecordID = record.id
        environment.store.noteMeasurement(deviceID: target.deviceID, summary: String(localized: "Ø \(Formatters.milliseconds(stats.average)) latency"))
    }

    private func add(_ incoming: LatencyPoint) {
        // Each probe stream counts from its own start; place samples on the measurement's timeline
        // so the series continues seamlessly after a settings change.
        var point = incoming
        if let startDate { point.t = point.date.timeIntervalSince(startDate) }
        let wasInOutage = accumulator.isInOutage
        let outageStarted = accumulator.add(point)
        points.append(point)
        if outageStarted {
            events.append(MonitoringEvent(t: point.t, date: point.date, kind: .connectionLost, message: String(localized: "No answer for \(accumulator.outageThreshold) consecutive probes")))
        } else if wasInOutage, point.rttMs != nil {
            events.append(MonitoringEvent(t: point.t, date: point.date, kind: .connectionRestored, message: String(localized: "The target answers again")))
        } else if let rtt = point.rttMs, rtt > thresholdMs {
            // Log spikes, but at most one entry per 10 seconds to keep the log readable.
            if let last = events.last(where: { $0.kind == .latencySpike }), point.t - last.t < 10 { return }
            events.append(MonitoringEvent(t: point.t, date: point.date, kind: .latencySpike, message: String(localized: "Latency \(Formatters.milliseconds(rtt)) above threshold"), value: rtt))
        }
    }
}
