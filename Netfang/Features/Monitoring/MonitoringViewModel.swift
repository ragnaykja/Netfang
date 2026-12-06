import Foundation
import Observation

/// Long-term monitoring: continuous passive latency probes plus optional periodic active
/// iperf3 tests. Problems are logged as events; after an outage the monitoring resumes
/// automatically as soon as the target answers again.
@MainActor
@Observable
final class MonitoringViewModel {
    enum Activity: Equatable {
        case idle
        case monitoring
        case speedTest
        case waitingForConnection
    }

    // MARK: Configuration
    var selectedDeviceID: UUID?
    var adHocHost = ""
    var configuration: MonitoringConfiguration
    var activeTestsEnabled = true
    var activeTestIntervalMinutes: Double = 15

    // MARK: State
    private(set) var isRunning = false
    private(set) var activity: Activity = .idle
    private(set) var target: MeasurementTarget?
    private(set) var startDate: Date?
    private(set) var latencyPoints: [LatencyPoint] = []
    private(set) var accumulator = LatencyAccumulator()
    private(set) var speedSamples: [MonitoringSpeedSample] = []
    private(set) var events: [MonitoringEvent] = []
    private(set) var nextTestDate: Date?
    private(set) var currentTestPoints: [ThroughputPoint] = []
    private(set) var recordID: UUID?
    private(set) var errorMessage: String?
    private(set) var now = Date()

    @ObservationIgnored private weak var environment: AppEnvironment?
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []
    @ObservationIgnored private var speedTask: Task<Void, Never>?
    @ObservationIgnored private let sleepPreventer = SleepPreventer()
    @ObservationIgnored private var activeConfiguration: MonitoringConfiguration?
    @ObservationIgnored private var testPendingAfterOutage = false
    @ObservationIgnored private var lostSinceLastEvent = 0
    @ObservationIgnored private var lastLossEventTime: Double = -100
    @ObservationIgnored private var record: MeasurementRecord?

    init(environment: AppEnvironment) {
        self.environment = environment
        configuration = MonitoringConfiguration(host: "", iperfPort: environment.settings.defaultPort, pingMethod: environment.settings.pingMethod)
    }

    var elapsed: TimeInterval { startDate.map { now.timeIntervalSince($0) } ?? 0 }

    var remaining: TimeInterval? {
        guard let total = activeConfiguration?.duration.seconds ?? configuration.duration.seconds, isRunning else { return nil }
        return max(0, total - elapsed)
    }

    var latencyStatistics: LatencyStatistics { accumulator.statistics }

    var problemCount: Int { events.filter(\.kind.isProblem).count }

    var isSleepPrevented: Bool { sleepPreventer.isActive }

    var speedPoints: [ThroughputPoint] {
        speedSamples.filter { $0.error == nil }.map {
            ThroughputPoint(t: $0.t, duration: Double(activeConfiguration?.activeTestDuration ?? 10), uploadBps: $0.uploadBps, downloadBps: $0.downloadBps)
        }
    }

    // MARK: Control

    func start(devices: [NetworkDevice]) {
        guard !isRunning, environment != nil else { return }
        let target: MeasurementTarget
        if let id = selectedDeviceID, let device = devices.first(where: { $0.id == id }) {
            target = MeasurementTarget(deviceID: id, name: device.name, host: device.address, port: device.iperfPort)
        } else {
            let host = adHocHost.trimmingCharacters(in: .whitespaces)
            guard !host.isEmpty else {
                errorMessage = String(localized: "Please choose a target device or enter an address.")
                return
            }
            target = MeasurementTarget(deviceID: nil, name: host, host: host, port: configuration.iperfPort)
        }

        var config = configuration
        config.host = target.host
        config.iperfPort = target.port
        config.activeTestInterval = activeTestsEnabled ? max(60, activeTestIntervalMinutes * 60) : nil
        activeConfiguration = config

        errorMessage = nil
        self.target = target
        startDate = .now
        now = .now
        latencyPoints = []
        accumulator = LatencyAccumulator(outageThreshold: config.outageThreshold)
        speedSamples = []
        events = []
        currentTestPoints = []
        testPendingAfterOutage = false
        lostSinceLastEvent = 0
        lastLossEventTime = -100
        isRunning = true
        activity = .monitoring
        log(.started, String(localized: "Monitoring of \(target.name) started (\(config.duration.title))"))

        if config.preventSleep {
            sleepPreventer.begin(reason: String(localized: "Netfang long-term monitoring"))
        }

        createRecord(config: config, target: target)
        startPingLoop(config: config, target: target)
        startScheduler(config: config)
        startClock(config: config)
    }

    func stop() {
        guard isRunning else { return }
        tasks.forEach { $0.cancel() }
        tasks = []
        speedTask?.cancel()
        speedTask = nil
        isRunning = false
        activity = .idle
        nextTestDate = nil
        sleepPreventer.end()
        log(.finished, String(localized: "Monitoring finished"))
        checkpoint(final: true)
    }

