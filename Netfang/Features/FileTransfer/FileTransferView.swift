import SwiftUI

struct FileTransferView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(AppSettings.self) private var settings

    var body: some View {
        @Bindable var model = environment.fileTransferModel
        PageScrollView {
            MessageBanner(
                style: .info,
                title: String(localized: "Real file transfer – not comparable with iPerf3"),
                message: String(localized: "This test copies real files to a mounted network drive. Besides the network, the result depends on the disks of the server, the file system, caches, CPU performance and the SMB protocol. iPerf3 measures the pure network throughput instead.")
            )
            configurationCard(model)
            if let errorMessage = model.errorMessage {
                MessageBanner(style: .error, title: String(localized: "Test failed"), message: errorMessage)
            }
            progressCard(model)
            chartCard(model)
            resultsCard(model)
            limitationsCard
        }
        .navigationTitle(String(localized: "File Transfer (SMB)"))
        .toolbar {
            ToolbarItem {
                Button { model.refreshVolumes() } label: {
                    Label(String(localized: "Refresh volumes"), systemImage: "arrow.clockwise")
                }
            }
            ToolbarItem(placement: .primaryAction) {
                if model.isRunning {
                    Button(role: .cancel) { model.cancel() } label: { Label(String(localized: "Cancel"), systemImage: "stop.fill") }
                } else {
                    Button { model.start() } label: { Label(String(localized: "Start"), systemImage: "play.fill") }
                        .disabled(model.selectedDirectory == nil)
                }
            }
        }
        .onAppear { model.refreshVolumes() }
    }

    private func configurationCard(_ model: FileTransferViewModel) -> some View {
        @Bindable var model = model
        return Card(String(localized: "Configuration"), symbol: "slider.horizontal.3") {
            EmptyView()
        } content: {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    Picker(String(localized: "Network drive"), selection: $model.selectedDirectory) {
                        if model.volumes.isEmpty {
                            Text(String(localized: "No network drive mounted")).tag(URL?.none)
                        }
                        ForEach(model.volumes) { volume in
                            Text("\(volume.name) – \(volume.protocolName) (\(volume.serverHost ?? volume.source))").tag(Optional(volume.url))
                        }
                        if let selected = model.selectedDirectory, !model.volumes.contains(where: { $0.url == selected }) {
                            Divider()
                            Text(selected.path).tag(Optional(selected))
                        }
                    }
                    .frame(maxWidth: 460)
                    Button(String(localized: "Choose folder …")) { model.chooseDirectory() }
                }
                if model.volumes.isEmpty {
                    Text(String(localized: "Connect a share in the Finder first (Go ▸ Connect to Server…, e.g. smb://nas.local/share)."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let volume = model.selectedVolume {
                    HStack(spacing: 16) {
                        Label(volume.protocolName, systemImage: "externaldrive.connected.to.line.below")
                        Label(volume.source, systemImage: "link").lineLimit(1)
                        if let free = volume.availableBytes {
                            Label(String(localized: "\(Formatters.bytes(free)) free"), systemImage: "internaldrive")
                        }
                        if !volume.isNetwork {
                            StatusBadge(text: String(localized: "Local volume"), symbol: "exclamationmark.triangle", color: .orange)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                HStack(spacing: 16) {
                    Picker(String(localized: "Method"), selection: $model.mode) {
                        ForEach(FileTransferMode.allCases) { Text($0.title).tag($0) }
                    }
                    .frame(maxWidth: 280)
                    Picker(String(localized: "File size"), selection: $model.sizePreset) {
                        ForEach(FileSizePreset.allCases) { Text($0.title).tag(Optional($0)) }
                        Text(String(localized: "Custom")).tag(FileSizePreset?.none)
                    }
                    .frame(maxWidth: 200)
                    if model.sizePreset == nil {
                        TextField("", value: $model.customSizeMB, format: .number)
                            .frame(width: 80)
                            .textFieldStyle(.roundedBorder)
                        Text("MB").foregroundStyle(.secondary)
                    }
                    Stepper(value: $model.repetitions, in: 1...20) {
                        Text(String(localized: "Repetitions: \(model.repetitions)")).monospacedDigit()
                    }
                    .fixedSize()
                }
                Toggle(String(localized: "Bypass local cache (F_NOCACHE)"), isOn: $model.bypassLocalCache)
                    .help(String(localized: "Reads and writes bypass the macOS file cache so the data really travels over the network."))
            }
            .disabled(model.isRunning)
        }
    }

    @ViewBuilder
    private func progressCard(_ model: FileTransferViewModel) -> some View {
        if model.isRunning || model.progress != nil {
            let progress = model.progress
            Card(String(localized: "Progress"), symbol: "gauge.with.dots.needle.33percent") {
                if model.isRunning { LiveIndicator() }
            } content: {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(model.phase?.title ?? progress?.phase.title ?? "")
                            .font(.headline)
                        if model.repetitions > 1, model.iteration > 0 {
                            Text(String(localized: "Run \(model.iteration) of \(model.repetitions)"))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if let progress {
                            Text("\(Formatters.bytes(progress.bytesDone)) / \(Formatters.bytes(progress.totalBytes))")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                    ProgressView(value: progress?.fraction ?? 0)
                    HStack(spacing: 10) {
                        let current = ThroughputText(progress?.currentBps, unit: settings.throughputUnit, preferBytes: true)
                        MetricTile(title: String(localized: "Current"), value: current.value, unit: current.unit, symbol: "speedometer", isPlaceholder: progress == nil)
                        let write = ThroughputText(model.averageBps(for: .write), unit: settings.throughputUnit, preferBytes: true)
                        MetricTile(title: String(localized: "Ø Write"), value: write.value, unit: write.unit, symbol: "square.and.arrow.up", tint: Theme.upload, isPlaceholder: model.averageBps(for: .write) == nil)
                        let read = ThroughputText(model.averageBps(for: .read), unit: settings.throughputUnit, preferBytes: true)
                        MetricTile(title: String(localized: "Ø Read"), value: read.value, unit: read.unit, symbol: "square.and.arrow.down", tint: Theme.download, isPlaceholder: model.averageBps(for: .read) == nil)
                        MetricTile(title: String(localized: "Elapsed time"), value: Formatters.clock(progress?.testTime ?? 0), symbol: "timer")
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func chartCard(_ model: FileTransferViewModel) -> some View {
        if !model.points.isEmpty {
            @Bindable var model = model
            @Bindable var settings = settings
            Card(String(localized: "Transfer rate"), symbol: "chart.xyaxis.line") {
                ChartControls(options: $model.chartOptions, unit: $settings.throughputUnit, showPause: false)
            } content: {
                ThroughputChart(
                    points: model.points,
                    kind: .fileTransfer,
                    series: [.upload, .download].filter { s in model.points.contains { $0.value(for: s) != nil } },
                    unit: settings.throughputUnit,
                    preferBytes: true,
                    options: model.chartOptions,
                    dipThresholdPercent: settings.dipThresholdPercent,
                    movingAverageWindow: settings.movingAverageWindow,
                    isLive: model.isRunning
                )
                .frame(height: 280)
            }
        }
    }

    @ViewBuilder
    private func resultsCard(_ model: FileTransferViewModel) -> some View {
        if !model.results.isEmpty {
            Card(String(localized: "Results"), symbol: "checkmark.seal") {
                if model.savedRecordID == nil && !model.isRunning {
                    Button(String(localized: "Save")) { model.saveResult() }
                } else if model.savedRecordID != nil {
                    StatusBadge(text: String(localized: "Saved"), symbol: "checkmark", color: .green)
                }
            } content: {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(model.results.enumerated()), id: \.offset) { _, result in
                        HStack {
                            Image(systemName: result.phase == .write ? "square.and.arrow.up" : "square.and.arrow.down")
                                .foregroundStyle(result.phase == .write ? Theme.upload : Theme.download)
                            Text("\(result.phase.title) #\(result.iteration)")
                            Spacer()
                            Text("\(Formatters.bytes(result.bytes)) in \(Formatters.number(result.seconds)) s")
                                .foregroundStyle(.secondary)
                            Text(Formatters.throughput(result.bitsPerSecond, unit: settings.throughputUnit, preferBytes: true))
                                .font(.callout.weight(.semibold))
                                .frame(minWidth: 110, alignment: .trailing)
                        }
                        .monospacedDigit()
                    }
                    if let removed = model.removedFiles {
                        Divider()
                        Label(String(localized: "\(removed) test file(s) removed – only files created by Netfang were deleted."), systemImage: "trash")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var limitationsCard: some View {
        Card(String(localized: "Measurement limits"), symbol: "info.circle") {
            EmptyView()
        } content: {
            VStack(alignment: .leading, spacing: 6) {
                bullet(String(localized: "Test data is random and therefore practically incompressible; every block is unique (no deduplication)."))
                bullet(String(localized: "The local macOS cache is bypassed with F_NOCACHE; writes are completed with fsync."))
                bullet(String(localized: "The server's RAM cache cannot be controlled from the Mac. Reading right after writing may be served from it – choose a file size larger than the RAM of the NAS for realistic read values."))
                bullet(String(localized: "SMB signing/encryption, the disks of the NAS and the CPU of both sides influence the result."))
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        }
    }

    private func bullet(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("•")
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
    }
}
