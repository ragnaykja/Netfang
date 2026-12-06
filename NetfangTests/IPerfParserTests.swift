import Foundation
import Testing
@testable import Netfang

/// Parser tests based on real `iperf3 --json-stream` output (iperf 3.21, captured on macOS).
@Suite("iPerf3 JSON stream parser")
struct IPerfParserTests {
    @Test func tcpUploadWithTwoStreams() throws {
        let events = try TestSupport.parse("client_tcp")
        guard case .started(let info) = events.first else {
            Issue.record("first event must be start")
            return
        }
        #expect(info.transport == .tcp)
        #expect(info.streams == 2)
        #expect(info.reverse == false)
        #expect(info.bidirectional == false)
        #expect(info.remoteHost == "127.0.0.1")
        #expect(info.version == "iperf 3.21")

        let intervals = events.compactMap { event -> IPerfInterval? in
            if case .interval(let interval) = event { return interval }
            return nil
        }
        #expect(intervals.count == 2)
        let first = try #require(intervals.first)
        #expect(first.sending != nil)
        #expect(first.receiving == nil)
        #expect(first.streamCount == 2)
        #expect(first.sending?.bitsPerSecond == 67096678275.552765)
        #expect(first.sending?.retransmits == 0)

        let point = first.clientPoint()
        #expect(point.uploadBps == 67096678275.552765)
        #expect(point.downloadBps == nil)
        #expect(point.t == 1.004995)

        guard case .finished(let summary) = events.last else {
            Issue.record("last event must be end")
            return
        }
        #expect(summary.directions.count == 1)
        let sending = try #require(summary.sending)
        // Throughput is the receiver-side value (sum_received).
        #expect(sending.bitsPerSecond == 67845055112.56592)
        #expect(sending.retransmits == 0)
        #expect(summary.receiving == nil)
        #expect(summary.cpuLocalPercent != nil)
    }

    @Test func bidirectionalHasBothDirections() throws {
        let events = try TestSupport.parse("bidir")
        guard case .started(let info) = events.first else {
            Issue.record("missing start")
            return
        }
        #expect(info.bidirectional)

        let intervals = events.compactMap { if case .interval(let i) = $0 { i } else { nil } }
        #expect(!intervals.isEmpty)
        for interval in intervals {
            #expect(interval.sending != nil)
            #expect(interval.receiving != nil)
        }
        let first = try #require(intervals.first)
        #expect(first.sending?.bitsPerSecond == 33476645840.497417)
        #expect(first.receiving?.bitsPerSecond == 33520463439.765083)

        guard case .finished(let summary) = events.last else {
            Issue.record("missing end")
            return
        }
        #expect(summary.directions.count == 2)
        #expect(summary.sending?.bitsPerSecond == 33127781230.724274)
        #expect(summary.receiving?.bitsPerSecond == 33169610557.6989)
    }

    @Test func udpUploadReportsLossAtTheEnd() throws {
        let events = try TestSupport.parse("udp")
        guard case .started(let info) = events.first else {
            Issue.record("missing start")
            return
        }
        #expect(info.transport == .udp)
        let intervals = events.compactMap { if case .interval(let i) = $0 { i } else { nil } }
        let first = try #require(intervals.first)
        // The sender only knows packets, not jitter/loss.
        #expect(first.sending?.packets == 770)
        #expect(first.sending?.jitterMs == nil)

        guard case .finished(let summary) = events.last else {
            Issue.record("missing end")
            return
        }
        let sending = try #require(summary.sending)
        #expect(sending.localIsSender)
        #expect(sending.bitsPerSecond == 99846380.7657003)
        #expect(sending.jitterMs == 0.013224629560972928)
        #expect(sending.lostPackets == 3)
        #expect(sending.lostPercent == 0.19556714471968709)
    }

    @Test func udpReverseReportsJitterPerInterval() throws {
        let events = try TestSupport.parse("udpR")
        let intervals = events.compactMap { if case .interval(let i) = $0 { i } else { nil } }
        let first = try #require(intervals.first)
        #expect(first.sending == nil)
        let receiving = try #require(first.receiving)
        #expect(receiving.jitterMs == 0.018473145602960862)
        #expect(receiving.lostPackets == 1)
        #expect(receiving.lostPercent == 0.13054830287206268)

        let point = first.clientPoint()
        #expect(point.downloadBps == 99935054.3197612)
        #expect(point.jitterMs == 0.018473145602960862)

        guard case .finished(let summary) = events.last else {
            Issue.record("missing end")
            return
        }
        let download = try #require(summary.receiving)
        #expect(download.lostPercent == 0.1304631441617743)
        #expect(summary.sending == nil)
    }

    @Test func errorEventIsReported() throws {
        let events = try TestSupport.parse("err")
        #expect(events.count == 2)
        guard case .error(let message) = events[0] else {
            Issue.record("expected error event")
            return
        }
        #expect(message.contains("unable to connect"))
        if case .finished(let summary) = events[1] {
            #expect(summary.isEmpty)
        } else {
            Issue.record("expected empty end event")
        }
        #expect(IPerfError.classify(message) == .connectionFailed(message))
        #expect(IPerfError.classify("the server is busy running a test. try again later") == .serverBusy)
    }

