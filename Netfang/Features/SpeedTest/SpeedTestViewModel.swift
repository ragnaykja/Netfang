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

/// What the user has to provide before the test can run.
enum MissingInput: Equatable {
    case sshLogin
    case httpLink
}

@MainActor
@Observable
final class SpeedTestViewModel {
    // MARK: Configuration
    var selectedDeviceID: UUID? { didSet { if selectedDeviceID != oldValue { targetChanged() } } }
    var adHocHost = "" { didSet { if adHocHost != oldValue { targetChanged() } } }
    var method: ThroughputMethod = .automatic
    var profile: TestProfile
    var customDuration = 20
    var configuration: SpeedTestConfiguration
    /// BSD name of the interface to bind to; `nil` = automatic routing (iPerf3 only).
    var interfaceName: String?

    // SSH
    var sshUser = ""
    var sshPassword = ""
    var rememberSSHPassword = true
    // HTTP
    var httpURL = ""

    // MARK: Detection
    private(set) var availability: MethodAvailability?
    private(set) var isDetecting = false
    private(set) var missingInput: MissingInput?

    // MARK: Run state
    private(set) var state: RunState = .idle
    private(set) var checkingMessage = ""
    private(set) var points: [ThroughputPoint] = []
    private(set) var displayedPoints: [ThroughputPoint] = []
    private(set) var latencyPoints: [LatencyPoint] = []
    private(set) var idleLatency: LatencyStatistics?
    private(set) var startInfo: IPerfStartInfo?
    private(set) var summary: IPerfSummary?
    private(set) var transferResult: ThroughputResult?
    private(set) var connectionNotes: [String] = []
    private(set) var remoteSystem: String?
    private(set) var diagnostics: [String] = []
    private(set) var elapsed: TimeInterval = 0
    private(set) var activeConfiguration: SpeedTestConfiguration?
    private(set) var activeTarget: MeasurementTarget?
    private(set) var activeMethod: ThroughputMethod?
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
    @ObservationIgnored private var detectTask: Task<Void, Never>?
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

    /// The method that will be used for the next test, as far as it is known.
    var plannedMethod: ThroughputMethod? {
        method == .automatic ? availability?.recommended : method
    }

    /// Options such as protocol, streams and interface only exist for iPerf3.
    var showsIPerfOptions: Bool { (plannedMethod ?? .iperf3) == .iperf3 }

    var showsSSHLogin: Bool {
        plannedMethod == .ssh || missingInput == .sshLogin
    }

    var showsHTTPLink: Bool {
        plannedMethod == .http || missingInput == .httpLink
    }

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

    /// Final average per direction: the receiver-side value reported by iperf3 or the exact
    /// byte count of the SSH/HTTP test, otherwise the time-weighted mean of the intervals so far.
    var finalUploadBps: Double? { summary?.sending?.bitsPerSecond ?? transferResult?.uploadBps ?? uploadStats.average }
    var finalDownloadBps: Double? { summary?.receiving?.bitsPerSecond ?? transferResult?.downloadBps ?? downloadStats.average }

    var totalRetransmits: Int? {
        if let value = summary?.sending?.retransmits { return value }
        let values = points.compactMap(\.retransmits)
        return values.isEmpty ? nil : values.reduce(0, +)
    }

    private var isUDPRun: Bool {
        (activeMethod ?? plannedMethod ?? .iperf3) == .iperf3 && (activeConfiguration ?? configuration).transport == .udp
    }

    var udpJitterMs: Double? {
        guard isUDPRun else { return nil }
        if let summary { return summary.receiving?.jitterMs ?? summary.sending?.jitterMs }
        return points.last(where: { $0.jitterMs != nil })?.jitterMs
    }

