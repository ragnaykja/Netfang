import Foundation
import Observation

enum SettingsKey {
    static let iperfCustomPath = "iperfCustomPath"
    static let defaultPort = "defaultPort"
    static let defaultProfile = "defaultProfile"
    static let throughputUnit = "throughputUnit"
    static let preferBytes = "preferBytes"
    static let pingMethod = "pingMethod"
    static let dipThresholdPercent = "dipThresholdPercent"
    static let autoSaveResults = "autoSaveResults"
    static let measureLatencyDuringTests = "measureLatencyDuringTests"
    static let movingAverageWindow = "movingAverageWindow"
    static let subnetScanEnabled = "subnetScanEnabled"
    static let subnetScanLimit = "subnetScanLimit"
    static let dashboardTargetID = "dashboardTargetID"
    static let serverPort = "serverPort"
    static let serverAdvertiseBonjour = "serverAdvertiseBonjour"
    static let omitSeconds = "omitSeconds"
}

/// User preferences, persisted in `UserDefaults`.
@MainActor
@Observable
final class AppSettings {
    private let defaults: UserDefaults

    var iperfCustomPath: String { didSet { defaults.set(iperfCustomPath, forKey: SettingsKey.iperfCustomPath) } }
    var defaultPort: Int { didSet { defaults.set(defaultPort, forKey: SettingsKey.defaultPort) } }
    var defaultProfile: TestProfile { didSet { defaults.set(defaultProfile.rawValue, forKey: SettingsKey.defaultProfile) } }
    var throughputUnit: ThroughputUnit { didSet { defaults.set(throughputUnit.rawValue, forKey: SettingsKey.throughputUnit) } }
    /// When the unit is automatic: prefer byte-based units (MB/s) over bit-based (Mbit/s).
    var preferBytes: Bool { didSet { defaults.set(preferBytes, forKey: SettingsKey.preferBytes) } }
    var pingMethod: PingMethod { didSet { defaults.set(pingMethod.rawValue, forKey: SettingsKey.pingMethod) } }
    var dipThresholdPercent: Double { didSet { defaults.set(dipThresholdPercent, forKey: SettingsKey.dipThresholdPercent) } }
    var autoSaveResults: Bool { didSet { defaults.set(autoSaveResults, forKey: SettingsKey.autoSaveResults) } }
    var measureLatencyDuringTests: Bool { didSet { defaults.set(measureLatencyDuringTests, forKey: SettingsKey.measureLatencyDuringTests) } }
    var movingAverageWindow: Int { didSet { defaults.set(movingAverageWindow, forKey: SettingsKey.movingAverageWindow) } }
    var subnetScanEnabled: Bool { didSet { defaults.set(subnetScanEnabled, forKey: SettingsKey.subnetScanEnabled) } }
    var subnetScanLimit: Int { didSet { defaults.set(subnetScanLimit, forKey: SettingsKey.subnetScanLimit) } }
    var dashboardTargetID: String { didSet { defaults.set(dashboardTargetID, forKey: SettingsKey.dashboardTargetID) } }
    var serverPort: Int { didSet { defaults.set(serverPort, forKey: SettingsKey.serverPort) } }
    var serverAdvertiseBonjour: Bool { didSet { defaults.set(serverAdvertiseBonjour, forKey: SettingsKey.serverAdvertiseBonjour) } }
    var omitSeconds: Int { didSet { defaults.set(omitSeconds, forKey: SettingsKey.omitSeconds) } }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [
            SettingsKey.defaultPort: 5201,
            SettingsKey.defaultProfile: TestProfile.quick.rawValue,
            SettingsKey.throughputUnit: ThroughputUnit.automatic.rawValue,
            SettingsKey.preferBytes: false,
            SettingsKey.pingMethod: PingMethod.icmp.rawValue,
            SettingsKey.dipThresholdPercent: 30.0,
            SettingsKey.autoSaveResults: true,
            SettingsKey.measureLatencyDuringTests: true,
            SettingsKey.movingAverageWindow: 5,
            SettingsKey.subnetScanEnabled: false,
            SettingsKey.subnetScanLimit: 512,
            SettingsKey.serverPort: 5201,
            SettingsKey.serverAdvertiseBonjour: true,
            SettingsKey.omitSeconds: 0,
        ])
        iperfCustomPath = defaults.string(forKey: SettingsKey.iperfCustomPath) ?? ""
        defaultPort = defaults.integer(forKey: SettingsKey.defaultPort)
        defaultProfile = TestProfile(rawValue: defaults.string(forKey: SettingsKey.defaultProfile) ?? "") ?? .quick
        throughputUnit = ThroughputUnit(rawValue: defaults.string(forKey: SettingsKey.throughputUnit) ?? "") ?? .automatic
        preferBytes = defaults.bool(forKey: SettingsKey.preferBytes)
        pingMethod = PingMethod(rawValue: defaults.string(forKey: SettingsKey.pingMethod) ?? "") ?? .icmp
        dipThresholdPercent = defaults.double(forKey: SettingsKey.dipThresholdPercent)
        autoSaveResults = defaults.bool(forKey: SettingsKey.autoSaveResults)
        measureLatencyDuringTests = defaults.bool(forKey: SettingsKey.measureLatencyDuringTests)
        movingAverageWindow = defaults.integer(forKey: SettingsKey.movingAverageWindow)
        subnetScanEnabled = defaults.bool(forKey: SettingsKey.subnetScanEnabled)
        subnetScanLimit = defaults.integer(forKey: SettingsKey.subnetScanLimit)
        dashboardTargetID = defaults.string(forKey: SettingsKey.dashboardTargetID) ?? ""
        serverPort = defaults.integer(forKey: SettingsKey.serverPort)
        serverAdvertiseBonjour = defaults.bool(forKey: SettingsKey.serverAdvertiseBonjour)
        omitSeconds = defaults.integer(forKey: SettingsKey.omitSeconds)
    }
}
