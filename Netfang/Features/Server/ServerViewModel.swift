import Foundation
import Observation

/// An incoming test against the integrated server.
struct ServerSession: Identifiable, Hashable {
    let id = UUID()
    var startedAt: Date
    var remoteHost: String
    var remotePort: Int?
    var transport: TransportProtocol
    var streams: Int
    var duration: Int?
    /// Direction from the client's point of view.
    var clientDirection: TransferDirection
    var currentBps: Double?
    var receivedBps: Double?
    var sentBps: Double?
    var finishedAt: Date?
    var points: [ThroughputPoint] = []
}

struct ServerLogEntry: Identifiable, Hashable {
    enum Level { case info, warning, error }
    let id = UUID()
    var date: Date
    var level: Level
    var message: String
}

@MainActor
@Observable
final class ServerViewModel {
    var port: Int
    var interfaceName: String?
    var advertiseBonjour: Bool

    private(set) var isRunning = false
    private(set) var isStarting = false
    private(set) var activeSession: ServerSession?
    private(set) var sessions: [ServerSession] = []
    private(set) var log: [ServerLogEntry] = []
    private(set) var executable: IPerfExecutable?
    private(set) var errorMessage: String?
    private(set) var listeningPort: Int?
    private(set) var boundAddress: String?

    @ObservationIgnored private weak var environment: AppEnvironment?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private let advertiser = BonjourAdvertiser()

    init(environment: AppEnvironment) {
        self.environment = environment
        port = environment.settings.serverPort
        advertiseBonjour = environment.settings.serverAdvertiseBonjour
    }

    /// Local addresses other devices can use to reach this server.
    var reachableAddresses: [(interface: InterfaceDetails, address: String)] {
        guard let environment else { return [] }
        let interfaces = environment.network.activeInterfaces.filter { interfaceName == nil || $0.name == interfaceName }
        return interfaces.flatMap { interface in
            interface.ipv4.map { (interface, $0.address) } + interface.ipv6.filter { !$0.isLinkLocal }.prefix(1).map { (interface, $0.address) }
        }
    }

    func commands(for address: String) -> [(title: String, command: String)] {
        let host = address.contains(":") ? address : address
        let p = listeningPort ?? port
        let portPart = p == 5201 ? "" : " -p \(p)"
        return [
            (String(localized: "Upload to this Mac"), "iperf3 -c \(host)\(portPart) -t 10"),
            (String(localized: "Download from this Mac"), "iperf3 -c \(host)\(portPart) -t 10 -R"),
            (String(localized: "Bidirectional"), "iperf3 -c \(host)\(portPart) -t 10 --bidir"),
            (String(localized: "4 parallel streams"), "iperf3 -c \(host)\(portPart) -t 10 -P 4"),
            (String(localized: "UDP 500 Mbit/s"), "iperf3 -c \(host)\(portPart) -t 10 -u -b 500M"),
            (String(localized: "Windows (PowerShell)"), ".\\iperf3.exe -c \(host)\(portPart) -t 10"),
        ]
    }

    func start() {
        guard !isRunning, !isStarting, let environment else { return }
        guard (1...65535).contains(port) else {
            errorMessage = String(localized: "The port must be between 1 and 65535.")
            return
        }
        isStarting = true
        errorMessage = nil
        environment.settings.serverPort = port
        environment.settings.serverAdvertiseBonjour = advertiseBonjour
        let bind = interfaceName.flatMap { environment.network.interface(named: $0)?.preferredAddress }
        boundAddress = bind
        let port = self.port
        task = Task { [weak self] in
            do {
                let stream = try await environment.iperfServer.start(port: port, bindAddress: bind)
                for await event in stream {
                    guard let self else { break }
                    self.handle(event)
                }
            } catch {
                self?.errorMessage = error.localizedDescription
                self?.append(.error, error.localizedDescription)
            }
            self?.didStop()
        }
    }

    func stop() {
        guard isRunning || isStarting else { return }
        environment?.iperfServer.stop()
        task?.cancel()
        didStop()
    }

    func clearLog() {
        log.removeAll()
        sessions.removeAll()
    }

    private func didStop() {
        if isRunning {
            append(.info, String(localized: "Server stopped"))
        }
        isRunning = false
        isStarting = false
        listeningPort = nil
        activeSession = nil
        advertiser.stop()
    }

    private func handle(_ event: IPerfServerEvent) {
        switch event {
        case .listening(let port, let executable):
            isStarting = false
            isRunning = true
            listeningPort = port
            self.executable = executable
            append(.info, String(localized: "Server listening on port \(String(port)) (iperf3 \(executable.version?.description ?? "?"))"))
            if advertiseBonjour {
                advertiser.advertise(name: "Netfang – \(LocalHost.computerName)", port: port)
            }
        case .testStarted(let info):
            // On the server, "reverse" means the server sends → the client downloads.
            let direction: TransferDirection = info.bidirectional ? .bidirectional : (info.reverse ? .download : .upload)
            let session = ServerSession(
                startedAt: .now,
                remoteHost: info.remoteHost ?? "?",
                remotePort: info.remotePort,
                transport: info.transport,
                streams: info.streams,
                duration: info.duration,
                clientDirection: direction
            )
            activeSession = session
            append(.info, String(localized: "Incoming test from \(session.remoteHost): \(info.transport.title), \(direction.title), \(info.streams) stream(s)"))
        case .interval(let interval):
            guard var session = activeSession else { return }
            // From the client's view: what the server receives is the client's upload.
            let point = ThroughputPoint(t: interval.end, duration: interval.seconds, uploadBps: interval.receiving?.bitsPerSecond, downloadBps: interval.sending?.bitsPerSecond)
            session.points.append(point)
            session.currentBps = interval.receiving?.bitsPerSecond ?? interval.sending?.bitsPerSecond
            activeSession = session
        case .testFinished(let summary):
            guard var session = activeSession else { return }
            session.finishedAt = .now
            session.receivedBps = summary.receiving?.bitsPerSecond
            session.sentBps = summary.sending?.bitsPerSecond
            sessions.insert(session, at: 0)
            activeSession = nil
            var parts: [String] = []
            if let up = session.receivedBps, up > 0 { parts.append(String(localized: "client upload \(Formatters.throughput(up))")) }
            if let down = session.sentBps, down > 0 { parts.append(String(localized: "client download \(Formatters.throughput(down))")) }
            append(.info, String(localized: "Test from \(session.remoteHost) finished: \(parts.joined(separator: ", "))"))
        case .error(let message):
            // Aborted parameter exchanges (e.g. reachability probes) are not worth an error.
            let level: ServerLogEntry.Level = message.contains("parameters") || message.contains("cookie") ? .warning : .error
            append(level, message)
            if var session = activeSession {
                session.finishedAt = .now
                sessions.insert(session, at: 0)
                activeSession = nil
            }
        case .diagnostic(let text):
            append(.warning, text)
        case .stopped(let status):
            if status != 0 && status != 15 && isRunning {
                append(.error, String(localized: "iperf3 exited with status \(status)"))
            }
            if status != 0, !isRunning {
                errorMessage = log.last(where: { $0.level == .error })?.message ?? String(localized: "The server could not be started (status \(status)). Is the port already in use?")
            }
        }
    }

    private func append(_ level: ServerLogEntry.Level, _ message: String) {
        log.insert(ServerLogEntry(date: .now, level: level, message: message), at: 0)
        if log.count > 500 { log.removeLast(log.count - 500) }
    }
}
