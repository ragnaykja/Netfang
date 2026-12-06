import Foundation
import SwiftData
import Testing
@testable import Netfang

// MARK: - Units & formatting

@Suite("Units and formatting")
struct UnitTests {
    @Test func unitsAreDecimal() {
        #expect(ThroughputUnit.mbitPerSecond.convert(941_000_000) == 941)
        #expect(ThroughputUnit.gbitPerSecond.convert(2_500_000_000) == 2.5)
        #expect(ThroughputUnit.mBytePerSecond.convert(800_000_000) == 100)
        #expect(ThroughputUnit.gBytePerSecond.convert(8e9) == 1)
        #expect(ThroughputUnit.kbitPerSecond.convert(64_000) == 64)
    }

    @Test(arguments: [
        (999.0, ThroughputUnit.kbitPerSecond),
        (1e6, .mbitPerSecond),
        (941e6, .mbitPerSecond),
        (1e9, .gbitPerSecond),
        (2.5e9, .gbitPerSecond),
        (5e9, .gbitPerSecond),
        (10e9, .gbitPerSecond),
    ])
    func automaticUnit(bps: Double, expected: ThroughputUnit) {
        #expect(ThroughputUnit.best(for: bps) == expected)
        #expect(ThroughputUnit.automatic.resolved(for: bps) == expected)
    }

    @Test func multiGigabitLinkSpeedsAreDisplayedExactly() {
        // 2.5, 5 and 10 GbE must not be rounded to "3 Gbit/s" or shown as "2500 Mbit/s".
        let values: [Double] = [2.5e9, 5e9, 10e9]
        for value in values {
            let unit = ThroughputUnit.best(for: value)
            #expect(unit == .gbitPerSecond)
            #expect(unit.convert(value) == value / 1e9)
        }
        #expect(Formatters.linkSpeed(nil) == Formatters.linkSpeed(0))
    }

    @Test func byteUnits() {
        #expect(ThroughputUnit.best(for: 900e6, bytes: true) == .mBytePerSecond)
        #expect(ThroughputUnit.best(for: 9e9, bytes: true) == .gBytePerSecond)
        #expect(ThroughputUnit.mBytePerSecond.isByteBased)
        #expect(!ThroughputUnit.mbitPerSecond.isByteBased)
    }

    @Test func missingValuesAreMarked() {
        #expect(Formatters.throughput(nil) == "–")
        #expect(Formatters.throughput(.nan) == "–")
        #expect(Formatters.milliseconds(nil) == "–")
        #expect(Formatters.percent(nil) == "–")
    }

    @Test func durations() {
        #expect(Formatters.duration(10) == "10 s")
        #expect(Formatters.duration(300) == "5 min")
        #expect(Formatters.duration(3600) == "1 h")
        #expect(Formatters.duration(252) == "4:12 min")
        #expect(Formatters.duration(3783) == "1:03:03 h")
        #expect(Formatters.clock(42) == "00:42")
        #expect(Formatters.clock(3723) == "1:02:03")
    }
}

// MARK: - Statistics

@Suite("Statistics")
struct StatisticsTests {
    private func point(_ t: Double, _ value: Double, duration: Double = 1, omitted: Bool = false) -> ThroughputPoint {
        ThroughputPoint(t: t, duration: duration, uploadBps: value, omitted: omitted)
    }

    @Test func timeWeightedAverageWithoutSmoothing() {
        let points = [point(1, 100), point(2, 300), point(2.5, 1000, duration: 0.5)]
        let stats = ThroughputStatistics.compute(points, series: .upload)
        // (100*1 + 300*1 + 1000*0.5) / 2.5 = 360
        #expect(stats.average == 360)
        #expect(stats.current == 1000)
        #expect(stats.sampleCount == 3)
        // The 0.5 s fragment is ≥ 25 % of the nominal interval and counts as maximum.
        #expect(stats.maximum == 1000)
        #expect(stats.minimum == 100)
    }

