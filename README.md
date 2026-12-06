# Netfang

A native macOS app that measures speed, latency and stability in your local network.
No cloud, no telemetry, no estimated values: everything stays on your Mac.

**[Download the latest release](https://github.com/ragnaykja/Netfang/releases/latest)**
(Apple Silicon, macOS 27.2 or later, English and German)

## Install

Open the DMG and drag Netfang into *Applications*. iperf3 is included.

Releases are not notarized yet, so macOS blocks the first launch. Open
*System Settings ▸ Privacy & Security* and click *Open Anyway* next to Netfang.

## Features

- **Speed test with zero setup.** Pick a device and Netfang finds out how to measure it.
  The dashboard tests your router or NAS with one click.
- **iPerf3:** TCP/UDP, upload, download, bidirectional, parallel streams, live chart and latency under load.
- **Devices:** found via Bonjour, the ARP table or an optional subnet scan, with vendor lookup.
- **Latency and stability:** ICMP or TCP, jitter, packet loss and dropouts.
- **Long-term monitoring:** passive checks plus periodic speed tests.
- **SMB file transfer test:** real read and write throughput to a network share.
- **History:** compare results and export them as CSV, JSON or PNG.
- **Built-in iPerf3 server and setup guide:** so other devices can measure against this Mac.
  The guide covers macOS, Windows, Linux, Raspberry Pi, Docker, Synology, QNAP and TrueNAS.

## How the speed test measures

With the method set to *Automatic*, Netfang probes the device (about 3 seconds, connections only).
It then uses the most precise method available:

| Method | Needs on the device | Directions |
|---|---|---|
| **iPerf3** | a running iPerf3 server | upload, download, both, TCP/UDP |
| **SSH** | SSH enabled (user + password or key) | upload, download, both |
| **HTTP** | a web server with a large file (≥ 100 MB) | download only |

- **SSH:** Nothing is installed on the device; it only runs `cat`. Netfang sends random,
  incompressible data and turns compression off. The password goes only to the running `ssh`
  process and is optionally stored in the macOS keychain.
- **HTTP:** Netfang counts the bytes actually received and rejects compressed responses.
  Self-signed certificates are accepted only for local addresses.
- **Routers:** Many routers offer none of these methods. Netfang then says so and suggests
  alternatives instead of guessing.

Results from different methods are not directly comparable: SSH also depends on encryption speed,
and SMB on storage and protocol.

## Build from source

Requires Xcode 27 (Swift 6). Open `Netfang.xcodeproj` and run the **Netfang** scheme.
Or from the command line:

```bash
swift test
```

- **iperf3:** The app looks for iperf3 in its bundle, then in Homebrew/MacPorts paths.
  `Scripts/build-iperf3.sh` builds a static arm64 binary into `Vendor/iperf3/`, and the Xcode
  build embeds it.
- **Release DMG:** `Scripts/make-release.sh` builds the DMG and a SHA-256 checksum into `build/`.
  If `NETFANG_SIGN_IDENTITY`, `NETFANG_TEAM_ID` and `NETFANG_NOTARY_PROFILE` are set, it also
  signs with a Developer ID and notarizes.

The app is not sandboxed because it runs iperf3, opens ICMP sockets and reads the ARP table.
It never needs administrator rights.

Design notes: [docs/IMPLEMENTATION_PLAN.md](docs/IMPLEMENTATION_PLAN.md)

## Privacy

Netfang makes no connections outside your local network. Measurements and SSH host keys are stored
in `~/Library/Application Support/Netfang/`; passwords are kept only in the macOS keychain.

## Licenses

iperf3 is © ESnet / Lawrence Berkeley National Laboratory, BSD 3-Clause. Its license ships
inside the app bundle.
