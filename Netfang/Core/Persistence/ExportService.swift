import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// Exports measurements as CSV, JSON or PNG.
enum ExportService {
    // MARK: Model

    struct ExportedMeasurement: Codable {
        var id: UUID
        var date: Date
        var kind: String
        var title: String
        var status: String
        var target: String
        var targetAddress: String
        var sourceHost: String
        var interface: String
        var connectionType: String
        var method: String
        var parameters: JSONValue?
        var durationSeconds: Double
        var averageUploadBitsPerSecond: Double?
        var averageDownloadBitsPerSecond: Double?
        var averageBitsPerSecond: Double?
        var maximumBitsPerSecond: Double?
        var minimumBitsPerSecond: Double?
        var latencyAverageMs: Double?
        var latencyMinimumMs: Double?
        var latencyMaximumMs: Double?
        var jitterMs: Double?
        var packetLossPercent: Double?
        var tcpRetransmits: Int?
        var errors: [String]
        var notes: String
        var samples: [ThroughputPoint]
        var latencySamples: [LatencyPoint]
        var events: [MonitoringEvent]
        var speedTests: [MonitoringSpeedSample]
    }

    /// Generic JSON value so stored parameters are embedded as objects, not strings.
    enum JSONValue: Codable {
        case object([String: JSONValue]), array([JSONValue]), string(String), number(Double), bool(Bool), null

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if container.decodeNil() { self = .null }
            else if let value = try? container.decode(Bool.self) { self = .bool(value) }
            else if let value = try? container.decode(Double.self) { self = .number(value) }
            else if let value = try? container.decode(String.self) { self = .string(value) }
            else if let value = try? container.decode([JSONValue].self) { self = .array(value) }
            else { self = .object(try container.decode([String: JSONValue].self)) }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .object(let value): try container.encode(value)
            case .array(let value): try container.encode(value)
            case .string(let value): try container.encode(value)
            case .number(let value): try container.encode(value)
            case .bool(let value): try container.encode(value)
            case .null: try container.encodeNil()
            }
        }
    }

    @MainActor
    static func exported(_ record: MeasurementRecord) -> ExportedMeasurement {
        ExportedMeasurement(
            id: record.id,
            date: record.date,
            kind: record.kindRaw,
            title: record.title,
            status: record.statusRaw,
            target: record.targetName,
            targetAddress: record.targetAddress,
            sourceHost: record.sourceHostName,
            interface: record.interfaceName,
            connectionType: record.connectionTypeRaw,
            method: record.methodDescription,
            parameters: try? JSONDecoder().decode(JSONValue.self, from: Data(record.parametersJSON.utf8)),
            durationSeconds: record.duration,
            averageUploadBitsPerSecond: record.avgUploadBps,
            averageDownloadBitsPerSecond: record.avgDownloadBps,
            averageBitsPerSecond: record.avgBps,
            maximumBitsPerSecond: record.maxBps,
            minimumBitsPerSecond: record.minBps,
            latencyAverageMs: record.latencyAvgMs,
            latencyMinimumMs: record.latencyMinMs,
            latencyMaximumMs: record.latencyMaxMs,
            jitterMs: record.jitterMs,
            packetLossPercent: record.packetLossPercent,
            tcpRetransmits: record.retransmits,
            errors: record.errorMessages,
            notes: record.notes,
            samples: record.samples,
            latencySamples: record.latencySamples,
            events: record.events,
            speedTests: record.speedSamples
        )
    }

    // MARK: JSON

    @MainActor
    static func json(_ records: [MeasurementRecord]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(records.map(exported))
    }

    // MARK: CSV

    /// Summary table – one row per measurement.
    @MainActor
    static func summaryCSV(_ records: [MeasurementRecord]) -> String {
        let header = [
            "id", "date", "kind", "status", "target", "target_address", "source_host", "interface", "connection_type", "method",
            "duration_s", "avg_upload_mbps", "avg_download_mbps", "avg_mbps", "max_mbps", "min_mbps",
            "latency_avg_ms", "latency_min_ms", "latency_max_ms", "jitter_ms", "packet_loss_percent", "tcp_retransmits", "errors",
        ]
        var lines = [header.joined(separator: ",")]
        let iso = ISO8601DateFormatter()
        for record in records {
            let fields: [String] = [
                record.id.uuidString, iso.string(from: record.date), record.kindRaw, record.statusRaw, record.targetName,
                record.targetAddress, record.sourceHostName, record.interfaceName, record.connectionTypeRaw, record.methodDescription,
                number(record.duration), mbps(record.avgUploadBps), mbps(record.avgDownloadBps), mbps(record.avgBps),
                mbps(record.maxBps), mbps(record.minBps), number(record.latencyAvgMs), number(record.latencyMinMs),
                number(record.latencyMaxMs), number(record.jitterMs), number(record.packetLossPercent),
                record.retransmits.map(String.init) ?? "", record.errorMessages.joined(separator: " | "),
            ]
            lines.append(fields.map(escape).joined(separator: ","))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// All individual measurement points of the given records.
    @MainActor
    static func samplesCSV(_ records: [MeasurementRecord]) -> String {
        var lines = ["measurement_id,target,kind,time_s,interval_s,upload_mbps,download_mbps,retransmits,jitter_ms,lost_percent,omitted,latency_ms"]
        for record in records {
            for point in record.samples {
                lines.append([
                    record.id.uuidString, record.targetName, record.kindRaw, number(point.t), number(point.duration),
                    mbps(point.uploadBps), mbps(point.downloadBps), point.retransmits.map(String.init) ?? "",
                    number(point.jitterMs), number(point.lostPercent), point.omitted ? "1" : "0", "",
                ].map(escape).joined(separator: ","))
            }
            for point in record.latencySamples {
                lines.append([
                    record.id.uuidString, record.targetName, "latency", number(point.t), "", "", "", "", "", "", "",
                    point.rttMs.map { number($0) } ?? "lost",
                ].map(escape).joined(separator: ","))
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func escape(_ field: String) -> String {
        if field.contains(",") || field.contains("\"") || field.contains("\n") {
            return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return field
    }

    static func number(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "" }
        return String(format: "%.6g", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    static func mbps(_ bitsPerSecond: Double?) -> String {
        number(bitsPerSecond.map { $0 / 1e6 })
    }

    // MARK: PNG

    /// Renders a SwiftUI view into PNG data.
    @MainActor
    static func png<V: View>(of view: V, size: CGSize, colorScheme: ColorScheme = .light) -> Data? {
        let content = view
            .frame(width: size.width, height: size.height)
            .padding(24)
            .background(colorScheme == .dark ? Color.black : Color.white)
            .environment(\.colorScheme, colorScheme)
        let renderer = ImageRenderer(content: content)
        renderer.scale = 2
        guard let image = renderer.nsImage,
              let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff) else { return nil }
        return bitmap.representation(using: .png, properties: [:])
    }

    // MARK: Saving

    /// Shows a save panel and writes the data.
    @MainActor
    static func save(_ data: Data, suggestedName: String, type: UTType) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [type]
        panel.nameFieldStringValue = suggestedName
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    static func fileName(prefix: String, date: Date = .now) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm"
        return "Netfang_\(prefix)_\(formatter.string(from: date))"
    }
}
