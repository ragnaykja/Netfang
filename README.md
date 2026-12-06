# Netfang – LAN Performance Monitor für macOS

Netfang misst Geschwindigkeit, Latenz und Stabilität im lokalen Netzwerk – nativ auf macOS,
ohne Cloud und ohne Telemetrie. Alle Daten bleiben auf dem Mac.

- **Speedtest ohne Vorbereitung** – Netfang erkennt selbst, wie sich ein Gerät messen lässt:
  iPerf3, SSH-Zugang oder Webserver (siehe [Messarten](#messarten-des-speedtests)). Ein Klick
  auf dem Dashboard misst Router oder NAS.
- **iPerf3** – TCP/UDP, Upload, Download, bidirektional, parallele Streams,
  Profile (Schnell 10 s, Standard 30 s, Erweitert 60 s, Stabilität 5 min, frei konfigurierbar),
  Live-Diagramm, Latenz unter Last
- **Netzwerkgeräte** – Bonjour/mDNS, ARP-Tabelle, optionaler begrenzter Subnetz-Scan,
  manuelles Hinzufügen, Herstellererkennung (OUI), iPerf3-Server-Prüfung
- **Latenz & Stabilität** – ICMP oder TCP-Handshake, Jitter, Paketverlust, Verbindungsabbrüche
- **Langzeitmessung** – 5 min bis unbegrenzt, passive Überwachung plus periodische Speedtests,
  automatische Fortsetzung nach Ausfällen, optional Ruhezustand verhindern
- **Dateiübertragung (SMB)** – echte Datei-Kopien auf ein verbundenes Netzlaufwerk,
  klar getrennt von iPerf3
- **Messergebnisse** – Suche, Filter, Sortierung, Vergleich mehrerer Messungen, Export als
  CSV, JSON und PNG
- **Integrierter iPerf3-Server** – damit andere Geräte gegen diesen Mac messen können
  (startet nie automatisch)
- **Einrichtungsassistent** – Anleitungen für macOS, Windows, Linux, Raspberry Pi, Docker,
  Synology, QNAP und TrueNAS
- Deutsch und Englisch

## Messarten des Speedtests

Die Messart steht standardmäßig auf *Automatisch*. Netfang prüft beim Auswählen eines Geräts
parallel, was es anbietet (höchstens etwa 3 Sekunden, es wird nur eine Verbindung geöffnet), und
nimmt die genaueste verfügbare Messart:

| Messart | Was auf dem Gerät nötig ist | Richtungen | Hinweise |
|---|---|---|---|
| **iPerf3** | ein laufender iPerf3-Server | Upload, Download, beides, TCP/UDP | genaueste Messung, reiner Netzwerkdurchsatz |
| **SSH** | aktivierter SSH-Zugang (Benutzer + Passwort oder Schlüssel) | Upload, Download, beides | nichts wird installiert; Netfang führt nur `cat` aus |
| **HTTP** | Webserver mit einer großen Datei (ab 100 MB) | nur Download | Datei wird mehrfach geladen und verworfen |

**SSH:** Für den Download sendet das Gerät `/dev/zero`, für den Upload schickt Netfang
zufällige, nicht komprimierbare Daten, die das Gerät verwirft. SSH-Kompression ist aus,
bevorzugt wird AES-GCM (auf Apple Silicon und den meisten NAS-CPUs hardwarebeschleunigt). Der
Upload-Endwert wird erst gemessen, wenn das Gerät alle Daten empfangen hat. Das Passwort wird
nur an den laufenden `ssh`-Prozess übergeben (über `SSH_ASKPASS`, nie auf Platte) und auf
Wunsch im macOS-Schlüsselbund gespeichert. Host-Schlüssel liegen in einer eigenen
`known_hosts`-Datei; ändert sich der Schlüssel eines Geräts, bricht Netfang ab.

**HTTP:** Gemessen werden die tatsächlich empfangenen Bytes. Komprimierte Antworten werden
abgelehnt, weil sie das Ergebnis verfälschen würden. Selbst signierte Zertifikate werden nur bei
Adressen im lokalen Netz akzeptiert. Zugangsdaten können im Link stehen
(`http://benutzer:passwort@nas.local/video.mp4`); sie werden nicht in Messergebnissen gespeichert.

**Router:** Viele Router (z. B. FRITZ!Box) bieten weder iPerf3 noch SSH noch eine große Datei
zum Herunterladen. Deren Durchsatz lässt sich dann nicht messen – Netfang schätzt in diesem Fall
nichts, sondern erklärt die Alternativen: iPerf3 auf einem Gerät im Netz einrichten
(Einrichtungsassistent) oder gegen einen zweiten Mac mit dem integrierten iPerf3-Server messen.

Ergebnisse verschiedener Messarten sind nicht direkt vergleichbar; der Vergleich in den
Messergebnissen weist darauf hin.

## Voraussetzungen

| | |
|---|---|
| macOS | 27.2 oder neuer, Apple Silicon |
| Xcode | 27 (Swift 6.4) |
| iperf3 | 3.17 oder neuer (für `--json-stream`) – mitgeliefert oder System-Installation |

## Bauen und starten

### Xcode

1. `Netfang.xcodeproj` öffnen, Schema **Netfang** wählen.
2. Unter *Signing & Capabilities* das eigene Team eintragen (für lokale Builds reicht
   „Sign to Run Locally“).
3. **⌘R** zum Starten, **⌘U** für die Tests.

Falls `xcodebuild` auf der Kommandozeile mit *„A required plugin failed to load … CoreSimulator“*
abbricht, fehlen die Xcode-Erstkomponenten. Einmalig ausführen (Administratorrechte nötig):

```bash
sudo xcodebuild -runFirstLaunch
```

Danach funktioniert auch:

```bash
xcodebuild -project Netfang.xcodeproj -scheme Netfang -configuration Debug build test
```

### Swift Package Manager (Kommandozeile)

`Package.swift` baut dieselben Quellen ohne Xcode-Projekt – praktisch für CI und schnelle Tests:

```bash
swift build
```

```bash
swift test
```

Der SwiftPM-Build ist eine reine Entwicklungsvariante: Ressourcen (Asset-Katalog,
String-Kataloge) werden nur im Xcode-Build eingebunden, die App startet dort daher ohne Icon
und nur auf Englisch.

## iperf3 mitliefern

Netfang sucht iperf3 in dieser Reihenfolge:

1. eigener Pfad aus den Einstellungen
2. `Netfang.app/Contents/Helpers/iperf3` (mitgeliefert)
3. `/opt/homebrew/bin`, `/usr/local/bin`, `/opt/local/bin`, `/usr/bin`

Ohne eingebettetes Binary funktioniert die App mit einer System-Installation
(`brew install iperf3`). Für ein eigenständiges App-Bundle:

```bash
Scripts/build-iperf3.sh 3.21
```

Das Skript lädt den Quelltext von `downloads.es.net` (SHA-256-Prüfung, sofern veröffentlicht),
baut ein statisch gelinktes arm64-Binary ohne OpenSSL und legt es samt Lizenz unter
`Vendor/iperf3/` ab. Die Build-Phase *Embed iperf3* kopiert es beim Xcode-Build nach
`Contents/Helpers/iperf3`, signiert es mit der Identität der App (Release: Hardened Runtime und sicherer Zeitstempel) und legt die Lizenz als
`iperf3-LICENSE.txt` in die Ressourcen.

**Lizenz:** iperf3 steht unter der BSD-3-Clause-Lizenz (ESnet / Lawrence Berkeley National
Laboratory). Bei Weitergabe muss der Lizenztext beiliegen – das übernimmt die Build-Phase.

Die App ist nicht sandboxed, weil sie Kindprozesse (iperf3) startet, ICMP-Sockets öffnet und die
ARP-Tabelle liest; Administratorrechte braucht sie nicht.

## Release als DMG

```bash
Scripts/make-release.sh
```

Das Skript baut iperf3 (falls noch nicht vorhanden), die App im Release-Modus mit eingebettetem
iperf3 und erzeugt `build/Netfang-<Version>.dmg` mit Verknüpfung zum Programme-Ordner sowie eine
`.sha256`-Datei. Installation: DMG öffnen, Netfang in „Programme“ ziehen.

**Gatekeeper:** Ohne Apple-Developer-ID wird ad hoc signiert. Auf dem bauenden Mac läuft die App
direkt. Auf anderen Macs blockiert macOS eine aus dem Internet geladene, nicht notarisierte App
beim ersten Start; sie lässt sich dann unter *Systemeinstellungen ▸ Datenschutz & Sicherheit ▸
Trotzdem öffnen* freigeben (oder per `xattr -dr com.apple.quarantine /Applications/Netfang.app`).

Damit die App überall ohne Warnung startet, braucht es eine Mitgliedschaft im Apple Developer
Program und ein Zertifikat *Developer ID Application*. Dann signiert und notarisiert das Skript
automatisch:

```bash
xcrun notarytool store-credentials netfang-notary --apple-id <Apple-ID> --team-id <TEAMID>
```

```bash
NETFANG_SIGN_IDENTITY="Developer ID Application: Name (TEAMID)" NETFANG_TEAM_ID=TEAMID NETFANG_NOTARY_PROFILE=netfang-notary Scripts/make-release.sh
```

App und eingebettetes iperf3 werden dabei mit Hardened Runtime und sicherem Zeitstempel signiert,
das DMG wird notarisiert und „gestapelt“ (stapler), sodass es auch offline geprüft werden kann.

**Veröffentlichen auf GitHub:** Unter *Releases ▸ Draft a new release* einen Tag (z. B. `v0.1`)
anlegen und `Netfang-0.1.dmg` plus `.sha256` als Assets hochladen.

## Berechtigungen

- **Lokales Netzwerk:** macOS fragt beim ersten Zugriff (Bonjour, Speedtest, Scan). Ohne
  Freigabe sind keine Messungen im LAN möglich.
- **Eingehende Verbindungen:** Beim Start des integrierten Servers fragt ggf. die
  macOS-Firewall.
- **WLAN-Name (SSID):** macOS gibt ihn nur mit Ortungsberechtigung frei. Netfang fordert diese
  nicht an und zeigt stattdessen „Von macOS verborgen“. Signal, Rauschen, Kanal, Band und
  Senderate sind ohne Berechtigung verfügbar.

## Architektur

MVVM mit Dependency Injection über Service-Protokolle, Swift 6 Strict Concurrency.

```
Netfang/
  App/              App-Einstieg, AppEnvironment (DI-Container), Sidebar-Navigation
  Models/           SwiftData-Modelle (NetworkDevice, MeasurementRecord), Konfigurationen, Messpunkte
  Core/
    Measurement/    Einheiten, Formatierung, Statistik, Einbruchserkennung, Downsampling
    Networking/     getifaddrs, SystemConfiguration, CoreWLAN, IP-Hilfen
    Discovery/      Gerätesuche, ARP-Tabelle (sysctl), Herstellerdatenbank
    Persistence/    SwiftData-Store, Export (CSV/JSON/PNG), Schlüsselbund
    ProcessManagement/ Kindprozesse (ManagedProcess), iperf3-Suche, Ruhezustand
  Services/
    IPerfService/   Client, Server, Argumente, JSON-Stream-Parser, Protokoll-Probe
    ThroughputService/ SSH- und HTTP-Durchsatztest, Erkennung der Messarten
    PingService/    ICMP (ohne Root, SOCK_DGRAM), TCP-Handshake
    BonjourService/ NWBrowser + DNSServiceResolve, Server-Ankündigung
    SMBService/     Dateiübertragungstest, Volume-Erkennung
  Features/         Je Bereich View + ViewModel
  DesignSystem/     Karten, Kennzahlen, Diagramme
NetfangTests/       Swift-Testing-Suite inkl. echter iperf3-Mitschnitte (Fixtures)
```

Wichtige Entscheidungen (ausführlich in `docs/IMPLEMENTATION_PLAN.md`):

- **iperf3 als Kindprozess** mit `--json-stream --forceflush`: jede Intervallzeile kommt sofort
  an und wird live geparst. Abbruch beendet den Prozess (SIGTERM, nach 2 s SIGKILL); beim
  Beenden der App werden alle Kindprozesse sauber gestoppt.
- **Server-Prüfung ohne Testlauf:** Netfang spricht den Anfang des iperf3-Kontrollprotokolls
  (Cookie senden, Statusbyte lesen) und unterscheidet so *bereit*, *belegt*, *Port zu*,
  *nicht erreichbar* und *anderer Dienst* – mit passender Fehlermeldung und Verweis auf den
  Einrichtungsassistenten.
- **Keine simulierten oder geglätteten Werte:** Diagramme zeigen die Rohwerte; der gleitende
  Durchschnitt ist eine optionale Zusatzlinie. Werte, die eine Methode nicht liefert (z. B.
  Jitter bei TCP), werden als nicht verfügbar markiert statt geschätzt.
- **Endergebnis = Empfängerseite**, wie iperf3 es selbst ausweist.
- **Dezimale Einheiten** (1 Gbit/s = 10⁹ bit/s); 2,5/5/10 GbE werden exakt angezeigt.
- **Lange Messreihen** werden für die Anzeige in Zeitabschnitte mit Min/Max/Mittel
  zusammengefasst, sodass kurze Einbrüche sichtbar bleiben; gespeichert werden alle Rohwerte.

## Tests

```bash
swift test
```

- **Unit-Tests:** Parser gegen echte iperf3-3.21-Ausgaben (TCP, bidirektional, UDP, UDP
  reverse, Fehler, Server-Mitschnitt), Argumente, Validierung, Statistik, Einheiten,
  Einbruchserkennung, Downsampling, ICMP-Prüfsumme (RFC 1071), Subnetz-Berechnung,
  MAC/OUI, CSV/JSON-Export.
- **Integrationstests** (auf Loopback): Prozessverwaltung und Abbruch, ICMP-Ping, TCP-Probe,
  iperf3-Server-Probe, Client-Läufe für alle Richtungen, UDP mit Jitter/Verlust,
  Fehlerklassifizierung, Dateiübertragung inkl. Aufräumen nach Abbruch.
- **SSH und HTTP:** SSH-Tests laufen gegen ein Ersatz-`ssh`, das den Befehl lokal ausführt
  (Upload, Download, beides, Passwortübergabe, Fehlerklassifizierung); HTTP-Tests gegen einen
  lokalen Testserver (wiederholte Downloads, Statusfehler, Ablehnung komprimierter Antworten).
  Dazu die Erkennung von SSH-Banner und offenen Ports.
- **Abgleich mit direktem iperf3:** derselbe Test einmal mit `iperf3 -J` und einmal durch
  Netfang; Endergebnis und Mittel der Live-Intervalle müssen übereinstimmen.

Die iperf3-Tests werden übersprungen, wenn kein iperf3 gefunden wird.

## Grenzen der Messungen

- iPerf3 misst den Netzwerkdurchsatz zwischen zwei Endpunkten. Die CPU des Gegenübers (z. B.
  ein älterer Raspberry Pi) kann das Ergebnis begrenzen.
- SSH verschlüsselt die Daten. Auf schwachen Geräten kann die CPU das Ergebnis unter die
  Netzwerkgeschwindigkeit drücken; Netfang weist im Ergebnis darauf hin.
- HTTP misst nur den Download. Bei kleinen Dateien kosten die Pausen zwischen den Abrufen etwas
  Durchsatz; Netfang warnt bei Dateien unter 50 MB.
- Der SMB-Test umgeht den lokalen Cache (`F_NOCACHE`, `fsync`), den RAM-Cache des NAS kann der
  Mac aber nicht steuern. Für realistische Lesewerte eine Dateigröße über dem RAM des NAS wählen.
- Die WLAN-Senderate ist die aktuell ausgehandelte PHY-Rate, nicht der erreichbare Durchsatz.
- Der Subnetz-Scan findet nur Geräte, die auf ICMP antworten oder bereits in der ARP-Tabelle
  stehen; er ist auf eine einstellbare Adresszahl begrenzt.

## Datenschutz

Keine Netzwerkzugriffe außerhalb des LAN, keine Analyse- oder Absturzberichte. Messungen und die
SSH-`known_hosts` liegen in `~/Library/Application Support/Netfang/`, SSH-Passwörter nur im
macOS-Schlüsselbund (nur auf diesem Mac, nur bei entsperrtem Gerät). Eine importierte IEEE-Herstellerliste wird ebenfalls
nur dort gespeichert.
