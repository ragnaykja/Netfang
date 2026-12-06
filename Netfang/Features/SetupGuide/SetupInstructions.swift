import Foundation

/// Platforms for which setup instructions exist.
enum SetupPlatform: String, CaseIterable, Identifiable {
    case macOS, windows, linux, raspberryPi, docker, synology, qnap, truenas

    var id: String { rawValue }

    var title: String {
        switch self {
        case .macOS: "macOS"
        case .windows: "Windows"
        case .linux: "Linux"
        case .raspberryPi: "Raspberry Pi"
        case .docker: "Docker"
        case .synology: "Synology NAS"
        case .qnap: "QNAP NAS"
        case .truenas: "TrueNAS"
        }
    }

    var symbolName: String {
        switch self {
        case .macOS: "desktopcomputer"
        case .windows: "pc"
        case .linux: "server.rack"
        case .raspberryPi: "cpu"
        case .docker: "shippingbox"
        case .synology, .qnap, .truenas: "externaldrive.connected.to.line.below"
        }
    }
}

/// One step of an instruction.
struct SetupStep: Identifiable {
    let id = UUID()
    var text: String
    var command: String?
}

/// Platform-specific instructions to run an iperf3 server. Netfang never installs anything on
/// other devices – these are instructions for the user.
enum SetupInstructions {
    static func steps(for platform: SetupPlatform, port: Int) -> [SetupStep] {
        let portArg = port == 5201 ? "" : " -p \(port)"
        switch platform {
        case .macOS:
            return [
                SetupStep(text: String(localized: "Easiest: install Netfang on the other Mac and start the integrated server under “iPerf3 Server”.")),
                SetupStep(text: String(localized: "Alternatively install iperf3 with Homebrew:"), command: "brew install iperf3"),
                SetupStep(text: String(localized: "Start the server (stop with Ctrl-C):"), command: "iperf3 -s\(portArg)"),
                SetupStep(text: String(localized: "If the macOS firewall is enabled, allow incoming connections for iperf3 when asked.")),
            ]
        case .windows:
            return [
                SetupStep(text: String(localized: "Download the official Windows build of iperf3 (linked from iperf.fr / github.com/esnet/iperf) or install it with winget or Chocolatey:"), command: "choco install iperf3"),
                SetupStep(text: String(localized: "Allow the port in the Windows firewall (PowerShell as administrator):"),
                          command: "New-NetFirewallRule -DisplayName \"iperf3\" -Direction Inbound -Protocol TCP -LocalPort \(port) -Action Allow\nNew-NetFirewallRule -DisplayName \"iperf3 UDP\" -Direction Inbound -Protocol UDP -LocalPort \(port) -Action Allow"),
                SetupStep(text: String(localized: "Start the server in the folder containing iperf3.exe:"), command: ".\\iperf3.exe -s\(portArg)"),
            ]
        case .linux:
            return [
                SetupStep(text: String(localized: "Install iperf3 (Debian/Ubuntu):"), command: "sudo apt update && sudo apt install -y iperf3"),
                SetupStep(text: String(localized: "Fedora/RHEL:"), command: "sudo dnf install -y iperf3"),
                SetupStep(text: String(localized: "Arch Linux:"), command: "sudo pacman -S iperf3"),
                SetupStep(text: String(localized: "Start the server in the foreground:"), command: "iperf3 -s\(portArg)"),
                SetupStep(text: String(localized: "Or permanently as a systemd service:"), command: systemdUnit(port: port)),
                SetupStep(text: String(localized: "Open the port if a firewall is active (ufw / firewalld):"),
                          command: "sudo ufw allow \(port)/tcp && sudo ufw allow \(port)/udp\n# or\nsudo firewall-cmd --permanent --add-port=\(port)/tcp --add-port=\(port)/udp && sudo firewall-cmd --reload"),
            ]
        case .raspberryPi:
            return [
                SetupStep(text: String(localized: "Install iperf3 on Raspberry Pi OS. When asked whether to start iperf3 as a daemon automatically, you may answer “Yes”:"), command: "sudo apt update && sudo apt install -y iperf3"),
                SetupStep(text: String(localized: "Start the server manually:"), command: "iperf3 -s\(portArg)"),
                SetupStep(text: String(localized: "Or permanently as a systemd service:"), command: systemdUnit(port: port)),
                SetupStep(text: String(localized: "Note: older Raspberry Pi models share USB and Ethernet bandwidth (Pi 3B+ ≈ 300 Mbit/s); the Pi 4/5 reach about 940 Mbit/s via Ethernet.")),
            ]
        case .docker:
            return [
                SetupStep(text: String(localized: "Save the following docker-compose.yml on the target system:"), command: dockerCompose(port: port)),
                SetupStep(text: String(localized: "Start the container:"), command: "docker compose up -d"),
                SetupStep(text: String(localized: "Or as a single command:"), command: "docker run -d --name iperf3-server --restart unless-stopped -p \(port):\(port)/tcp -p \(port):\(port)/udp networkstatic/iperf3 -s\(portArg)"),
                SetupStep(text: String(localized: "With “network_mode: host” Docker's NAT layer is avoided, which gives more accurate results at 10 Gbit/s.")),
            ]
        case .synology:
            return [
                SetupStep(text: String(localized: "Install “Container Manager” from the Package Center (DSM 7.2 or newer).")),
                SetupStep(text: String(localized: "Create a project under Container Manager ▸ Project ▸ Create, choose a folder and paste this docker-compose.yml:"), command: dockerCompose(port: port)),
                SetupStep(text: String(localized: "Start the project. If the DSM firewall is enabled, allow TCP and UDP port \(port).")),
                SetupStep(text: String(localized: "Alternative via SSH (if enabled), as administrator:"), command: "sudo docker run -d --name iperf3-server --restart unless-stopped --network host networkstatic/iperf3 -s\(portArg)"),
            ]
        case .qnap:
            return [
                SetupStep(text: String(localized: "Install “Container Station” from the App Center.")),
                SetupStep(text: String(localized: "Container Station ▸ Applications ▸ Create, paste this docker-compose.yml and create the application:"), command: dockerCompose(port: port)),
                SetupStep(text: String(localized: "Allow TCP and UDP port \(port) in the QTS/QuTS firewall if enabled.")),
            ]
        case .truenas:
            return [
                SetupStep(text: String(localized: "TrueNAS ships with iperf3. Open the shell (System ▸ Shell) or connect via SSH and start the server:"), command: "iperf3 -s\(portArg)"),
                SetupStep(text: String(localized: "The server runs as long as the shell session is open. To keep it running in the background:"), command: "iperf3 -s -D\(portArg)"),
                SetupStep(text: String(localized: "TrueNAS SCALE: alternatively install a custom app with the image “networkstatic/iperf3”, argument “-s” and host networking.")),
            ]
        }
    }

    static func dockerCompose(port: Int) -> String {
        """
        services:
          iperf3:
            image: networkstatic/iperf3:latest
            container_name: iperf3-server
            command: ["-s", "-p", "\(port)"]
            network_mode: host
            restart: unless-stopped
            # Without host networking use instead:
            # ports:
            #   - "\(port):\(port)/tcp"
            #   - "\(port):\(port)/udp"
        """
    }

    static func systemdUnit(port: Int) -> String {
        """
        sudo tee /etc/systemd/system/iperf3.service > /dev/null <<'EOF'
        [Unit]
        Description=iperf3 server
        After=network-online.target
        Wants=network-online.target

        [Service]
        ExecStart=/usr/bin/iperf3 -s -p \(port)
        Restart=always
        DynamicUser=yes

        [Install]
        WantedBy=multi-user.target
        EOF
        sudo systemctl daemon-reload && sudo systemctl enable --now iperf3
        """
    }
}
