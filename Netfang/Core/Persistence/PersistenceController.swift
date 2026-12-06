import Foundation
import SwiftData

/// Creates the SwiftData container. All data stays on this Mac
/// (`~/Library/Application Support/Netfang/Netfang.store`).
enum PersistenceController {
    static let schema = Schema([NetworkDevice.self, MeasurementRecord.self])

    static func makeContainer(inMemory: Bool = false) -> ModelContainer {
        let configuration: ModelConfiguration
        if inMemory {
            configuration = ModelConfiguration("Netfang", schema: schema, isStoredInMemoryOnly: true)
        } else {
            let directory = URL.applicationSupportDirectory.appending(path: "Netfang", directoryHint: .isDirectory)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            configuration = ModelConfiguration(
                "Netfang",
                schema: schema,
                url: directory.appending(path: "Netfang.store"),
                cloudKitDatabase: .none
            )
        }
        do {
            return try ModelContainer(for: schema, configurations: [configuration])
        } catch {
            // A damaged store must not prevent the app from starting; fall back to memory.
            NSLog("Netfang: could not open store (\(error)); using in-memory store")
            let fallback = ModelConfiguration("NetfangFallback", schema: schema, isStoredInMemoryOnly: true)
            return try! ModelContainer(for: schema, configurations: [fallback])
        }
    }
}

/// Convenience access to persisted data from view models (main actor).
@MainActor
final class MeasurementStore {
    let context: ModelContext

    init(context: ModelContext) {
        self.context = context
    }

    func insert(_ record: MeasurementRecord) {
        context.insert(record)
        save()
    }

    func save() {
        do {
            try context.save()
        } catch {
            NSLog("Netfang: saving failed: \(error)")
        }
    }

    func devices() -> [NetworkDevice] {
        let descriptor = FetchDescriptor<NetworkDevice>(sortBy: [SortDescriptor(\.name)])
        return (try? context.fetch(descriptor)) ?? []
    }

    func device(id: UUID?) -> NetworkDevice? {
        guard let id else { return nil }
        let descriptor = FetchDescriptor<NetworkDevice>(predicate: #Predicate { $0.id == id })
        return try? context.fetch(descriptor).first
    }

    func records(kind: MeasurementKind? = nil, limit: Int? = nil) -> [MeasurementRecord] {
        var descriptor = FetchDescriptor<MeasurementRecord>(sortBy: [SortDescriptor(\.date, order: .reverse)])
        if let kind {
            let raw = kind.rawValue
            descriptor.predicate = #Predicate { $0.kindRaw == raw }
        }
        if let limit { descriptor.fetchLimit = limit }
        return (try? context.fetch(descriptor)) ?? []
    }

    /// Records the latest successful measurement on the device.
    func noteMeasurement(deviceID: UUID?, summary: String) {
        guard let device = device(id: deviceID) else { return }
        device.lastMeasurementAt = .now
        device.lastMeasurementSummary = summary
        save()
    }

    func deleteAllRecords() {
        try? context.delete(model: MeasurementRecord.self)
        save()
    }
}