    @Test func shortTrailingFragmentIsIgnoredForExtrema() {
        let points = [point(1, 900), point(2, 950), point(2.05, 10, duration: 0.05)]
        let stats = ThroughputStatistics.compute(points, series: .upload)
        #expect(stats.minimum == 900)
        #expect(stats.maximum == 950)
        // …but still contributes to the time-weighted mean.
        let expected = (900.0 + 950.0 + 10 * 0.05) / 2.05
        #expect(abs((stats.average ?? 0) - expected) < 1e-9)
    }

    @Test func omittedIntervalsAreExcluded() {
        let points = [point(1, 10, omitted: true), point(2, 100), point(3, 200)]
        let stats = ThroughputStatistics.compute(points, series: .upload)
        #expect(stats.average == 150)
        #expect(stats.minimum == 100)
        #expect(stats.sampleCount == 2)
    }

    @Test func emptySeriesHasNoValues() {
        let stats = ThroughputStatistics.compute([point(1, 5)], series: .download)
        #expect(stats == .empty)
        #expect(stats.average == nil)
    }

    @Test func medianAndStandardDeviation() {
        #expect(ThroughputStatistics.median(of: [3, 1, 2]) == 2)
        #expect(ThroughputStatistics.median(of: [4, 1, 3, 2]) == 2.5)
        #expect(ThroughputStatistics.standardDeviation(of: [2, 4, 4, 4, 5, 5, 7, 9]).map { abs($0 - 2.138) < 0.001 } == true)
        #expect(ThroughputStatistics.standardDeviation(of: [1]) == nil)
    }

    @Test func latencyStatistics() {
        let now = Date()
        let rtts: [Double?] = [10, 12, nil, 11, nil, nil, nil, 20]
        let points = rtts.enumerated().map { LatencyPoint(t: Double($0.offset), date: now, rttMs: $0.element) }
        let stats = LatencyStatistics.compute(points, outageThreshold: 3)
        #expect(stats.sent == 8)
        #expect(stats.received == 4)
        #expect(stats.lost == 4)
        #expect(stats.lossPercent == 50)
        #expect(stats.minimum == 10)
        #expect(stats.maximum == 20)
        #expect(stats.average == 13.25)
        // |12-10| + |11-12| + |20-11| = 12 over 3 pairs
        #expect(stats.jitter == 4)
        #expect(stats.outages == 1)
        #expect(stats.current == 20)

        // The incremental accumulator must produce identical results.
        var accumulator = LatencyAccumulator(outageThreshold: 3)
        var outageStarts = 0
        for point in points where accumulator.add(point) { outageStarts += 1 }
        #expect(accumulator.statistics == stats)
        #expect(outageStarts == 1)
        #expect(!accumulator.isInOutage)
    }

    @Test func dipDetection() {
        let values: [Double] = [940, 935, 942, 938, 400, 941, 939, 600, 936]
        let points = values.enumerated().map { point(Double($0.offset + 1), $0.element) }
        let dips = DipDetector.dips(in: points, series: .upload, thresholdPercent: 30)
        #expect(dips == [5, 8])
        // Without enough history nothing is flagged.
        #expect(DipDetector.dips(in: Array(points.prefix(3)), series: .upload, thresholdPercent: 30).isEmpty)
    }

    @Test func movingAverageDoesNotAlterRawValues() {
        let points = [point(1, 10), point(2, 20), point(3, 30), point(4, 40)]
        let averaged = MovingAverage.compute(points, series: .upload, window: 2)
        #expect(averaged.map(\.value) == [10, 15, 25, 35])
        #expect(points.map(\.uploadBps) == [10, 20, 30, 40])
        #expect(MovingAverage.compute(points, series: .upload, window: 1).map(\.value) == [10, 20, 30, 40])
    }

