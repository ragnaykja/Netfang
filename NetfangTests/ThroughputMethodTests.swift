import Foundation
import Testing
@testable import Netfang

/// Tests for the SSH and HTTP throughput methods and the method detection. SSH runs against a
/// fake `ssh` executable that executes the remote command locally, so no SSH server is needed.
@Suite("Throughput methods", .serialized)
struct ThroughputMethodTests {
    // MARK: Fake ssh

    /// Creates a fake `ssh` that runs its last argument with /bin/sh – like a remote shell would.
    /// With `requiredSecret` it only works if the askpass helper returns exactly that password.
    private func makeFakeSSH(requiredSecret: String? = nil, failure: String? = nil) throws -> (ssh: URL, knownHosts: URL, directory: URL) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "netfang-fake-ssh-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var script = "#!/bin/sh\nfor last; do :; done\n"
        if let failure {
            script += "printf '%s\\n' '\(failure)' >&2\nexit 255\n"
        }
        if let requiredSecret {
            script += """
            [ "$SSH_ASKPASS_REQUIRE" = force ] || { echo 'askpass not forced' >&2; exit 255; }
            secret=$("$SSH_ASKPASS")
            [ "$secret" = '\(requiredSecret)' ] || { echo 'user@host: Permission denied (publickey,password).' >&2; exit 255; }

            """
        }
        script += "exec /bin/sh -c \"$last\"\n"
        let ssh = directory.appending(path: "ssh")
        try Data(script.utf8).write(to: ssh)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ssh.path)
        return (ssh, directory.appending(path: "known_hosts"), directory)
    }

    private func collect(_ stream: AsyncThrowingStream<ThroughputTestEvent, Error>) async throws -> (samples: [ThroughputPoint], result: ThroughputResult?, infos: [String]) {
        var samples: [ThroughputPoint] = []
        var result: ThroughputResult?
        var infos: [String] = []
        for try await event in stream {
            switch event {
            case .sample(let point): samples.append(point)
            case .finished(let value): result = value
            case .info(let text): infos.append(text)
            }
        }
        return (samples, result, infos)
    }

    @Test func sshCheckReportsTheRemoteSystem() async throws {
        let fake = try makeFakeSSH()
        defer { try? FileManager.default.removeItem(at: fake.directory) }
        let service = SSHThroughputService(sshURL: fake.ssh, knownHostsURL: fake.knownHosts)
        let info = try await service.check(SSHTarget(host: "127.0.0.1", user: "tester"))
        #expect(info.system.contains("Darwin"))
    }

    @Test(arguments: [TransferDirection.download, .upload, .bidirectional])
    func sshMeasuresRealBytes(direction: TransferDirection) async throws {
        let fake = try makeFakeSSH()
        defer { try? FileManager.default.removeItem(at: fake.directory) }
        let service = SSHThroughputService(sshURL: fake.ssh, knownHostsURL: fake.knownHosts)
        let (samples, result, _) = try await collect(service.run(SSHTarget(host: "127.0.0.1", user: "tester"), direction: direction, duration: 2, interval: 0.5))
        let final = try #require(result)
        #expect(samples.count >= 3)
        #expect(final.seconds >= 2)
        if direction.includesDownload {
            #expect(final.downloadBytes > 10_000_000)
            #expect((final.downloadBps ?? 0) > 50e6)
            // The result is exactly bytes / time – no smoothing.
            #expect(abs((final.downloadBps ?? 0) - Double(final.downloadBytes) * 8 / final.seconds) / (final.downloadBps ?? 1) < 0.05)
        } else {
            #expect(final.downloadBps == nil)
        }
        if direction.includesUpload {
            #expect(final.uploadBytes > 10_000_000)
            #expect((final.uploadBps ?? 0) > 50e6)
        } else {
            #expect(final.uploadBps == nil)
        }
    }

    @Test func sshPasswordIsHandedOverViaAskpassOnly() async throws {
        let fake = try makeFakeSSH(requiredSecret: "s3cr3t pass")
        defer { try? FileManager.default.removeItem(at: fake.directory) }
        let service = SSHThroughputService(sshURL: fake.ssh, knownHostsURL: fake.knownHosts)
        _ = try await service.check(SSHTarget(host: "127.0.0.1", user: "tester", password: "s3cr3t pass"))
        await #expect(throws: SSHTestError.authenticationFailed) {
            _ = try await service.check(SSHTarget(host: "127.0.0.1", user: "tester", password: "wrong"))
        }
        // The password never appears in the arguments.
        let arguments = SSHThroughputService.arguments(for: SSHTarget(host: "nas", user: "admin", password: "s3cr3t pass"), command: "cat", knownHosts: "/k", batchMode: false)
        #expect(!arguments.joined(separator: " ").contains("s3cr3t"))
        #expect(arguments.contains("Compression=no"))
    }

    @Test func sshRunFailsWithTypedErrorWhenLoginIsRejected() async throws {
        let fake = try makeFakeSSH(failure: "admin@nas: Permission denied (publickey,password).")
        defer { try? FileManager.default.removeItem(at: fake.directory) }
        let service = SSHThroughputService(sshURL: fake.ssh, knownHostsURL: fake.knownHosts)
        await #expect(throws: SSHTestError.authenticationFailed) {
            _ = try await collect(service.run(SSHTarget(host: "127.0.0.1", user: "admin"), direction: .download, duration: 3, interval: 0.5))
        }
    }

    @Test func sshErrorClassification() {
        #expect(SSHTestError.classify(stderr: "ssh: connect to host nas port 22: Connection refused", status: 255) == .connectionRefused)
        #expect(SSHTestError.classify(stderr: "admin@nas: Permission denied (publickey).", status: 255) == .authenticationFailed)
        #expect(SSHTestError.classify(stderr: "@@@ WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED! @@@\nHost key verification failed.", status: 255) == .hostKeyChanged)
        #expect(SSHTestError.classify(stderr: "ssh: connect to host 10.0.0.9 port 22: Operation timed out", status: 255) == .timeout)
        #expect(SSHTestError.classify(stderr: "ssh: Could not resolve hostname nas.invalid: nodename nor servname provided", status: 255)
                == .unreachable("ssh: Could not resolve hostname nas.invalid: nodename nor servname provided"))
        #expect(SSHTestError.classify(stderr: "'cat' is not recognized as an internal or external command", status: 1)
                == .unsupportedShell("'cat' is not recognized as an internal or external command"))
        #expect(SSHTestError.classify(stderr: "", status: 7) == .failed("exit status 7"))
    }

    // MARK: HTTP

    private func makeHTTPServer(fileSize: Int = 8_000_000) throws -> LocalTCPServer {
        try LocalTCPServer { fd in
            let line = LocalTCPServer.readRequestLine(fd)
            let path = line.split(separator: " ").dropFirst().first.map(String.init) ?? ""
            switch path {
            case "/file.bin":
                LocalTCPServer.send(fd, "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: \(fileSize)\r\nConnection: close\r\n\r\n")
                LocalTCPServer.sendBody(fd, count: fileSize)
            case "/gzip.bin":
                // A real gzip body: URLSession would decode it silently and count the wrong bytes.
                let body: [UInt8] = [0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0xff, 0xcb, 0x4b, 0x2d, 0x49, 0x4b, 0xcc, 0x4b, 0x57, 0x28, 0x49, 0x2d, 0x2e, 0x51, 0x48, 0x49, 0x2c, 0x49, 0xe4, 0xca, 0x23, 0x4b, 0x04, 0x00, 0x72, 0xa2, 0xff, 0x14, 0x48, 0x00, 0x00, 0x00]
                LocalTCPServer.send(fd, "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n")
                _ = body.withUnsafeBytes { write(fd, $0.baseAddress, body.count) }
            case "/broken-gzip.bin":
                LocalTCPServer.send(fd, "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: 20\r\nConnection: close\r\n\r\n")
                LocalTCPServer.sendBody(fd, count: 20)
            default:
                LocalTCPServer.send(fd, "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            }
        }
    }

    @Test func httpDownloadsRepeatedlyAndCountsEveryByte() async throws {
        let server = try makeHTTPServer(fileSize: 4_000_000)
        defer { server.stop() }
        let url = try #require(URL(string: "http://127.0.0.1:\(server.port)/file.bin"))
        let service = HTTPThroughputService()
        let info = try await service.check(url: url)
        #expect(info.contentLength == 4_000_000)

        let (samples, result, infos) = try await collect(service.run(url: url, duration: 2, interval: 0.5))
        let final = try #require(result)
        #expect(samples.count >= 3)
        // Several complete downloads of the 4 MB file within 2 seconds on loopback.
        #expect(final.downloadBytes > 8_000_000)
        #expect(final.uploadBps == nil)
        #expect(infos.contains { $0.contains("small") || $0.contains("klein") })
    }

    @Test func httpReportsStatusErrors() async throws {
        let server = try makeHTTPServer()
        defer { server.stop() }
        let url = try #require(URL(string: "http://127.0.0.1:\(server.port)/missing"))
        await #expect(throws: HTTPTestError.status(404)) {
            _ = try await HTTPThroughputService().check(url: url)
        }
    }

    @Test func httpRejectsCompressedResponses() async throws {
        let server = try makeHTTPServer()
        defer { server.stop() }
        let url = try #require(URL(string: "http://127.0.0.1:\(server.port)/gzip.bin"))
        await #expect(throws: HTTPTestError.compressed("gzip")) {
            _ = try await HTTPThroughputService().check(url: url)
        }
        let broken = try #require(URL(string: "http://127.0.0.1:\(server.port)/broken-gzip.bin"))
        await #expect(throws: HTTPTestError.self) {
            _ = try await HTTPThroughputService().check(url: broken)
        }
    }

    @Test func httpHelpers() throws {
        #expect(throws: HTTPTestError.invalidURL) { _ = try HTTPThroughputService.request(for: URL(string: "ftp://nas/file")!) }
        let request = try HTTPThroughputService.request(for: URL(string: "http://nas.local/v.mp4")!)
        #expect(request.value(forHTTPHeaderField: "Accept-Encoding") == "identity")
        let command = HTTPThroughputService.commandLine(for: URL(string: "http://admin:geheim@nas.local/v.mp4")!)
        #expect(!command.contains("geheim"))
        #expect(HTTPThroughputService.credential(from: URL(string: "http://admin:geheim@nas.local/v.mp4")!)?.user == "admin")

        // Stored links never contain the password; it is put back from the keychain.
        let parts = HTTPThroughputService.splitCredentials(of: "http://admin:ge%20heim@nas.local:5000/v.mp4")
        #expect(parts.link == "http://admin@nas.local:5000/v.mp4")
        #expect(parts.password == "ge heim")
        #expect(HTTPThroughputService.addingPassword("ge heim", to: parts.link) == "http://admin:ge%20heim@nas.local:5000/v.mp4")
        #expect(HTTPThroughputService.splitCredentials(of: "http://nas.local/v.mp4").password == nil)
        #expect(HTTPThroughputService.addingPassword("x", to: "http://nas.local/v.mp4") == "http://nas.local/v.mp4")
    }

    // MARK: Detection

    @Test func serviceBannerReadsTheSSHIdentification() async throws {
        let server = try LocalTCPServer { fd in
            LocalTCPServer.send(fd, "SSH-2.0-OpenSSH_9.9 Test\r\n")
            usleep(300_000)
        }
        defer { server.stop() }
        let banner = await ServiceBanner.read(host: "127.0.0.1", port: server.port, timeout: .seconds(2))
        #expect(banner == "SSH-2.0-OpenSSH_9.9 Test")
        #expect(MethodAvailabilityRow.shortBanner(banner ?? "") == "OpenSSH_9.9")
        #expect(await ServiceBanner.read(host: "127.0.0.1", port: TestSupport.freePort(), timeout: .seconds(1)) == nil)
    }

    @Test func detectorFindsOpenPortsAndRecommendsAMethod() async throws {
        let server = try LocalTCPServer { fd in
            LocalTCPServer.send(fd, "SSH-2.0-Fake\r\n")
            usleep(300_000)
        }
        defer { server.stop() }
        let detector = ThroughputMethodDetector()
        let result = await detector.detect(host: "127.0.0.1", iperfPort: TestSupport.freePort(), sshPort: server.port)
        #expect(result.hasSSH)
        #expect(result.recommended == .ssh)
        #expect(result.isAvailable(.ssh))
        #expect(!result.isAvailable(.iperf3))

        let open = await ThroughputMethodDetector.openPorts(host: "127.0.0.1", ports: [server.port, TestSupport.freePort()])
        #expect(open == [server.port])
    }

    @Test func recommendationOrder() {
        var availability = MethodAvailability(host: "nas", iperfPort: 5201, iperf: .portClosed, sshPort: 22, sshBanner: nil, webPorts: [])
        #expect(availability.recommended == nil)
        availability.webPorts = [5000]
        #expect(availability.recommended == .http)
        availability.sshBanner = "SSH-2.0-OpenSSH"
        #expect(availability.recommended == .ssh)
        availability.iperf = .ready
        #expect(availability.recommended == .iperf3)
    }

    @Test func suggestedLinksAndUsableLinks() {
        #expect(ThroughputMethodDetector.suggestedURL(host: "nas", webPorts: [80, 443]) == "https://nas/")
        #expect(ThroughputMethodDetector.suggestedURL(host: "nas", webPorts: [5001]) == "https://nas:5001/")
        #expect(ThroughputMethodDetector.suggestedURL(host: "fe80::1", webPorts: [8080]) == "http://[fe80::1]:8080/")
        #expect(!SpeedTestViewModel.isUsableDownloadLink("http://nas/"))
        #expect(!SpeedTestViewModel.isUsableDownloadLink("nas/file.bin"))
        #expect(SpeedTestViewModel.isUsableDownloadLink("http://nas:5000/share/video.mp4"))
    }

    @Test func localAddresses() {
        #expect(LocalAddress.isLocal("192.168.1.10"))
        #expect(LocalAddress.isLocal("nas.local"))
        #expect(LocalAddress.isLocal("fritz.box") == false || LocalAddress.isLocal("nas.fritz.box"))
        #expect(LocalAddress.isLocal("fd00::12"))
        #expect(!LocalAddress.isLocal("8.8.8.8"))
        #expect(!LocalAddress.isLocal("example.com"))
    }

    @Test func rateSamplerComputesExactIntervalRates() {
        var sampler = RateSampler(now: 0)
        let first = sampler.sample(upload: 1_000_000, download: nil, now: 1_000_000_000)
        #expect(first.uploadBps == 8_000_000)
        #expect(first.downloadBps == nil)
        let second = sampler.sample(upload: 1_500_000, download: nil, now: 1_500_000_000)
        #expect(second.uploadBps == 8_000_000)
        #expect(second.t == 1.5)
    }
}
