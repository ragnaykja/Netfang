import SwiftUI

/// Sheet to add a device manually or edit an existing one.
struct DeviceEditorView: View {
    var device: NetworkDevice?
    @Environment(AppEnvironment.self) private var environment
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var address = ""
    @State private var port = 5201
    @State private var type: DeviceType = .other
    @State private var symbol: String?
    @State private var description = ""
    @State private var isFavorite = false

    static let symbolChoices = [
        "desktopcomputer", "laptopcomputer", "macmini", "macpro.gen3", "pc", "server.rack", "externaldrive.connected.to.line.below",
        "cpu", "memorychip", "wifi.router", "antenna.radiowaves.left.and.right", "rectangle.connected.to.line.below",
        "printer", "tv", "hifispeaker", "iphone", "ipad", "homekit", "lightbulb", "camera", "gamecontroller", "network",
        "cloud", "shippingbox", "cube", "building.2", "house",
    ]

    private var isValid: Bool {
        !address.trimmingCharacters(in: .whitespaces).isEmpty && (1...65535).contains(port)
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField(String(localized: "Name"), text: $name, prompt: Text(String(localized: "e.g. NAS in the basement")))
                    TextField(String(localized: "IP address or host name"), text: $address, prompt: Text("192.168.1.10 / nas.local"))
                    TextField(String(localized: "iPerf3 port"), value: $port, format: .number.grouping(.never))
                }
                Section {
                    Picker(String(localized: "Device type"), selection: $type) {
                        ForEach(DeviceType.allCases) { type in
                            Label(type.title, systemImage: type.defaultSymbol).tag(type)
                        }
                    }
                    LabeledContent(String(localized: "Symbol")) {
                        LazyVGrid(columns: Array(repeating: GridItem(.fixed(30), spacing: 6), count: 9), spacing: 6) {
                            ForEach(Self.symbolChoices, id: \.self) { choice in
                                let selected = (symbol ?? type.defaultSymbol) == choice
                                Button {
                                    symbol = choice == type.defaultSymbol ? nil : choice
                                } label: {
                                    Image(systemName: choice)
                                        .frame(width: 28, height: 28)
                                        .background(RoundedRectangle(cornerRadius: 6).fill(selected ? Color.accentColor.opacity(0.25) : Color.clear))
                                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(selected ? Color.accentColor : Color.clear))
                                }
                                .buttonStyle(.plain)
                                .help(choice)
                            }
                        }
                    }
                    Toggle(String(localized: "Favorite"), isOn: $isFavorite)
                }
                Section(String(localized: "Description")) {
                    TextEditor(text: $description)
                        .frame(height: 60)
                        .font(.body)
                }
            }
            .formStyle(.grouped)

            HStack {
                if device == nil {
                    Text(String(localized: "Reachability and iPerf3 server are checked after saving."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(String(localized: "Cancel"), role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(device == nil ? String(localized: "Add") : String(localized: "Save")) { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!isValid)
            }
            .padding()
        }
        .frame(width: 520, height: 560)
        .onAppear(perform: load)
    }

    private func load() {
        port = environment.settings.defaultPort
        guard let device else { return }
        name = device.name
        address = device.address
        port = device.iperfPort
        type = device.deviceType
        symbol = device.customSymbol
        description = device.userDescription
        isFavorite = device.isFavorite
    }

    private func save() {
        if let device {
            let addressChanged = device.address != address
            device.name = name.isEmpty ? address : name
            device.address = address.trimmingCharacters(in: .whitespaces)
            device.iperfPort = port
            device.deviceType = type
            device.customSymbol = symbol
            device.userDescription = description
            device.isFavorite = isFavorite
            environment.store.save()
            if addressChanged { environment.devices.check(device) }
        } else {
            let created = environment.devices.addDevice(name: name, address: address, type: type, port: port, description: description, symbol: symbol)
            created?.isFavorite = isFavorite
            environment.store.save()
        }
        dismiss()
    }
}