    @Test func downsamplingKeepsExtremesAndLosses() {
        let now = Date()
        var points: [LatencyPoint] = (0..<1000).map { LatencyPoint(t: Double($0), date: now, rttMs: 5) }
        points[500].rttMs = 250
        points[700].rttMs = nil
        let buckets = Downsampler.latencyBuckets(points, maxBuckets: 50)
        #expect(buckets.count <= 50)
        #expect(buckets.reduce(0) { $0 + $1.count } == 1000)
        #expect(buckets.map(\.maximum).max() == 250)
        #expect(buckets.reduce(0) { $0 + $1.lostCount } == 1)

        let small = Downsampler.latencyBuckets(Array(points.prefix(10)), maxBuckets: 50)
        #expect(small.count == 10)
    }
}

// MARK: - Process output

@Suite("Line buffer")
struct LineBufferTests {
    @Test func splitsAcrossChunks() {
        var buffer = LineBuffer()
        #expect(buffer.append(Data("{\"event\":".utf8)).isEmpty)
        #expect(buffer.append(Data("\"start\"}\n{\"a\"".utf8)) == ["{\"event\":\"start\"}"])
        #expect(buffer.append(Data(":1}\r\n\nlast".utf8)) == ["{\"a\":1}", ""])
        #expect(buffer.flush() == "last")
        #expect(buffer.flush() == nil)
    }

    @Test func handlesMultibyteCharactersSplitAcrossChunks() {
        var buffer = LineBuffer()
        let bytes = Array("Größe\n".utf8)
        #expect(buffer.append(Data(bytes[0..<3])).isEmpty)
        #expect(buffer.append(Data(bytes[3...])) == ["Größe"])
    }
}

// MARK: - Networking helpers

@Suite("Network helpers")
struct NetworkHelperTests {
    @Test func ipv4ParsingAndFormatting() {
        #expect(IPv4.parse("192.168.1.10") == 0xC0A8_010A)
        #expect(IPv4.format(0xC0A8_010A) == "192.168.1.10")
        #expect(IPv4.parse("256.1.1.1") == nil)
        #expect(!IPv4.isValid("nas.local"))
        #expect(IPv4.isLocalNetwork("10.1.2.3"))
        #expect(IPv4.isLocalNetwork("172.20.0.1"))
        #expect(IPv4.isLocalNetwork("192.168.178.1"))
        #expect(IPv4.isLocalNetwork("169.254.10.10"))
        #expect(IPv4.isLocalNetwork("100.64.0.1"))
        #expect(!IPv4.isLocalNetwork("8.8.8.8"))
        #expect(!IPv4.isLocalNetwork("172.32.0.1"))
    }

    @Test func ipv6Validation() {
        #expect(IPv6.isValid("fe80::1"))
        #expect(IPv6.isValid("2001:db8::42"))
        #expect(!IPv6.isValid("192.168.1.1"))
    }

    @Test func subnetHosts() {
        let hosts = IPv4.hosts(around: "192.168.1.10", netmask: "255.255.255.0")
        #expect(hosts.count == 253)
        #expect(hosts.first == "192.168.1.1")
        #expect(hosts.last == "192.168.1.254")
        #expect(!hosts.contains("192.168.1.10"))
        #expect(!hosts.contains("192.168.1.0"))
        #expect(!hosts.contains("192.168.1.255"))

        // /16 is limited to a window around our own address.
        let large = IPv4.hosts(around: "10.0.50.20", netmask: "255.255.0.0", limit: 256)
        #expect(large.count == 255)
        #expect(large.contains("10.0.50.21"))
        #expect(large.contains("10.0.49.200"))

        // Window at the start of the range.
        let atStart = IPv4.hosts(around: "10.0.0.2", netmask: "255.255.0.0", limit: 100)
        #expect(atStart.first == "10.0.0.1")
        #expect(atStart.count == 99)

        #expect(IPv4.hosts(around: "10.0.0.1", netmask: "255.255.255.255").isEmpty)
        #expect(IPv4.hosts(around: "10.0.0.1", netmask: "255.255.255.254").isEmpty)
    }

