import Foundation
import Observation

/// Continuous latency and reachability monitoring (passive – only small probe packets, no load).
@MainActor
@Observable
final class LatencyViewModel {
    var selectedDeviceID: UUID?
    var adHocHost = ""
    var method: PingMethod
    var interval: Double = 1.0
    var tcpPort = 443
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
        guard !isRunning, let environment else { return }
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
        isRunning = true
        events.append(MonitoringEvent(t: 0, date: .now, kind: .started, message: String(localized: "Monitoring of \(target.name) started (\(method.title))")))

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

    func stop() {
        guard isRunning else { return }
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
        record.methodDescription = activeMethod == .tcp ? "\(activeMethod.title) (Port \(target.port)) · \(Formatters.number(interval)) s" : "\(activeMethod.title) · \(Formatters.number(interval)) s"
        record.parametersJSON = "{\"method\":\"\(activeMethod.rawValue)\",\"interval\":\(interval),\"port\":\(target.port)}"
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

    private func add(_ point: LatencyPoint) {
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
