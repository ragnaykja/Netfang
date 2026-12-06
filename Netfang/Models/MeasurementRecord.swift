import Foundation
import SwiftData

/// A finished (or cancelled) measurement stored in the local history.
@Model
final class MeasurementRecord {
    @Attribute(.unique) var id: UUID
    var date: Date
    var kindRaw: String
    var title: String
    var targetName: String
    var targetAddress: String
    var targetDeviceID: UUID?
    var sourceHostName: String
    var interfaceName: String
    var interfaceDisplayName: String
    var connectionTypeRaw: String
    var methodDescription: String
    /// JSON of the configuration used (`SpeedTestConfiguration`, `FileTransferConfiguration`, …).
    var parametersJSON: String
    var statusRaw: String
    var duration: Double

    var avgUploadBps: Double?
    var avgDownloadBps: Double?
    var avgBps: Double?
    var maxBps: Double?
    var minBps: Double?

    var latencyAvgMs: Double?
    var latencyMinMs: Double?
    var latencyMaxMs: Double?
    var jitterMs: Double?
    var packetLossPercent: Double?
    var retransmits: Int?

    var errorMessages: [String]
    var notes: String

    @Attribute(.externalStorage) var samplesData: Data?
    @Attribute(.externalStorage) var latencySamplesData: Data?
    @Attribute(.externalStorage) var eventsData: Data?
    @Attribute(.externalStorage) var speedSamplesData: Data?

    init(kind: MeasurementKind, title: String, targetName: String, targetAddress: String) {
        self.id = UUID()
        self.date = .now
        self.kindRaw = kind.rawValue
        self.title = title
        self.targetName = targetName
        self.targetAddress = targetAddress
        self.targetDeviceID = nil
        self.sourceHostName = ""
        self.interfaceName = ""
        self.interfaceDisplayName = ""
        self.connectionTypeRaw = ConnectionType.unknown.rawValue
        self.methodDescription = ""
        self.parametersJSON = "{}"
        self.statusRaw = MeasurementStatus.completed.rawValue
        self.duration = 0
        self.errorMessages = []
        self.notes = ""
    }

    var kind: MeasurementKind { MeasurementKind(rawValue: kindRaw) ?? .iperf }

    var status: MeasurementStatus {
        get { MeasurementStatus(rawValue: statusRaw) ?? .completed }
        set { statusRaw = newValue.rawValue }
    }

    var connectionType: ConnectionType {
        get { ConnectionType(rawValue: connectionTypeRaw) ?? .unknown }
        set { connectionTypeRaw = newValue.rawValue }
    }

    var samples: [ThroughputPoint] {
        get { SampleCoding.decode([ThroughputPoint].self, from: samplesData) ?? [] }
        set { samplesData = SampleCoding.encode(newValue) }
    }

    var latencySamples: [LatencyPoint] {
        get { SampleCoding.decode([LatencyPoint].self, from: latencySamplesData) ?? [] }
        set { latencySamplesData = SampleCoding.encode(newValue) }
    }

    var events: [MonitoringEvent] {
        get { SampleCoding.decode([MonitoringEvent].self, from: eventsData) ?? [] }
        set { eventsData = SampleCoding.encode(newValue) }
    }

    var speedSamples: [MonitoringSpeedSample] {
        get { SampleCoding.decode([MonitoringSpeedSample].self, from: speedSamplesData) ?? [] }
        set { speedSamplesData = SampleCoding.encode(newValue) }
    }

    /// Single headline value used for sorting and lists.
    var headlineBps: Double? { avgDownloadBps ?? avgUploadBps ?? avgBps }

    /// Sample series label for this record kind.
    func seriesTitle(_ series: ThroughputSeries) -> String { series.title(for: kind) }

    /// Applies the network context in which a measurement was taken.
    func apply(context: MeasurementContext) {
        sourceHostName = context.sourceHostName
        interfaceName = context.interfaceName
        interfaceDisplayName = context.interfaceDisplayName
        connectionType = context.connectionType
    }
}

/// Snapshot of the local side of a measurement.
struct MeasurementContext: Sendable, Hashable {
    var sourceHostName: String
    var interfaceName: String
    var interfaceDisplayName: String
    var connectionType: ConnectionType

    static let unknown = MeasurementContext(
        sourceHostName: LocalHost.computerName,
        interfaceName: "",
        interfaceDisplayName: "",
        connectionType: .unknown
    )
}