    @Test func macAddresses() {
        #expect(MACAddress.normalize("B8-27-EB-12-34-56") == "b8:27:eb:12:34:56")
        #expect(MACAddress.normalize("b827.eb12.3456") == "b8:27:eb:12:34:56")
        #expect(MACAddress.normalize("0:1:2:3:4:5") == "00:01:02:03:04:05")
        #expect(MACAddress.normalize("zz:27:eb:12:34:56") == nil)
        #expect(MACAddress.normalize("b8:27") == nil)
        #expect(MACAddress.isLocallyAdministered("06:11:22:33:44:55"))
        #expect(!MACAddress.isLocallyAdministered("b8:27:eb:12:34:56"))
        #expect(MACAddress.format([0, 0x1A, 0xFF, 1, 2, 3]) == "00:1a:ff:01:02:03")
    }

    @Test func vendorLookup() {
        let database = VendorDatabase()
        #expect(database.vendor(for: "b8:27:eb:00:00:01") == "Raspberry Pi")
        #expect(database.vendor(for: "00-11-32-AA-BB-CC") == "Synology")
        #expect(database.vendor(for: "02:00:00:00:00:01") != nil) // randomized address is marked as such
        #expect(database.vendor(for: "not a mac") == nil)
    }

    @Test func ieeeCSVImport() {
        let csv = """
        Registry,Assignment,Organization Name,Organization Address
        MA-L,0012AB,"Example, Inc.","Some Street 1, City"
        MA-L,FCFBFB,Cisco Systems,Somewhere
        MA-L,XYZ,Broken,Line
        """
        let table = VendorDatabase.parseIEEECSV(csv)
        #expect(table == ["00:12:AB": "Example, Inc.", "FC:FB:FB": "Cisco Systems"])
    }

    @Test func deviceClassification() {
        #expect(DeviceClassifier.infer(vendor: nil, services: [], model: nil, hostname: nil, isGateway: true) == .router)
        #expect(DeviceClassifier.infer(vendor: "Raspberry Pi", services: [], model: nil, hostname: nil, isGateway: false) == .raspberryPi)
        #expect(DeviceClassifier.infer(vendor: "Synology", services: [], model: nil, hostname: nil, isGateway: false) == .nas)
        #expect(DeviceClassifier.infer(vendor: nil, services: [], model: "MacBookPro18,1", hostname: nil, isGateway: false) == .laptop)
    }

    @Test func routingSocketAlignment() {
        #expect(ARPTable.roundUp(0) == 4)
        #expect(ARPTable.roundUp(16) == 16)
        #expect(ARPTable.roundUp(17) == 20)
        #expect(ARPTable.roundUp(20) == 20)
    }

    @Test func arpTableIsReadableWithoutPrivileges() {
        // Content depends on the machine; reading must simply not crash and entries must be valid.
        for entry in ARPTable.read() {
            #expect(IPv4.isValid(entry.ipAddress))
            #expect(MACAddress.normalize(entry.macAddress) == entry.macAddress)
        }
    }

    @Test func interfaceEnumerationFindsLoopback() {
        let interfaces = InterfaceEnumerator.enumerate()
        let loopback = interfaces.first { $0.isLoopback }
        #expect(loopback != nil)
        #expect(loopback?.ipv4.contains { $0.address == "127.0.0.1" && $0.prefixLength == 8 } == true)
    }
}

// MARK: - ICMP & iperf3 control protocol

@Suite("ICMP packets and iperf3 probe")
struct PacketTests {
    @Test func icmpV4ChecksumValidates() {
        let packet = ICMPPacket.echoRequest(identifier: 0x1234, sequence: 7, ipv6: false)
        #expect(packet.count == 64)
        #expect(packet[0] == 8)
        // A packet including its own checksum sums to zero.
        #expect(ICMPPacket.checksum(packet) == 0)
    }

    @Test func checksumReferenceValue() {
        // RFC 1071 example: 0x0001 0xf203 0xf4f5 0xf6f7 → sum 0xddf2, checksum 0x220d
        #expect(ICMPPacket.checksum([0x00, 0x01, 0xF2, 0x03, 0xF4, 0xF5, 0xF6, 0xF7]) == 0x220D)
        // Odd length is padded with zero.
        #expect(ICMPPacket.checksum([0xFF]) == 0x00FF)
    }