    @Test func serverStreamContainsSeveralTests() throws {
        let events = try TestSupport.parse("server_multi")
        let starts = events.filter { if case .started = $0 { true } else { false } }
        let ends = events.filter { if case .finished = $0 { true } else { false } }
        // Three tests plus one failed attempt (error + empty end).
        #expect(starts.count == 3)
        #expect(ends.count == 4)
        #expect(events.contains { if case .error = $0 { true } else { false } })
        // First test was bidirectional: the server both receives and sends.
        let firstInterval = events.compactMap { if case .interval(let i) = $0 { i } else { nil } }.first
        #expect(firstInterval?.receiving?.bitsPerSecond == 33458588286.95108)
        #expect(firstInterval?.sending?.bitsPerSecond == 33533701106.752167)
        // Non-JSON warnings are passed through as diagnostics.
        #expect(events.contains { if case .diagnostic(let text) = $0 { text.hasPrefix("warning") } else { false } })
    }

    @Test func ignoresEmptyAndUnknownLines() {
        let parser = IPerfStreamParser()
        #expect(parser.parse("") == nil)
        #expect(parser.parse("   ") == nil)
        #expect(parser.parse(#"{"event":"something_new","data":{}}"#) == nil)
        #expect(parser.parse("iperf3: interrupt - the client has terminated") == .diagnostic("iperf3: interrupt - the client has terminated"))
        #expect(parser.parse("{broken json") == .diagnostic("{broken json"))
    }

    @Test func versionParsing() {
        #expect(IPerfVersion.parse("iperf 3.21 (cJSON 1.7.15)") == IPerfVersion(major: 3, minor: 21, patch: 0))
        #expect(IPerfVersion.parse("iperf 3.17.1 (cJSON 1.7.15)") == IPerfVersion(major: 3, minor: 17, patch: 1))
        #expect(IPerfVersion.parse("iperf 3.9")?.supportsJSONStream == false)
        #expect(IPerfVersion.parse("iperf 3.17")?.supportsJSONStream == true)
        #expect(IPerfVersion.parse("garbage") == nil)
    }
}

@Suite("iPerf3 arguments")
struct IPerfArgumentsTests {
    @Test func defaultTCPDownload() {
        let config = SpeedTestConfiguration(host: "nas.local", port: 5201, duration: 10, direction: .download)
        let args = IPerfArguments.client(config)
        #expect(args.starts(with: ["-c", "nas.local", "-p", "5201", "-t", "10", "-i", "1", "-P", "1"]))
        #expect(args.contains("--json-stream"))
        #expect(args.contains("--forceflush"))
        #expect(args.contains("-R"))
        #expect(!args.contains("-u"))
        #expect(!args.contains("--bidir"))
    }

    @Test func udpBidirectionalWithBinding() {
        var config = SpeedTestConfiguration(host: "10.0.0.2", duration: 30, parallelStreams: 4, transport: .udp, direction: .bidirectional, udpBandwidthMbps: 250.5)
        config.reportInterval = 0.5
        config.bindAddress = "10.0.0.5"
        config.ipVersion = .ipv4
        config.omitSeconds = 2
        let args = IPerfArguments.client(config)
        #expect(args.contains("--bidir"))
        #expect(args.contains("-u"))
        let bandwidth = args.firstIndex(of: "-b").map { args[$0 + 1] }
        #expect(bandwidth == "250.5M")
        #expect(args.firstIndex(of: "-i").map { args[$0 + 1] } == "0.5")
        #expect(args.firstIndex(of: "-B").map { args[$0 + 1] } == "10.0.0.5")
        #expect(args.firstIndex(of: "-O").map { args[$0 + 1] } == "2")
        #expect(args.contains("-4"))
        #expect(args.firstIndex(of: "-P").map { args[$0 + 1] } == "4")
    }

    @Test func uploadHasNoReverseFlag() {
        let args = IPerfArguments.client(SpeedTestConfiguration(host: "h", direction: .upload))
        #expect(!args.contains("-R"))
        #expect(!args.contains("--bidir"))
    }

    @Test func server() {
        #expect(IPerfArguments.server(port: 5299, bindAddress: nil) == ["-s", "-p", "5299", "-i", "1", "--json-stream", "--forceflush"])
        #expect(IPerfArguments.server(port: 5201, bindAddress: "192.168.1.2").suffix(2) == ["-B", "192.168.1.2"])
    }

    @Test func numberFormattingIsLocaleIndependent() {
        #expect(IPerfArguments.format(1) == "1")
        #expect(IPerfArguments.format(0.25) == "0.25")
        #expect(IPerfArguments.format(1000) == "1000")
        #expect(IPerfArguments.format(2.5) == "2.5")
    }

    @Test func validation() {
        var config = SpeedTestConfiguration(host: "")
        #expect(!config.validationErrors().isEmpty)
        config.host = "nas"
        #expect(config.validationErrors().isEmpty)
        config.port = 70000
        #expect(config.validationErrors().count == 1)
        config.port = 5201
        config.transport = .udp
        config.udpBandwidthMbps = 0
        #expect(config.validationErrors().count == 1)
        config.udpBandwidthMbps = 100
        config.omitSeconds = 10
        config.duration = 10
        #expect(config.validationErrors().count == 1)
    }
}
