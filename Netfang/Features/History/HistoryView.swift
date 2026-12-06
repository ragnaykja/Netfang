import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// Filter state of the history.
struct HistoryFilter: Equatable {
    var kind: MeasurementKind?
    var connectionType: ConnectionType?
    var status: MeasurementStatus?
    var period: Period = .all

    enum Period: String, CaseIterable, Identifiable {
        case all, day, week, month, year
        var id: String { rawValue }
        var title: String {
            switch self {
            case .all: String(localized: "All time")
            case .day: String(localized: "Last 24 hours")
            case .week: String(localized: "Last 7 days")
            case .month: String(localized: "Last 30 days")
            case .year: String(localized: "Last year")
            }
        }
        var startDate: Date? {
            switch self {
            case .all: nil
            case .day: Date().addingTimeInterval(-86_400)
            case .week: Date().addingTimeInterval(-7 * 86_400)
            case .month: Date().addingTimeInterval(-30 * 86_400)
            case .year: Date().addingTimeInterval(-365 * 86_400)
            }
        }
    }

    func matches(_ record: MeasurementRecord, search: String) -> Bool {
        if let kind, record.kind != kind { return false }
        if let connectionType, record.connectionType != connectionType { return false }
        if let status, record.status != status { return false }
        if let start = period.startDate, record.date < start { return false }
        guard !search.isEmpty else { return true }
        return [record.title, record.targetName, record.targetAddress, record.methodDescription, record.interfaceName,
                record.interfaceDisplayName, record.sourceHostName, record.notes]
            .contains { $0.localizedCaseInsensitiveContains(search) }
    }
}

