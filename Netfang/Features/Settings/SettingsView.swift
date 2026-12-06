import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(AppSettings.self) private var settings
    @State private var executable: IPerfExecutable?
    @State private var locateError: String?
    @State private var vendorCount = VendorDatabase.shared.importedCount
    @State private var vendorMessage: String?
    @State private var confirmDeleteHistory = false

    var body: some View {
        @Bindable var settings = settings
        Form {
            Section(String(localized: "Measurement")) {
                Picker(String(localized: "Default profile"), selection: $settings.defaultProfile) {
                    ForEach(TestProfile.allCases) { Text("\($0.title) (\($0.durationLabel))").tag($0) }
                }
                TextField(String(localized: "Default iPerf3 port"), value: $settings.defaultPort, format: .number.grouping(.never))
                Stepper(value: $settings.omitSeconds, in: 0...30) {
                    LabeledContent(String(localized: "Omit start phase"), value: "\(settings.omitSeconds) s")
                }
                Picker(String(localized: "Latency method"), selection: $settings.pingMethod) {
                    ForEach(PingMethod.allCases) { Text($0.title).tag($0) }
                }
                Toggle(String(localized: "Measure latency during speed tests"), isOn: $settings.measureLatencyDuringTests)
                Toggle(String(localized: "Save results automatically"), isOn: $settings.autoSaveResults)
            }

            Section(String(localized: "Display")) {
                Picker(String(localized: "Unit"), selection: $settings.throughputUnit) {
                    ForEach(ThroughputUnit.allCases) { Text($0.symbol).tag($0) }
                }
                if settings.throughputUnit == .automatic {
                    Toggle(String(localized: "Prefer bytes (MB/s) over bits (Mbit/s)"), isOn: $settings.preferBytes)
                }
                Slider(value: $settings.dipThresholdPercent, in: 10...80, step: 5) {
                    Text(String(localized: "Speed drop threshold: \(Int(settings.dipThresholdPercent)) %"))
                }
                Stepper(value: $settings.movingAverageWindow, in: 2...30) {
                    LabeledContent(String(localized: "Moving average window"), value: String(localized: "\(settings.movingAverageWindow) points"))
                }
                Text(String(localized: "All units are decimal (1 Mbit/s = 1,000,000 bit/s), like iperf3. The moving average is an optional extra line – measured values are never smoothed."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section(String(localized: "Device discovery")) {
                Toggle(String(localized: "Limited subnet scan"), isOn: $settings.subnetScanEnabled)
                if settings.subnetScanEnabled {
                    Picker(String(localized: "Maximum addresses"), selection: $settings.subnetScanLimit) {
                        ForEach([254, 512, 1024], id: \.self) { Text("\($0)").tag($0) }
                    }
                }
                Text(String(localized: "Bonjour/mDNS and the ARP table are always used. The subnet scan additionally sends one ICMP echo to every address of the local subnet so that devices without Bonjour are found."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                LabeledContent(String(localized: "Vendor database")) {
                    VStack(alignment: .trailing, spacing: 4) {
                        Text(vendorCount > 0 ? String(localized: "IEEE registry: \(vendorCount) entries") : String(localized: "Built-in table (\(VendorDatabase.curated.count) entries)"))
                            .foregroundStyle(.secondary)
                        HStack {
                            Button(String(localized: "Import oui.csv …")) { importVendors() }
                            if vendorCount > 0 {
                                Button(String(localized: "Remove")) {
                                    VendorDatabase.shared.removeImported()
                                    vendorCount = 0
                                }
                            }
                        }
                    }
                }
                if let vendorMessage {
                    Text(vendorMessage).font(.caption).foregroundStyle(.secondary)
                }
            }

            Section("iperf3") {
                LabeledContent(String(localized: "In use")) {
                    if let executable {
                        VStack(alignment: .trailing, spacing: 2) {
                            Text("iperf \(executable.version?.description ?? "?") – \(executable.source.title)")
                            Text(executable.url.path).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    } else if let locateError {
                        Text(locateError).foregroundStyle(.red).multilineTextAlignment(.trailing)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
                HStack {
                    TextField(String(localized: "Custom path (optional)"), text: $settings.iperfCustomPath, prompt: Text("/opt/homebrew/bin/iperf3"))
                    Button(String(localized: "Choose …")) { chooseExecutable() }
                }
                Text(String(localized: "Netfang uses its bundled iperf3 (BSD license) by default; if none is bundled, a system installation such as Homebrew. iperf3 3.17 or newer is required."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section(String(localized: "Data")) {
                LabeledContent(String(localized: "Storage location")) {
                    Button(String(localized: "Show in Finder")) {
                        NSWorkspace.shared.activateFileViewerSelecting([URL.applicationSupportDirectory.appending(path: "Netfang")])
                    }
                }
                Button(String(localized: "Delete all results …"), role: .destructive) { confirmDeleteHistory = true }
                Text(String(localized: "All data stays on this Mac. Netfang uses no cloud services and no telemetry."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task(id: settings.iperfCustomPath) { await locate() }
        .confirmationDialog(String(localized: "Delete all saved results?"), isPresented: $confirmDeleteHistory) {
            Button(String(localized: "Delete all"), role: .destructive) { environment.store.deleteAllRecords() }
        } message: {
            Text(String(localized: "Devices are kept. This cannot be undone."))
        }
    }

    private func locate() async {
        executable = nil
        locateError = nil
        do {
            executable = try await environment.iperfClient.locateExecutable()
        } catch {
            locateError = error.localizedDescription
        }
    }

    private func chooseExecutable() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(filePath: "/opt/homebrew/bin")
        if panel.runModal() == .OK, let url = panel.url {
            settings.iperfCustomPath = url.path
        }
    }

    private func importVendors() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.commaSeparatedText, .plainText]
        panel.message = String(localized: "Choose the IEEE MA-L registry (oui.csv) you downloaded from standards-oui.ieee.org.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            vendorCount = try VendorDatabase.shared.importIEEECSV(from: url)
            vendorMessage = String(localized: "\(vendorCount) manufacturers imported.")
        } catch {
            vendorMessage = String(localized: "Import failed: \(error.localizedDescription)")
        }
    }
}
