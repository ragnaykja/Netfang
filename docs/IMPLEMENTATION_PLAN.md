# Netfang – Technischer Implementierungsplan

Netfang ist eine native macOS-App (SwiftUI, macOS 27.2, Apple Silicon) zur Messung der
Netzwerkleistung **innerhalb des lokalen Netzwerks**. Dieses Dokument beschreibt die
Architektur, die Datenmodelle, Service-Schnittstellen und die Umsetzung je Phase.

## 1. Grundentscheidungen

| Thema | Entscheidung | Begründung |
|---|---|---|
| UI | SwiftUI, `NavigationSplitView`, Swift Charts | nativ, Light/Dark, Materialien, SF Symbols |
| Muster | MVVM, `@Observable @MainActor` View-Models | UI strikt von Logik getrennt |
| Nebenläufigkeit | Swift 6 Sprachmodus, strikte Concurrency-Prüfung | keine Datenrennen, kein Blockieren des Main Threads |
| Persistenz | SwiftData (`NetworkDevice`, `MeasurementRecord`) | lokal, keine Cloud |
| Bandbreite | iperf3 als Kindprozess mit `--json-stream --forceflush` | zeilenweise JSON-Ereignisse → Live-Auswertung |
| Latenz | ICMP über unprivilegierte `SOCK_DGRAM`-Sockets, alternativ TCP-Connect über Network.framework | keine Admin-Rechte nötig |
| Erkennung | `NWBrowser` (Bonjour/mDNS), ARP-Tabelle (`sysctl`), begrenzter Subnetz-Scan | Geräte ohne Bonjour werden ebenfalls gefunden |
| Systeminfos | `getifaddrs` (IP, MTU, Link-Speed), `SCDynamicStore` (Primärinterface, Gateway), `SCNetworkInterface` (Typ/Name), CoreWLAN (WLAN) | dokumentierte APIs |
| Sandbox | **keine** App-Sandbox, aber Hardened Runtime | Developer-ID-Verteilung; eingebettetes iperf3 und frei wählbare Netzlaufwerke |
| iperf3-Auslieferung | statisch gebautes iperf3 (ohne OpenSSL) in `Contents/Helpers/iperf3`, im Build signiert | BSD-3-Clause, keine Homebrew-Abhängigkeit |

## 2. Projektstruktur

```
Netfang/
├── App/                    App-Einstieg, DI-Container (AppEnvironment), Navigation
├── Core/
│   ├── Networking/         Interfaces, Adressen, Systemnetzwerk-Infos, WLAN
│   ├── Discovery/          ARP-Tabelle, Subnetz-Scan, OUI-Herstellertabelle, Reverse-DNS
│   ├── Measurement/        Statistik, Einheiten, Einbruch-Erkennung, Downsampling
│   ├── Persistence/        ModelContainer, Kodierung der Messpunkte, Export
│   └── ProcessManagement/  Kindprozesse, Prozess-Registry, iperf3-Lokalisierung, Ruhezustand
├── Features/               je Bereich View + ViewModel
├── Models/                 SwiftData-Modelle, Konfigurationen, Messpunkte
├── Services/
│   ├── IPerfService/       Client, Server, Argumente, JSON-Stream-Parser, Server-Probe
│   ├── SMBService/         Dateitransfer-Test, Zufallsdaten, Netzlaufwerke
│   ├── PingService/        ICMP-/TCP-Latenz, kontinuierlicher Latenzmonitor
│   └── BonjourService/     Browser + Advertiser
├── DesignSystem/           Karten, Kennzahl-Kacheln, Badges, Formatierung
└── Resources/              Assets, String Catalog (de/en)
NetfangTests/               Unit- und Integrationstests (Swift Testing)
```

## 3. Datenmodelle

### Persistiert (SwiftData)

**`NetworkDevice`** – id, name, hostname, address, macAddress, vendor, deviceTypeRaw,
symbolName, userDescription, iperfPort, discoverySourcesRaw, bonjourServices, isManual,
isFavorite, createdAt, lastSeen, lastReachableCheck, isReachable, iperfStatusRaw,
lastMeasurementAt, lastMeasurementSummary.

**`MeasurementRecord`** – id, date, kindRaw (`iperf`, `fileTransfer`, `latency`, `monitoring`),
title, targetName, targetAddress, targetDeviceID, sourceHostName, interfaceName,
interfaceDisplayName, connectionTypeRaw, methodDescription, parametersJSON, statusRaw,
duration, avgUploadBps, avgDownloadBps, avgBps, maxBps, minBps, latencyAvgMs/Min/Max,
jitterMs, packetLossPercent, retransmits, errorMessages, notes,
`samplesData`, `latencySamplesData`, `eventsData` (`@Attribute(.externalStorage)`).

