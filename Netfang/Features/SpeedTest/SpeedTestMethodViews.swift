import SwiftUI

/// Shows which measurement methods the selected device offers and which one will be used.
struct MethodAvailabilityRow: View {
    var model: SpeedTestViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if model.isDetecting {
                    ProgressView().controlSize(.small)
                    Text(String(localized: "Checking which methods the device offers …"))
                        .foregroundStyle(.secondary)
                } else if let availability = model.availability {
                    chip("iPerf3", ok: availability.iperf == .ready, detail: availability.iperf == .ready ? nil : availability.iperf.title)
                    chip("SSH", ok: availability.hasSSH, detail: availability.sshBanner.map(Self.shortBanner))
                    chip(String(localized: "Web server"), ok: availability.hasWeb,
                         detail: availability.hasWeb ? availability.webPorts.map(String.init).joined(separator: ", ") : nil)
                    Button {
                        model.scheduleDetection()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .help(String(localized: "Check again"))
                    .disabled(model.isBusy)
                } else {
                    Text(String(localized: "Choose a device – Netfang then checks how the speed can be measured."))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .font(.callout)

            if let hint = hint {
                Label(hint.text, systemImage: hint.symbol)
                    .font(.caption)
                    .foregroundStyle(hint.isProblem ? AnyShapeStyle(Theme.warning) : AnyShapeStyle(.secondary))
            }
        }
    }

    private var hint: (text: String, symbol: String, isProblem: Bool)? {
        guard let availability = model.availability, !model.isDetecting else {
            return model.availability == nil ? (model.method.explanation, model.method.symbolName, false) : nil
        }
        switch model.method {
        case .automatic:
            switch availability.recommended {
            case .iperf3: return (String(localized: "iPerf3 server found – the most precise method is used."), "checkmark.circle", false)
            case .ssh: return (String(localized: "SSH found – the test uses the SSH login of the device. Enter user name and password below."), "terminal", false)
            case .http: return (String(localized: "Only a web server was found – enter the link to a large file on the device. The web interface of a router usually offers no such file; then this device cannot be measured."), "globe", false)
            default: return (String(localized: "No usable service found. Many routers offer none – the setup assistant shows how to start an iPerf3 server on a device."), "exclamationmark.triangle", true)
            }
        case .iperf3 where availability.iperf != .ready:
            return (String(localized: "No iPerf3 server found on the device."), "exclamationmark.triangle", true)
        case .ssh where !availability.hasSSH:
            return (String(localized: "SSH is not enabled on the device."), "exclamationmark.triangle", true)
        case .http where !availability.hasWeb:
            return (String(localized: "No web server found on the device."), "exclamationmark.triangle", true)
        default:
            return (model.method.explanation, model.method.symbolName, false)
        }
    }

    private func chip(_ title: String, ok: Bool, detail: String?) -> some View {
        HStack(spacing: 4) {
            Image(systemName: ok ? "checkmark.circle.fill" : "xmark.circle")
                .foregroundStyle(ok ? .green : .secondary)
            Text(title)
            if let detail {
                Text(detail).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(.quaternary.opacity(0.5), in: Capsule())
    }

    /// "SSH-2.0-OpenSSH_9.6p1 Ubuntu-3" → "OpenSSH_9.6p1"
    nonisolated static func shortBanner(_ banner: String) -> String {
        let parts = banner.split(separator: "-", maxSplits: 2)
        guard parts.count == 3 else { return banner }
        return String(parts[2].split(separator: " ").first ?? parts[2])
    }
}

/// User name and password for the SSH test.
struct SSHLoginRow: View {
    @Bindable var model: SpeedTestViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Label(String(localized: "SSH login"), systemImage: "person.badge.key")
                    .font(.callout.weight(.medium))
                TextField(String(localized: "User name"), text: $model.sshUser, prompt: Text(String(localized: "e.g. admin or pi")))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 170)
                    .textContentType(.username)
                SecureField(String(localized: "Password"), text: $model.sshPassword, prompt: Text(String(localized: "Password (optional with SSH key)")))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 280)
                    .textContentType(.password)
                Toggle(String(localized: "Remember in keychain"), isOn: $model.rememberSSHPassword)
                    .toggleStyle(.checkbox)
                    .disabled(model.selectedDeviceID == nil)
                    .help(model.selectedDeviceID == nil
                          ? String(localized: "Only available for saved devices.")
                          : String(localized: "Stores the password in the macOS keychain of this Mac."))
                Spacer(minLength: 0)
            }
            Text(String(localized: "Netfang only runs \"cat\" on the device to send and receive test data – nothing is installed or changed. SSH must be enabled on the device (Synology: Control Panel ▸ Terminal & SNMP; QNAP: Control Panel ▸ Network & File Services ▸ Telnet/SSH; Raspberry Pi: raspi-config ▸ Interface Options ▸ SSH)."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

/// Download link for the HTTP test.
struct HTTPLinkRow: View {
    @Bindable var model: SpeedTestViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Label(String(localized: "Download link"), systemImage: "link")
                    .font(.callout.weight(.medium))
                TextField(String(localized: "Link"), text: $model.httpURL, prompt: Text("http://nas.local/video.mp4"))
                    .textFieldStyle(.roundedBorder)
                    .frame(minWidth: 320, maxWidth: 520)
                Spacer(minLength: 0)
            }
            Text(String(localized: "Link to a large file on the device (at least 100 MB, ideally a video or ZIP file), e.g. from a shared folder or media server. The file is only read and discarded, nothing is saved. Measures the download direction only."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}