    func runSpeedTestNow() {
        guard isRunning, speedTask == nil, let config = activeConfiguration else { return }
        runSpeedTest(config: config)
    }

    // MARK: Loops

    private func startPingLoop(config: MonitoringConfiguration, target: MeasurementTarget) {
        guard let environment else { return }
        let stream = environment.latency.monitor(
            host: target.host, method: config.pingMethod, port: target.port,
            interval: .milliseconds(Int(config.pingInterval * 1000)), timeout: .seconds(max(1, config.pingInterval))
        )
        tasks.append(Task { [weak self] in
            for await point in stream {
                guard let self, !Task.isCancelled else { break }
                self.handle(point, config: config)
            }
        })
    }

    private func startScheduler(config: MonitoringConfiguration) {
        guard let interval = config.activeTestInterval else { return }
        tasks.append(Task { [weak self] in
            // First test shortly after the start to establish a baseline.
            var next = Date().addingTimeInterval(5)
            while !Task.isCancelled {
                self?.nextTestDate = next
                let wait = next.timeIntervalSinceNow
                if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
                guard let self, !Task.isCancelled, self.isRunning else { return }
                if self.accumulator.isInOutage {
                    self.testPendingAfterOutage = true
                    self.log(.activeTestFailed, String(localized: "Speed test postponed – target not reachable"))
                } else if self.speedTask == nil {
                    self.runSpeedTest(config: config)
                }
                next = Date().addingTimeInterval(interval)
            }
        })
    }

