import AppKit
import Foundation
import Observation

@MainActor
@Observable
final class FileTransferViewModel {
    // MARK: Configuration
    private(set) var volumes: [MountedVolume] = []
    var selectedDirectory: URL?
    var mode: FileTransferMode = .readWrite
    var sizePreset: FileSizePreset? = .gb1
    var customSizeMB: Double = 2000
    var repetitions = 1
    var bypassLocalCache = true

    // MARK: State
    private(set) var isRunning = false
    private(set) var phase: FileTransferPhase?
    private(set) var iteration = 0
    private(set) var progress: FileTransferProgress?
    private(set) var points: [ThroughputPoint] = []
    @ObservationIgnored private var phaseOffsets: [FileTransferPhase: Double] = [:]
    @ObservationIgnored private var totalTestTime: TimeInterval = 0
    private(set) var results: [FileTransferPhaseResult] = []
    private(set) var removedFiles: Int?
    private(set) var errorMessage: String?
    private(set) var wasCancelled = false
    private(set) var savedRecordID: UUID?
    var chartOptions = ChartOptions(showAverage: true, highlightDips: false)

    @ObservationIgnored private weak var environment: AppEnvironment?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var activeConfiguration: FileTransferConfiguration?
    @ObservationIgnored private var startDate = Date()

    init(environment: AppEnvironment) {
        self.environment = environment
    }

    var fileSizeBytes: Int64 {
        sizePreset?.rawValue ?? Int64(max(1, customSizeMB) * 1_000_000)
    }

    var selectedVolume: MountedVolume? {
        selectedDirectory.flatMap(NetworkVolumes.volume(containing:))
    }

    func results(for phase: FileTransferPhase) -> [FileTransferPhaseResult] {
        results.filter { $0.phase == phase }
    }

    /// Average over all repetitions of a phase (total bytes / total time).
    func averageBps(for phase: FileTransferPhase) -> Double? {
        let items = results(for: phase)
        let seconds = items.reduce(0) { $0 + $1.seconds }
        guard seconds > 0 else { return nil }
        return Double(items.reduce(0) { $0 + $1.bytes }) * 8 / seconds
    }

    func refreshVolumes() {
        volumes = NetworkVolumes.mounted()
        if selectedDirectory == nil {
            selectedDirectory = volumes.first?.url
        }
    }

    func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = String(localized: "Choose a folder on a network drive in which Netfang may create temporary test files.")
        panel.prompt = String(localized: "Choose")
        if let volume = selectedDirectory ?? volumes.first?.url {
            panel.directoryURL = volume
        }
        if panel.runModal() == .OK, let url = panel.url {
            selectedDirectory = url
        }
    }

    func start() {
        guard !isRunning, let environment else { return }
        guard let directory = selectedDirectory else {
            errorMessage = String(localized: "Please choose a network drive or folder.")
            return
        }
        let configuration = FileTransferConfiguration(
            directory: directory,
            fileSizeBytes: fileSizeBytes,
            mode: mode,
            repetitions: repetitions,
            bypassLocalCache: bypassLocalCache
        )
        activeConfiguration = configuration
        isRunning = true
        wasCancelled = false
        errorMessage = nil
        points = []
        phaseOffsets = [:]
        totalTestTime = 0
        results = []
        removedFiles = nil
        progress = nil
        savedRecordID = nil
        startDate = .now

        let stream = environment.fileTransfer.run(configuration)
        task = Task { [weak self] in
            do {
                for try await event in stream {
                    self?.handle(event)
                }
            } catch is CancellationError {
                self?.wasCancelled = true
            } catch {
                if Task.isCancelled {
                    self?.wasCancelled = true
                } else {
                    self?.errorMessage = error.localizedDescription
                }
            }
            self?.finish()
        }
    }

    func cancel() {
        guard isRunning else { return }
        wasCancelled = true
        task?.cancel()
    }

    private func handle(_ event: FileTransferEvent) {
        switch event {
        case .phaseStarted(let phase, let iteration):
            self.phase = phase
            if iteration > 0 { self.iteration = iteration }
        case .progress(let progress):
            self.progress = progress
            totalTestTime = max(totalTestTime, progress.testTime)
            // Write and read share one time axis that starts at 0 for each phase, so both curves
            // lie on top of each other and can be compared directly. Repetitions continue the
            // curve of their phase.
            let t = (phaseOffsets[progress.phase] ?? 0) + progress.elapsed
            switch progress.phase {
            case .write:
                points.append(ThroughputPoint(t: t, duration: 0.25, uploadBps: progress.currentBps))
            case .read:
                points.append(ThroughputPoint(t: t, duration: 0.25, downloadBps: progress.currentBps))
            case .preparing, .cleanup:
                break
            }
        case .phaseFinished(let result):
            results.append(result)
            phaseOffsets[result.phase, default: 0] += result.seconds
        case .cleanupFinished(let removed):
            removedFiles = removed
        case .note:
            break
        }
    }

    private func finish() {
        isRunning = false
        phase = nil
        task = nil
        if !results.isEmpty, environment?.settings.autoSaveResults == true {
            saveResult()
        }
    }

    var currentStatus: MeasurementStatus {
        wasCancelled ? .cancelled : (errorMessage == nil ? .completed : .failed)
    }

    func saveResult() {
        let status = currentStatus
        guard let environment, let configuration = activeConfiguration, savedRecordID == nil else { return }
        let volume = NetworkVolumes.volume(containing: configuration.directory)
        let targetName = volume.map { "\($0.name) (\($0.protocolName))" } ?? configuration.directory.lastPathComponent
        let record = MeasurementRecord(
            kind: .fileTransfer,
            title: String(localized: "File transfer · \(targetName)"),
            targetName: targetName,
            targetAddress: volume?.serverHost ?? volume?.source ?? configuration.directory.path
        )
        record.date = startDate
        record.apply(context: environment.measurementContext(interfaceName: nil))
        record.methodDescription = "\(configuration.mode.title) · \(Formatters.bytes(configuration.fileSizeBytes)) × \(configuration.repetitions)"
        record.parametersJSON = configuration.jsonString
        record.status = status
        record.duration = totalTestTime
        record.avgUploadBps = averageBps(for: .write)
        record.avgDownloadBps = averageBps(for: .read)
        record.avgBps = record.avgDownloadBps ?? record.avgUploadBps
        let phaseRates = results.map(\.bitsPerSecond)
        record.maxBps = phaseRates.max()
        record.minBps = phaseRates.min()
        record.samples = points
        if let errorMessage { record.errorMessages = [errorMessage] }
        record.notes = String(localized: "Results include storage, file system, caching, CPU and SMB protocol effects and are not directly comparable with iPerf3 measurements.")
        environment.store.insert(record)
        savedRecordID = record.id
    }
}