    @Test func icmpReplyMatching() {
        var reply = ICMPPacket.echoRequest(identifier: 0xBEEF, sequence: 3, ipv6: false)
        reply[0] = ICMPPacket.echoReplyV4
        #expect(ICMPPacket.isReply(reply, identifier: 0xBEEF, sequence: 3, ipv6: false))
        #expect(!ICMPPacket.isReply(reply, identifier: 0xBEEF, sequence: 4, ipv6: false))

        // With IPv4 header prepended (as macOS delivers it) and a rewritten identifier.
        var withHeader = [UInt8](repeating: 0, count: 20)
        withHeader[0] = 0x45
        var rewritten = reply
        rewritten[4] = 0
        rewritten[5] = 1
        withHeader += rewritten
        #expect(ICMPPacket.isReply(withHeader, identifier: 0xBEEF, sequence: 3, ipv6: false))

        // An echo request is not a reply.
        let request = ICMPPacket.echoRequest(identifier: 1, sequence: 1, ipv6: true)
        #expect(!ICMPPacket.isReply(request, identifier: 1, sequence: 1, ipv6: true))
    }

    @Test func iperfCookieAndStates() {
        let cookie = IPerfProbe.makeCookie()
        #expect(cookie.count == 37)
        #expect(cookie.last == 0)
        #expect(cookie.dropLast().allSatisfy { "abcdefghijklmnopqrstuvwxyz234567".utf8.contains($0) })
        #expect(IPerfProbe.interpret(stateByte: 9) == .ready)
        #expect(IPerfProbe.interpret(stateByte: 0xFF) == .busy)
        #expect(IPerfProbe.interpret(stateByte: 0x48) == .notIperf)
    }
}

// MARK: - Export

@Suite("Export")
@MainActor
struct ExportTests {
    private func makeRecord(in context: ModelContext) -> MeasurementRecord {
        let record = MeasurementRecord(kind: .iperf, title: "TCP, Download", targetName: "NAS, Keller", targetAddress: "192.168.1.5")
        record.avgDownloadBps = 941_500_000
        record.duration = 2
        record.samples = [
            ThroughputPoint(t: 1, duration: 1, downloadBps: 940e6, retransmits: 0),
            ThroughputPoint(t: 2, duration: 1, downloadBps: 943e6, retransmits: 2),
        ]
        record.latencySamples = [LatencyPoint(t: 0, date: .now, rttMs: 0.42), LatencyPoint(t: 1, date: .now, rttMs: nil)]
        record.errorMessages = ["say \"hi\""]
        context.insert(record)
        return record
    }

    @Test func csvEscaping() {
        #expect(ExportService.escape("plain") == "plain")
        #expect(ExportService.escape("a,b") == "\"a,b\"")
        #expect(ExportService.escape("say \"hi\"") == "\"say \"\"hi\"\"\"")
        #expect(ExportService.number(0.5) == "0.5")
        #expect(ExportService.number(nil) == "")
        #expect(ExportService.mbps(941_500_000) == "941.5")
    }

    @Test func csvAndJSON() throws {
        let container = try ModelContainer(for: MeasurementRecord.self, NetworkDevice.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let record = makeRecord(in: container.mainContext)

        let summary = ExportService.summaryCSV([record])
        let summaryLines = summary.split(separator: "\n")
        #expect(summaryLines.count == 2)
        #expect(summaryLines[1].contains("\"NAS, Keller\""))
        #expect(summaryLines[1].contains("941.5"))

        let samples = ExportService.samplesCSV([record])
        let sampleLines = samples.split(separator: "\n")
        #expect(sampleLines.count == 5)
        #expect(sampleLines[2].contains("943"))
        #expect(sampleLines[4].hasSuffix("lost"))

        let json = try ExportService.json([record])
        let object = try JSONSerialization.jsonObject(with: json) as? [[String: Any]]
        let first = try #require(object?.first)
        #expect(first["targetAddress"] as? String == "192.168.1.5")
        #expect((first["samples"] as? [Any])?.count == 2)
    }
}