### Transient

- `SpeedTestConfiguration` (Host, Port, Dauer, Streams, Protokoll, Richtung, UDP-Bandbreite,
  Intervall, Bind-Adresse/Interface, IP-Version, Omit)
- `ThroughputPoint` (t, uploadBps, downloadBps, retransmits, jitterMs, lostPercent, omitted)
- `LatencyPoint` (t, rttMs – `nil` = verloren)
- `MonitoringEvent` (t, Datum, Art, Nachricht, Wert)
- `NetworkSnapshot`, `InterfaceDetails`, `WiFiDetails`
- `FileTransferConfiguration`, `FileTransferProgress`, `FileTransferPhaseResult`

## 4. Service-Schnittstellen (Dependency Injection über `AppEnvironment`)

```swift
protocol IPerfClientServicing: Sendable {
    func executable() async throws -> IPerfExecutable
    func run(_ configuration: SpeedTestConfiguration) -> AsyncThrowingStream<IPerfEvent, Error>
}
protocol IPerfServerProbing: Sendable {
    func probe(host: String, port: Int, timeout: Duration) async -> IPerfProbeResult
}
protocol IPerfServerServicing: AnyObject { start(...), stop(), events }
protocol LatencyProbing: Sendable {
    func measure(host: String, method: PingMethod, timeout: Duration) async -> PingResult
    func monitor(host: String, method: PingMethod, interval: Duration) -> AsyncStream<LatencyPoint>
}
protocol FileTransferServicing: Sendable {
    func run(_ configuration: FileTransferConfiguration) -> AsyncThrowingStream<FileTransferEvent, Error>
}
protocol NetworkInfoProviding: Sendable { func snapshot() async -> NetworkSnapshot }
protocol DeviceDiscovering: AnyObject { Bonjour + Subnetz-Scan → AsyncStream<DiscoveredHost> }
```

Alle Messverfahren sind über Protokolle austauschbar; Tests injizieren eigene Implementierungen.

## 5. Messablauf (iperf3)

1. Konfiguration validieren → Argumente erzeugen (`IPerfArguments`).
2. **Vorabprüfung**: TCP-Verbindung + iperf3-Cookie-Handshake (37 Byte) → Antwort
   `PARAM_EXCHANGE (9)` = Server bereit, `ACCESS_DENIED (-1)` = belegt.
   Bei Fehler: verständliche Meldung + Link zum Einrichtungsassistenten.
3. iperf3-Prozess starten (`--json-stream --forceflush`), Zeilen asynchron lesen,
   `IPerfStreamParser` erzeugt `start`/`interval`/`end`/`error`-Ereignisse.
4. Parallel: Latenz-unter-Last-Messung (ICMP, Fallback TCP).
5. Abschluss: Zusammenfassung aus `end` (Empfängerseite), Speicherung in SwiftData.
6. Abbruch jederzeit: Task-Cancellation → SIGTERM → nach 2 s SIGKILL.

Zuordnung der Richtungen: `sum.sender == true` → Upload (Mac → Ziel); `-R` → Download;
`--bidir` → `sum` = Upload, `sum_bidir_reverse` = Download.

## 6. Phasen

| Phase | Inhalt |
|---|---|
| 1 – MVP | App-Gerüst, Sidebar, manuelle Geräte, iperf3-Client, TCP Up/Down, Live-Diagramm, Parameter/Profile, Ergebnisansicht, Historie |
| 2 – Diagnostik | Bonjour + ARP + Subnetz-Scan, UDP, Latenzmonitor, SMB-Test, Vergleich, CSV/JSON/PNG-Export |
| 3 – Profi | Langzeitmessung mit Ereignisprotokoll und Auto-Fortsetzung, integrierter iperf3-Server (+ Bonjour-Ankündigung), Einrichtungsassistent, Ruhezustand verhindern, Signierung/Notarisierung (Skripte) |

## 7. Qualitätssicherung

- Unit-Tests: Parser (mit echten iperf3-Ausgaben als Fixtures), Argumente, Statistik,
  Einheiten, Einbruch-Erkennung, Downsampling, ICMP-Paketaufbau/Prüfsumme, Subnetzberechnung,
  OUI, CSV/JSON-Export.
- Integrationstests: lokaler iperf3-Server auf zufälligem Port → Netfang-Client →
  Vergleich der gestreamten Intervalle mit der iperf3-Endzusammenfassung und mit einem direkten
  `iperf3 -J`-Lauf; Probe gegen laufenden/geschlossenen Port; ICMP-Ping an 127.0.0.1;
  Dateitransfer-Test in temporärem Verzeichnis inkl. Bereinigung.