    var udpLossPercent: Double? {
        guard isUDPRun else { return nil }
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

    /// Terminal command that reproduces the last test.
    var equivalentCommand: String? {
        guard let config = activeConfiguration, let target = activeTarget else { return nil }
        switch activeMethod {
        case .iperf3: return IPerfArguments.commandLine(config)
        case .ssh: return SSHThroughputService.commandLine(for: SSHTarget(host: target.host, port: target.port, user: sshUser), direction: config.direction)
        case .http: return URL(string: httpURL).map(HTTPThroughputService.commandLine(for:))
        default: return nil
        }
    }

    var methodDescription: String {
        guard let config = activeConfiguration else { return "" }
        switch activeMethod {
        case .ssh: return "SSH · \(config.direction.title) · \(Formatters.duration(TimeInterval(config.duration)))"
        case .http: return String(localized: "HTTP download") + " · \(Formatters.duration(TimeInterval(config.duration)))"
        default: return config.summary
        }
    }

    // MARK: Target & detection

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

    /// Selects a target from elsewhere (dashboard) and starts an automatic test.
    func quickTest(deviceID: UUID?, host: String) {
        guard !isBusy else { return }
        if let deviceID {
            selectedDeviceID = deviceID
        } else {
            selectedDeviceID = nil
            adHocHost = host
        }
        method = .automatic
        start()
    }

    private func targetChanged() {
        availability = nil
        missingInput = nil
        loadRememberedLogin()
        scheduleDetection(delay: selectedDeviceID == nil ? .milliseconds(900) : .zero)
    }

    /// Checks which methods the current target offers (debounced while typing an address).
    func scheduleDetection(delay: Duration = .zero) {
        detectTask?.cancel()
        guard let environment, let target = currentTarget(devices: environment.store.devices()) else {
            isDetecting = false
            return
        }
        detectTask = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled, let self else { return }
            self.isDetecting = true
            let result = await environment.methodDetector.detect(host: target.host, iperfPort: target.port, sshPort: 22)
            guard !Task.isCancelled, self.currentTarget(devices: environment.store.devices())?.host == target.host else { return }
            self.availability = result
            self.isDetecting = false
            if self.httpURL.isEmpty, result.hasWeb {
                self.httpURL = ThroughputMethodDetector.suggestedURL(host: target.host, webPorts: result.webPorts)
            }
            self.updateDevice(target.deviceID) { $0.iperfStatus = result.iperf; $0.lastIperfCheck = .now }
        }
    }

    private func loadRememberedLogin() {
        guard let environment else { return }
        let device = environment.store.device(id: selectedDeviceID)
        sshUser = device?.sshUser ?? ""
        if let stored = device?.httpTestURL, !stored.isEmpty {
            let password = KeychainStore.password(for: HTTPThroughputService.keychainAccount(forStoredLink: stored))
            httpURL = HTTPThroughputService.addingPassword(password, to: stored)
        } else {
            httpURL = ""
        }
        sshPassword = ""
        if let device, let user = device.sshUser, !user.isEmpty {
            sshPassword = KeychainStore.password(for: KeychainStore.account(user: user, host: device.address, port: 22)) ?? ""
        }
    }

    // MARK: Actions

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