struct HistoryView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(AppSettings.self) private var settings
    @Query(sort: \MeasurementRecord.date, order: .reverse) private var records: [MeasurementRecord]

    @State private var selection = Set<UUID>()
    @State private var searchText = ""
    @State private var filter = HistoryFilter()
    @State private var sortOrder = [KeyPathComparator(\MeasurementRecord.date, order: .reverse)]
    @State private var showCompare = false
    @State private var detailRecord: MeasurementRecord?
    @State private var recordsToDelete: [MeasurementRecord] = []

    private var filtered: [MeasurementRecord] {
        records.filter { filter.matches($0, search: searchText) }.sorted(using: sortOrder)
    }

    private var selectedRecords: [MeasurementRecord] {
        records.filter { selection.contains($0.id) }
    }

    var body: some View {
        VStack(spacing: 0) {
            filterBar
            Divider()
            if records.isEmpty {
                ContentUnavailableView(String(localized: "No results yet"), systemImage: "list.bullet.rectangle",
                                       description: Text(String(localized: "Finished measurements are stored here automatically.")))
            } else if filtered.isEmpty {
                ContentUnavailableView.search(text: searchText)
            } else {
                table
            }
        }
        .navigationTitle(String(localized: "Results"))
        .navigationSubtitle(String(localized: "\(filtered.count) of \(records.count) measurements"))
        .searchable(text: $searchText, placement: .toolbar, prompt: String(localized: "Search target, method, interface …"))
        .toolbar {
            ToolbarItemGroup {
                Button {
                    showCompare = true
                } label: {
                    Label(String(localized: "Compare"), systemImage: "chart.line.text.clipboard")
                }
                .disabled(selectedRecords.filter { $0.kind.hasThroughput || !$0.latencySamples.isEmpty }.count < 2)
                .help(String(localized: "Select at least two measurements (⌘-click) to compare them"))

                Menu {
                    let targets = selectedRecords.isEmpty ? filtered : selectedRecords
                    Button(String(localized: "Summary as CSV …")) {
                        ExportService.save(Data(ExportService.summaryCSV(targets).utf8), suggestedName: ExportService.fileName(prefix: "results") + ".csv", type: .commaSeparatedText)
                    }
                    Button(String(localized: "Measurement points as CSV …")) {
                        ExportService.save(Data(ExportService.samplesCSV(targets).utf8), suggestedName: ExportService.fileName(prefix: "samples") + ".csv", type: .commaSeparatedText)
                    }
                    Button(String(localized: "Complete as JSON …")) {
                        if let data = try? ExportService.json(targets) {
                            ExportService.save(data, suggestedName: ExportService.fileName(prefix: "results") + ".json", type: .json)
                        }
                    }
                } label: {
                    Label(String(localized: "Export"), systemImage: "square.and.arrow.up")
                }
                .disabled(filtered.isEmpty)
                .help(String(localized: "Exports the selected measurements, or all filtered ones if none is selected"))
            }
        }
        .sheet(isPresented: $showCompare) {
            CompareView(records: selectedRecords.sorted { $0.date < $1.date })
        }
        .sheet(item: $detailRecord) { record in
            MeasurementDetailView(record: record)
        }
        .confirmationDialog(
            String(localized: "Delete \(recordsToDelete.count) measurement(s)?"),
            isPresented: Binding(get: { !recordsToDelete.isEmpty }, set: { if !$0 { recordsToDelete = [] } })
        ) {
            Button(String(localized: "Delete"), role: .destructive) {
                for record in recordsToDelete { environment.store.context.delete(record) }
                environment.store.save()
                selection.subtract(recordsToDelete.map(\.id))
                recordsToDelete = []
            }
        } message: {
            Text(String(localized: "This cannot be undone."))
        }
    }

    private var filterBar: some View {
        HStack(spacing: 12) {
            Picker(String(localized: "Type"), selection: $filter.kind) {
                Text(String(localized: "All types")).tag(MeasurementKind?.none)
                ForEach(MeasurementKind.allCases) { Label($0.title, systemImage: $0.symbolName).tag(Optional($0)) }
            }
            .fixedSize()
            Picker(String(localized: "Connection"), selection: $filter.connectionType) {
                Text(String(localized: "All connections")).tag(ConnectionType?.none)
                ForEach([ConnectionType.ethernet, .wifi, .thunderbolt, .other], id: \.self) { Text($0.title).tag(Optional($0)) }
            }
            .fixedSize()
            Picker(String(localized: "Status"), selection: $filter.status) {
                Text(String(localized: "Any status")).tag(MeasurementStatus?.none)
                ForEach([MeasurementStatus.completed, .cancelled, .failed], id: \.self) { Text($0.title).tag(Optional($0)) }
            }
            .fixedSize()
            Picker(String(localized: "Period"), selection: $filter.period) {
                ForEach(HistoryFilter.Period.allCases) { Text($0.title).tag($0) }
            }
            .fixedSize()
            Spacer()
            if filter != HistoryFilter() {
                Button(String(localized: "Reset filters")) { filter = HistoryFilter() }
                    .buttonStyle(.link)
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private var table: some View {
        Table(filtered, selection: $selection, sortOrder: $sortOrder) {
            TableColumn(String(localized: "Date"), value: \.date) { record in
                Text(record.date.formatted(date: .abbreviated, time: .shortened)).monospacedDigit()
            }
            .width(min: 120, ideal: 140)
            TableColumn(String(localized: "Type"), value: \.kindRaw) { record in
                Label(record.kind.title, systemImage: record.kind.symbolName).lineLimit(1)
            }
            .width(min: 110, ideal: 160)
            TableColumn(String(localized: "Target"), value: \.targetName) { record in
                VStack(alignment: .leading, spacing: 0) {
                    Text(record.targetName).lineLimit(1)
                    Text(record.targetAddress).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .width(min: 120, ideal: 170)
            TableColumn(String(localized: "Method"), value: \.methodDescription) { record in
                Text(record.methodDescription).lineLimit(1).foregroundStyle(.secondary)
            }
            .width(min: 120, ideal: 200)
            TableColumn(String(localized: "Interface"), value: \.connectionTypeRaw) { record in
                Label(record.interfaceName.isEmpty ? record.connectionType.title : "\(record.connectionType.title) (\(record.interfaceName))",
                      systemImage: record.connectionType.symbolName)
                    .lineLimit(1)
            }
            .width(min: 90, ideal: 130)
            TableColumn(String(localized: "Ø Speed"), value: \.sortableSpeed) { record in
                HStack(spacing: 6) {
                    if let down = record.avgDownloadBps {
                        Text("↓ \(Formatters.throughput(down, unit: settings.throughputUnit, preferBytes: settings.preferBytes || record.kind == .fileTransfer))")
                            .foregroundStyle(Theme.download)
                    }
                    if let up = record.avgUploadBps {
                        Text("↑ \(Formatters.throughput(up, unit: settings.throughputUnit, preferBytes: settings.preferBytes || record.kind == .fileTransfer))")
                            .foregroundStyle(Theme.upload)
                    }
                    if record.avgDownloadBps == nil && record.avgUploadBps == nil {
                        Text("–").foregroundStyle(.tertiary)
                    }
                }
                .monospacedDigit()
            }
            .width(min: 120, ideal: 190)
            TableColumn(String(localized: "Latency"), value: \.sortableLatency) { record in
                Text(record.latencyAvgMs.map(Formatters.milliseconds) ?? "–").monospacedDigit()
                    .foregroundStyle(record.latencyAvgMs == nil ? .tertiary : .primary)
            }
            .width(min: 60, ideal: 80)
            TableColumn(String(localized: "Loss")) { record in
                Text(Formatters.percent(record.packetLossPercent)).monospacedDigit()
                    .foregroundStyle((record.packetLossPercent ?? 0) > 0 ? Theme.loss : .secondary)
            }
            .width(min: 50, ideal: 60)
            TableColumn(String(localized: "Status"), value: \.statusRaw) { record in
                StatusBadge(text: record.status.title, symbol: nil, color: record.status == .completed ? .green : (record.status == .cancelled ? .orange : .red))
            }
            .width(min: 80, ideal: 95)
        }
        .contextMenu(forSelectionType: UUID.self) { ids in
            let chosen = records.filter { ids.contains($0.id) }
            if chosen.count == 1, let record = chosen.first {
                Button(String(localized: "Show details")) { detailRecord = record }
            }
            if chosen.count >= 2 {
                Button(String(localized: "Compare")) {
                    selection = ids
                    showCompare = true
                }
            }
            if !chosen.isEmpty {
                Divider()
                Button(String(localized: "Delete …"), role: .destructive) { recordsToDelete = chosen }
            }
        } primaryAction: { ids in
            if let id = ids.first, let record = records.first(where: { $0.id == id }) {
                detailRecord = record
            }
        }
        .onDeleteCommand {
            recordsToDelete = selectedRecords
        }
    }
}

extension MeasurementRecord {
    var sortableSpeed: Double { headlineBps ?? -1 }
    var sortableLatency: Double { latencyAvgMs ?? .greatestFiniteMagnitude }
}
