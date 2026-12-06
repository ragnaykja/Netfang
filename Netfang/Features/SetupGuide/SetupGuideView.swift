import SwiftData
import SwiftUI

/// Assistant for setting up an iperf3 server on another device.
struct SetupGuideView: View {
    @Environment(AppEnvironment.self) private var environment
    @Query(sort: \NetworkDevice.name) private var devices: [NetworkDevice]

    @State private var platform: SetupPlatform = .linux
    @State private var host = ""
    @State private var port = 5201
    @State private var checkResult: IPerfServerStatus?
    @State private var isChecking = false

    var body: some View {
        PageScrollView {
            MessageBanner(
                style: .info,
                title: String(localized: "iPerf3 server on the target device"),
                message: String(localized: "For speed tests, iperf3 must run in server mode on the device you measure against. Netfang does not install software on other devices – follow the instructions for your platform and then check the connection.")
            )

            Card(String(localized: "1. Choose platform"), symbol: "square.grid.2x2") {
                EmptyView()
            } content: {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 10)], spacing: 10) {
                    ForEach(SetupPlatform.allCases) { item in
                        Button {
                            withAnimation(.snappy) { platform = item }
                        } label: {
                            VStack(spacing: 6) {
                                Image(systemName: item.symbolName).font(.title2)
                                Text(item.title).font(.callout)
                            }
                            .frame(maxWidth: .infinity, minHeight: 64)
                            .background(RoundedRectangle(cornerRadius: 10).fill(platform == item ? Color.accentColor.opacity(0.18) : Color.clear))
                            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(platform == item ? Color.accentColor : Color(nsColor: .separatorColor), lineWidth: platform == item ? 1.5 : 0.5))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Card(String(localized: "2. Set up the server – \(platform.title)"), symbol: platform.symbolName) {
                HStack {
                    Text(String(localized: "Port"))
                    TextField("", value: $port, format: .number.grouping(.never))
                        .frame(width: 70)
                        .textFieldStyle(.roundedBorder)
                }
            } content: {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(Array(SetupInstructions.steps(for: platform, port: port).enumerated()), id: \.element.id) { index, step in
                        HStack(alignment: .top, spacing: 10) {
                            Text("\(index + 1)")
                                .font(.callout.weight(.bold))
                                .frame(width: 22, height: 22)
                                .background(Circle().fill(Color.accentColor.opacity(0.15)))
                            VStack(alignment: .leading, spacing: 6) {
                                Text(step.text).fixedSize(horizontal: false, vertical: true)
                                if let command = step.command {
                                    CopyableCommand(command: command)
                                }
                            }
                        }
                    }
                }
            }

            Card(String(localized: "3. Check the connection"), symbol: "checkmark.circle") {
                EmptyView()
            } content: {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        TextField(String(localized: "IP address or host name of the device"), text: $host)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 280)
                        if !devices.isEmpty {
                            Menu(String(localized: "From devices")) {
                                ForEach(devices) { device in
                                    Button("\(device.name) (\(device.address))") {
                                        host = device.address
                                        port = device.iperfPort
                                    }
                                }
                            }
                            .fixedSize()
                        }
                        Button {
                            Task { await check() }
                        } label: {
                            if isChecking {
                                ProgressView().controlSize(.small)
                            } else {
                                Text(String(localized: "Check"))
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(host.trimmingCharacters(in: .whitespaces).isEmpty || isChecking)
                    }
                    if let checkResult {
                        if checkResult == .ready {
                            MessageBanner(style: .success, title: String(localized: "iPerf3 server reachable"),
                                          message: String(localized: "\(host):\(String(port)) answers – you can start a speed test now."),
                                          actionTitle: String(localized: "Speed test")) {
                                environment.speedTest.selectedDeviceID = devices.first { $0.address == host }?.id
                                if environment.speedTest.selectedDeviceID == nil {
                                    environment.speedTest.adHocHost = host
                                    environment.speedTest.configuration.port = port
                                }
                                environment.selection = .speedTest
                            }
                        } else {
                            MessageBanner(style: checkResult == .busy ? .warning : .error, title: checkResult.title,
                                          message: SpeedTestViewModel.message(for: checkResult, host: host, port: port))
                        }
                    }
                }
            }
        }
        .navigationTitle(String(localized: "Setup Assistant"))
        .onAppear {
            port = environment.settings.defaultPort
            if let pending = environment.setupGuideHost {
                host = pending
                environment.setupGuideHost = nil
                if let device = devices.first(where: { $0.address == pending }) {
                    port = device.iperfPort
                    platform = suggestedPlatform(for: device.deviceType)
                }
            }
        }
    }

    private func suggestedPlatform(for type: DeviceType) -> SetupPlatform {
        switch type {
        case .mac, .laptop: .macOS
        case .windowsPC: .windows
        case .raspberryPi: .raspberryPi
        case .nas: .docker
        default: .linux
        }
    }

    private func check() async {
        isChecking = true
        checkResult = await environment.iperfProbe.probe(host: host.trimmingCharacters(in: .whitespaces), port: port, timeout: .seconds(4))
        isChecking = false
    }
}