        // The run detects the methods itself; a pending background detection would only compete.
        detectTask?.cancel()
        isDetecting = false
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
        transferResult = nil
        connectionNotes = []
        remoteSystem = nil
        diagnostics = []
        elapsed = 0
        probeStatus = nil
        savedRecordID = nil
        showSetupHelp = false
        missingInput = nil
        activeMethod = nil
        chartOptions.paused = false
    }

    private func run(config initial: SpeedTestConfiguration, target: MeasurementTarget) async {
        guard let environment else { return }
        state = .checking
        checkingMessage = String(localized: "Checking the target device …")

        guard let method = await resolveMethod(target: target) else { return }
        guard !Task.isCancelled else { state = .cancelled; return }
        activeMethod = method

        var config = initial
        if method == .http && config.direction != .download {
            config.direction = .download
            connectionNotes.append(String(localized: "HTTP can only measure the download direction."))
        }
        if method != .iperf3 {
            config.transport = .tcp
            config.parallelStreams = 1
        }
        activeConfiguration = config

        let errors: [String]
        switch method {
        case .iperf3: errors = await runIPerf(config: config, target: target)
        case .ssh: errors = await runSSH(config: config, target: target)
        case .http: errors = await runHTTP(config: config)
        case .automatic: return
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

    /// Decides how to measure. Returns `nil` (and sets a helpful failure) if no method is usable.
    private func resolveMethod(target: MeasurementTarget) async -> ThroughputMethod? {
        guard let environment else { return nil }
        if method != .automatic { return method }

        var availability = self.availability
        if availability?.host != target.host {
            isDetecting = true
            availability = await environment.methodDetector.detect(host: target.host, iperfPort: target.port, sshPort: 22)
            isDetecting = false
            self.availability = availability
        }
        guard let availability else { return nil }
        updateDevice(target.deviceID) { $0.iperfStatus = availability.iperf; $0.lastIperfCheck = .now }

        if availability.iperf == .ready { return .iperf3 }
        if availability.hasSSH { return .ssh }
        if availability.hasWeb {
            if Self.isUsableDownloadLink(httpURL) { return .http }
            missingInput = .httpLink
            if httpURL.isEmpty { httpURL = ThroughputMethodDetector.suggestedURL(host: target.host, webPorts: availability.webPorts) }
            state = .failed(String(localized: "\(target.name) has a web server but no iPerf3 server and no SSH. Enter the link to a large file on the device (at least 100 MB, e.g. a video in a shared folder) and start again."))
            return nil
        }
        showSetupHelp = true
        if availability.iperf == .busy {
            state = .failed(Self.message(for: .busy, host: target.host, port: target.port))
        } else if availability.iperf == .unreachable {
            state = .failed(Self.message(for: .unreachable, host: target.host, port: target.port))
        } else {
            state = .failed(String(localized: "\(target.name) offers no service that can be used to measure the speed (no iPerf3 server, no SSH, no web server). Many routers do not offer this. You can set up iPerf3 on the device (setup assistant), enable SSH in the device settings, or measure against another device – for example a second Mac with Netfang's iPerf3 server."))
        }
        return nil
    }

    /// A link that points to a file, not just to the start page of a web interface.
    nonisolated static func isUsableDownloadLink(_ text: String) -> Bool {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespaces)),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https", url.host() != nil else { return false }
        let path = url.path()
        return !path.isEmpty && path != "/"
    }

    // MARK: iPerf3

    private func runIPerf(config: SpeedTestConfiguration, target: MeasurementTarget) async -> [String] {
        guard let environment else { return [] }
        checkingMessage = String(localized: "Checking iPerf3 server and measuring idle latency …")
        do {
            executable = try await environment.iperfClient.locateExecutable()
        } catch {
            state = .failed(error.localizedDescription)
            return []
        }

        // 1. Is an iperf3 server reachable on the target?
        let status = await environment.iperfProbe.probe(host: config.host, port: config.port, timeout: .seconds(4))
        probeStatus = status
        updateDevice(target.deviceID) { $0.iperfStatus = status; $0.lastIperfCheck = .now }
        guard !Task.isCancelled else { state = .cancelled; return [] }
        guard status == .ready else {
            state = .failed(Self.message(for: status, host: config.host, port: config.port))
            showSetupHelp = status == .portClosed || status == .notIperf || status == .unreachable
            return []
        }

        // 2. Idle latency, then the load.
        await measureIdleLatency(host: config.host, port: config.port, pauseAfterProbe: true)
        guard !Task.isCancelled else { state = .cancelled; return [] }
        beginLoadPhase(host: config.host, port: config.port)

        // 3. Run iperf3 with live JSON output.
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
        return errors
    }

    private func handle(_ event: IPerfEvent) {
        switch event {
        case .started(let info):
            startInfo = info
        case .interval(let interval):
            append(interval.clientPoint())
        case .finished(let summary):
            if !summary.isEmpty { self.summary = summary }
        case .error(let message):
            diagnostics.append(message)
        case .diagnostic(let text):
            if diagnostics.count < 50 { diagnostics.append(text) }
        }
    }

    // MARK: SSH

    private func runSSH(config: SpeedTestConfiguration, target: MeasurementTarget) async -> [String] {
        guard let environment else { return [] }
        let user = sshUser.trimmingCharacters(in: .whitespaces)
        guard !user.isEmpty else {
            missingInput = .sshLogin
            state = .failed(String(localized: "Please enter the SSH user name of the device (and the password if no SSH key is set up)."))
            return []
        }
        let password = sshPassword.isEmpty ? nil : sshPassword
        let sshTarget = SSHTarget(host: target.host, port: availability?.sshPort ?? 22, user: user, password: password)
        activeTarget?.port = sshTarget.port

        checkingMessage = String(localized: "Logging in via SSH …")
        do {
            let info = try await environment.sshThroughput.check(sshTarget)
            remoteSystem = info.system
        } catch {
            if Task.isCancelled { state = .cancelled; return [] }
            if let sshError = error as? SSHTestError, sshError.needsCredentials { missingInput = .sshLogin }
            state = .failed(error.localizedDescription)
            return []
        }
        rememberLogin(target: target, user: user, port: sshTarget.port)

        await measureIdleLatency(host: target.host, port: sshTarget.port, pauseAfterProbe: false)
        guard !Task.isCancelled else { state = .cancelled; return [] }
        beginLoadPhase(host: target.host, port: sshTarget.port)

        return await consume(environment.sshThroughput.run(sshTarget, direction: config.direction, duration: config.duration, interval: config.reportInterval))
    }

    private func rememberLogin(target: MeasurementTarget, user: String, port: Int) {
        updateDevice(target.deviceID) { $0.sshUser = user }
        let account = KeychainStore.account(user: user, host: target.host, port: port)
        if rememberSSHPassword, !sshPassword.isEmpty, target.deviceID != nil {
            KeychainStore.save(sshPassword, for: account)
        } else if !rememberSSHPassword {
            KeychainStore.delete(account: account)
        }
    }

    // MARK: HTTP

    private func runHTTP(config: SpeedTestConfiguration) async -> [String] {
        guard let environment else { return [] }
        let link = httpURL.trimmingCharacters(in: .whitespaces)
        guard Self.isUsableDownloadLink(link), let url = URL(string: link) else {
            missingInput = .httpLink
            state = .failed(HTTPTestError.invalidURL.localizedDescription)
            return []
        }
        checkingMessage = String(localized: "Checking the download link …")
        do {
            let info = try await environment.httpThroughput.check(url: url)
            if let server = info.server { connectionNotes.append(String(localized: "Web server: \(server)")) }
        } catch {
            if Task.isCancelled { state = .cancelled; return [] }
            missingInput = .httpLink
            state = .failed(error.localizedDescription)
            return []
        }
        if let target = activeTarget {
            // The password of a link goes into the keychain, never into the device database.
            let parts = HTTPThroughputService.splitCredentials(of: link)
            if let password = parts.password, target.deviceID != nil {
                KeychainStore.save(password, for: HTTPThroughputService.keychainAccount(forStoredLink: parts.link))
            }
            updateDevice(target.deviceID) { $0.httpTestURL = parts.link }
        }

        await measureIdleLatency(host: url.host() ?? config.host, port: url.port ?? (url.scheme == "https" ? 443 : 80), pauseAfterProbe: false)
        guard !Task.isCancelled else { state = .cancelled; return [] }
        beginLoadPhase(host: url.host() ?? config.host, port: url.port ?? (url.scheme == "https" ? 443 : 80))

        return await consume(environment.httpThroughput.run(url: url, duration: config.duration, interval: config.reportInterval))
    }

    /// Collects the events of an SSH/HTTP test.
    private func consume(_ stream: AsyncThrowingStream<ThroughputTestEvent, Error>) async -> [String] {
        do {
            for try await event in stream {
                switch event {
                case .sample(let point): append(point)
                case .info(let text): connectionNotes.append(text)
                case .finished(let result): transferResult = result
                }
            }
            state = Task.isCancelled ? .cancelled : .finished
            return []
        } catch {
            if Task.isCancelled || error is CancellationError {
                state = .cancelled
                return []
            }
            state = .failed(error.localizedDescription)
            return [error.localizedDescription]
        }
    }

    // MARK: Shared phases

    private func append(_ point: ThroughputPoint) {
        points.append(point)
        elapsed = max(elapsed, point.t)
        if !chartOptions.paused { displayedPoints = points }
    }

    private func measureIdleLatency(host: String, port: Int, pauseAfterProbe: Bool) async {
        guard let environment else { return }
        if environment.settings.measureLatencyDuringTests {
            var samples: [LatencyPoint] = []
            for index in 0..<3 {
                let result = await environment.latency.measure(host: host, method: environment.settings.pingMethod, port: port, timeout: .seconds(1))
                samples.append(LatencyPoint(t: Double(index), date: .now, rttMs: result.rttMs))
            }
            idleLatency = LatencyStatistics.compute(samples)
        } else if pauseAfterProbe {
            // Give the iperf3 server a moment to reset after the probe.
            try? await Task.sleep(for: .milliseconds(300))
        }
    }

    private func beginLoadPhase(host: String, port: Int) {
        guard let environment else { return }
        state = .running
        runStart = .now
        startClock()
        if environment.settings.measureLatencyDuringTests {
            startLatencyMonitor(host: host, method: environment.settings.pingMethod, port: port)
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

    // MARK: Persistence

    private func persist(config: SpeedTestConfiguration, target: MeasurementTarget, status: MeasurementStatus, errors: [String]) {
        guard let environment else { return }
        let method = activeMethod ?? .iperf3
        let kind: MeasurementKind = switch method {
        case .ssh: .sshTransfer
        case .http: .httpDownload
        default: .iperf
        }
        let record = MeasurementRecord(kind: kind, title: "\(target.name) · \(methodDescription)", targetName: target.name, targetAddress: target.host)
        record.date = runStart
        record.targetDeviceID = target.deviceID
        record.apply(context: environment.measurementContext(interfaceName: config.interfaceName))
        record.methodDescription = methodDescription
        record.parametersJSON = parametersJSON(config: config, method: method)
        record.status = status
        record.duration = transferResult?.seconds ?? points.last?.t ?? elapsed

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
        if isUDPRun {
            record.jitterMs = udpJitterMs
            record.packetLossPercent = udpLossPercent
        } else {
            record.jitterMs = latency.jitter
            record.packetLossPercent = latency.sent > 0 ? latency.lossPercent : nil
            record.retransmits = method == .iperf3 ? totalRetransmits : nil
        }
        record.samples = points
        record.latencySamples = latencyPoints
        record.errorMessages = errors + diagnostics.filter { $0.lowercased().contains("error") || $0.lowercased().contains("warning") }
        var notes: [String] = []
        if let idle = idleLatency?.average {
            notes.append(String(localized: "Idle latency before the test: \(Formatters.milliseconds(idle))"))
        }
        if let remoteSystem { notes.append(String(localized: "Remote system: \(remoteSystem)")) }
        notes += connectionNotes
        record.notes = notes.joined(separator: "\n")

        environment.store.insert(record)
        savedRecordID = record.id
        let headline = Formatters.throughput(record.avgBps)
        environment.store.noteMeasurement(deviceID: target.deviceID, summary: "\(headline) · \(config.direction.title) · \(method.title)")
    }

    private func parametersJSON(config: SpeedTestConfiguration, method: ThroughputMethod) -> String {
        var object: [String: Any] = ["method": method.rawValue, "direction": config.direction.rawValue, "duration": config.duration, "interval": config.reportInterval]
        switch method {
        case .iperf3:
            return config.jsonString
        case .ssh:
            object["user"] = sshUser
            object["port"] = activeTarget?.port ?? 22
        case .http:
            // Never store credentials that may be part of the link.
            var components = URLComponents(string: httpURL)
            components?.user = nil
            components?.password = nil
            object["url"] = components?.string ?? ""
        case .automatic:
            break
        }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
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