    private func startClock(config: MonitoringConfiguration) {
        tasks.append(Task { [weak self] in
            var lastCheckpoint = Date()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.isRunning else { return }
                self.now = .now
                if let total = config.duration.seconds, self.elapsed >= total {
                    self.stop()
                    return
                }
                if Date().timeIntervalSince(lastCheckpoint) >= 60 {
                    lastCheckpoint = .now
                    self.checkpoint(final: false)
                }
            }
        })
    }

    private func handle(_ point: LatencyPoint, config: MonitoringConfiguration) {
        let wasInOutage = accumulator.isInOutage
        let outageStarted = accumulator.add(point)
        latencyPoints.append(point)

        if outageStarted {
            activity = .waitingForConnection
            log(.connectionLost, String(localized: "Connection lost – no answer for \(config.outageThreshold) consecutive probes"), at: point.t)
        } else if wasInOutage, point.rttMs != nil {
            activity = speedTask == nil ? .monitoring : .speedTest
            let downtime = latencyPoints.reversed().prefix { $0.rttMs == nil || $0.t == point.t }.count - 1
            log(.connectionRestored, String(localized: "Connection restored after about \(Formatters.duration(Double(downtime) * config.pingInterval))"), at: point.t)
            if testPendingAfterOutage, speedTask == nil {
                testPendingAfterOutage = false
                runSpeedTest(config: config)
            }
        } else if point.rttMs == nil {
            lostSinceLastEvent += 1
            if !accumulator.isInOutage, point.t - lastLossEventTime >= 30 {
                log(.packetLoss, String(localized: "\(lostSinceLastEvent) probe(s) lost"), at: point.t, value: Double(lostSinceLastEvent))
                lastLossEventTime = point.t
                lostSinceLastEvent = 0
            }
        } else if let rtt = point.rttMs, rtt > config.latencyThresholdMs {
            if let last = events.last(where: { $0.kind == .latencySpike }), point.t - last.t < 30 { return }
            let suffix = speedTask != nil ? String(localized: " (during speed test)") : ""
            log(.latencySpike, String(localized: "Latency \(Formatters.milliseconds(rtt)) above \(Formatters.milliseconds(config.latencyThresholdMs))") + suffix, at: point.t, value: rtt)
        }
    }

    private func runSpeedTest(config: MonitoringConfiguration) {
        guard let environment, let target else { return }
        activity = .speedTest
        currentTestPoints = []
        let testConfig = SpeedTestConfiguration(
            host: target.host,
            port: config.iperfPort,
            duration: config.activeTestDuration,
            parallelStreams: config.activeTestStreams,
            direction: config.activeTestDirection
        )
        let startedAt = elapsed
        speedTask = Task { [weak self] in
            var summary: IPerfSummary?
            var failure: String?
            var attempt = 0
            while attempt < 2 {
                attempt += 1
                do {
                    for try await event in environment.iperfClient.run(testConfig) {
                        guard let self else { return }
                        switch event {
                        case .interval(let interval): self.currentTestPoints.append(interval.clientPoint())
                        case .finished(let s): summary = s
                        default: break
                        }
                    }
                    failure = nil
                    break
                } catch is CancellationError {
                    return
                } catch IPerfError.serverBusy where attempt == 1 {
                    try? await Task.sleep(for: .seconds(3))
                    continue
                } catch {
                    failure = error.localizedDescription
                    break
                }
            }
            self?.finishSpeedTest(startedAt: startedAt, summary: summary, failure: failure, config: config)
        }
    }

    private func finishSpeedTest(startedAt: Double, summary: IPerfSummary?, failure: String?, config: MonitoringConfiguration) {
        speedTask = nil
        if activity == .speedTest { activity = .monitoring }
        let stats = (
            up: ThroughputStatistics.compute(currentTestPoints, series: .upload).average,
            down: ThroughputStatistics.compute(currentTestPoints, series: .download).average
        )
        let upload = config.activeTestDirection.includesUpload ? (summary?.sending?.bitsPerSecond ?? stats.up) : nil
        let download = config.activeTestDirection.includesDownload ? (summary?.receiving?.bitsPerSecond ?? stats.down) : nil
        let sample = MonitoringSpeedSample(t: startedAt, date: startDate?.addingTimeInterval(startedAt) ?? .now, uploadBps: upload, downloadBps: download, error: failure)
        speedSamples.append(sample)

        if let failure {
            log(.activeTestFailed, failure, at: startedAt)
            if accumulator.isInOutage { testPendingAfterOutage = true }
            return
        }
        var parts: [String] = []
        if let download { parts.append("↓ \(Formatters.throughput(download))") }
        if let upload { parts.append("↑ \(Formatters.throughput(upload))") }
        log(.activeTestCompleted, parts.joined(separator: "  "), at: startedAt, value: download ?? upload)

        // Compare with the first successful result (baseline).
        if let baseline = speedSamples.first(where: { $0.error == nil && $0.t != sample.t }) {
            let factor = 1 - config.speedDropThresholdPercent / 100
            for (value, reference, label) in [(download, baseline.downloadBps, String(localized: "Download")), (upload, baseline.uploadBps, String(localized: "Upload"))] {
                if let value, let reference, value < reference * factor {
                    let percent = (1 - value / reference) * 100
                    log(.speedDrop, String(localized: "\(label) \(Formatters.number(percent, maxFractionDigits: 0)) % below the first measurement (\(Formatters.throughput(value)) instead of \(Formatters.throughput(reference)))"), at: startedAt, value: value)
                }
            }
        }
        checkpoint(final: false)
    }

    // MARK: Persistence

    private func log(_ kind: MonitoringEvent.Kind, _ message: String, at t: Double? = nil, value: Double? = nil) {
        let time = t ?? elapsed
        events.append(MonitoringEvent(t: time, date: startDate?.addingTimeInterval(time) ?? .now, kind: kind, message: message, value: value))
    }

    private func createRecord(config: MonitoringConfiguration, target: MeasurementTarget) {
        guard let environment else { return }
        let record = MeasurementRecord(kind: .monitoring, title: String(localized: "Long-term monitoring · \(target.name)"), targetName: target.name, targetAddress: target.host)
        record.date = startDate ?? .now
        record.targetDeviceID = target.deviceID
        record.apply(context: environment.measurementContext(interfaceName: nil))
        var method = "\(config.pingMethod.title) \(Formatters.number(config.pingInterval)) s"
        if let interval = config.activeTestInterval {
            method += " · " + String(localized: "iPerf3 every \(Formatters.duration(interval))")
        } else {
            method += " · " + String(localized: "passive only")
        }
        record.methodDescription = method
        record.parametersJSON = config.jsonString
        record.status = .cancelled // becomes .completed when finished regularly
        environment.store.insert(record)
        self.record = record
        recordID = record.id
    }

    private func checkpoint(final: Bool) {
        guard let environment, let record else { return }
        let stats = latencyStatistics
        record.duration = elapsed
        record.latencyAvgMs = stats.average
        record.latencyMinMs = stats.minimum
        record.latencyMaxMs = stats.maximum
        record.jitterMs = stats.jitter
        record.packetLossPercent = stats.lossPercent
        record.latencySamples = latencyPoints
        record.events = events
        record.speedSamples = speedSamples
        let successful = speedSamples.filter { $0.error == nil }
        let downloads = successful.compactMap(\.downloadBps)
        let uploads = successful.compactMap(\.uploadBps)
        record.avgDownloadBps = downloads.isEmpty ? nil : downloads.reduce(0, +) / Double(downloads.count)
        record.avgUploadBps = uploads.isEmpty ? nil : uploads.reduce(0, +) / Double(uploads.count)
        let primary = downloads.isEmpty ? uploads : downloads
        record.avgBps = primary.isEmpty ? nil : primary.reduce(0, +) / Double(primary.count)
        record.maxBps = primary.max()
        record.minBps = primary.min()
        record.samples = speedPoints
        record.errorMessages = speedSamples.compactMap(\.error)
        if final {
            let planned = activeConfiguration?.duration.seconds
            record.status = planned == nil || elapsed >= (planned ?? 0) - 2 ? .completed : .cancelled
            if planned == nil { record.status = .completed }
            environment.store.noteMeasurement(deviceID: target?.deviceID, summary: String(localized: "Monitoring \(Formatters.duration(elapsed)), \(problemCount) problems"))
            self.record = nil
        }
        environment.store.save()
    }
}
