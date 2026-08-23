# Firefox ESR Auto-Updater – Claude Code Project

## Projektübersicht

Dieses Projekt entwickelt ein einzelnes PowerShell-Script, das automatisch prüft ob eine neue Version von Mozilla Firefox ESR verfügbar ist, und diese bei Bedarf lautlos installiert. Das Script ist für den Einsatz im Windows Task Scheduler auf einem Terminal Server ausgelegt.

## Ziel

Ein einzelnes, robustes PowerShell-Script (`Update-FirefoxESR.ps1`), das:

1. Die aktuell installierte Firefox ESR Version ausliest
2. Die neueste verfügbare ESR-Version von Mozilla abruft (via Mozilla Product Details API)
3. Bei einer neueren Version den Installer herunterlädt (englisch, 64-bit)
4. Firefox ESR **silent** in `D:\apps\Mozilla Firefox` installiert
5. **Keine** Desktop-Shortcuts, Menü-Shortcuts oder sonstige Verknüpfungen erstellt
6. Alle Aktionen in einer Log-Datei protokolliert
7. Sauber exit codes zurückgibt (für Task Scheduler Monitoring)

## Verzeichnis-Layout

```
firefox-esr-updater/
├── CLAUDE.md                   ← Diese Datei (Projektdokumentation & Anweisungen)
├── Update-FirefoxESR.ps1       ← Das fertige PowerShell-Script (ZIEL)
└── docs/
    └── TaskScheduler-Setup.md  ← Anleitung zur Einbindung in Windows Task Scheduler
```

## Spezifikationen

### Installationsverzeichnis
```
D:\apps\Mozilla Firefox
```

### Mozilla Product Details API
- ESR-Version abrufen: `https://product-details.mozilla.org/1.0/firefox_versions.json`
- Feld: `FIREFOX_ESR`
- Download-URL Schema: `https://releases.mozilla.org/pub/firefox/releases/{VERSION}/win64/en-US/Firefox%20Setup%20{VERSION}.exe`

### Installationsparameter (Mozilla NSIS Installer)
```
/S                              # Silent install
/InstallDirectoryPath="D:\apps\Mozilla Firefox"
-ms                             # No shortcuts (Mozilla-spezifisch)
```

### Zusätzliche Shortcut-Unterdrückung via INI
Eine `install.ini` Datei wird temporär erstellt mit:
```ini
[Install]
; Keine Shortcuts
QuickLaunchShortcut=false
DesktopShortcut=false
StartMenuShortcuts=false
```

### Logging
- Log-Pfad: `D:\Logs\FirefoxESR-Update.log` (konfigurierbar)
- Format: `[YYYY-MM-DD HH:MM:SS] [LEVEL] Message`
- Log Rotation: Logs älter als 30 Tage werden gelöscht

### Exit Codes
| Code | Bedeutung |
|------|-----------|
| 0 | Kein Update nötig oder Update erfolgreich |
| 1 | Fehler beim Abrufen der aktuellen Version |
| 2 | Fehler beim Abrufen der Online-Version |
| 3 | Download-Fehler |
| 4 | Installations-Fehler |
| 5 | Firefox läuft noch (offene Sessions auf Terminal Server) |

### Firefox-Prozess-Handling (Terminal Server)
- Vor der Installation prüfen ob `firefox.exe` läuft
- Falls ja: Warnung loggen und mit Exit Code 5 beenden (KEIN Forcekill auf Terminal Server!)
- Alternativ: Konfigurierbarer Parameter `-ForceClose` für Maintenance-Fenster

## Arbeitsanweisungen für Claude Code

### Phase 1: PLAN MODE (Pflicht)
1. Alle Spezifikationen aus dieser CLAUDE.md lesen
2. Mozilla Product Details API Struktur verstehen
3. NSIS Installer Silent-Parameter für Firefox recherchieren/bestätigen
4. Installations-INI Optionen klären
5. Einen detaillierten Implementierungsplan präsentieren BEVOR Code geschrieben wird
6. Plan vom Benutzer bestätigen lassen

### Phase 2: Implementierung
1. Script-Gerüst mit Parametern und Logging-Funktion
2. Versions-Vergleich Logik (Version-Objekte, nicht String-Vergleich!)
3. Download-Logik mit Fehlerbehandlung und Checksum-Verifikation (SHA256 von Mozilla)
4. Silent-Install Logik mit INI-Datei
5. Cleanup (Temp-Dateien, alte Logs)
6. Task Scheduler Dokumentation
7. erstelle FirefoxESR-Update-Task.xml für den Import

### Phase 3: Validierung
1. Script mit `-WhatIf` Parameter testen (nur prüfen, nicht installieren)
2. Alle Exit Codes verifizieren
3. Log-Ausgabe prüfen

## Konfigurierbare Parameter im Script

```powershell
param(
    [string]$InstallDir    = "D:\apps\Mozilla Firefox",
    [string]$LogFile       = "D:\Logs\FirefoxESR-Update.log",
    [string]$TempDir       = $env:TEMP,
    [string]$Language      = "en-US",
    [string]$Architecture  = "win64",
    [int]$LogRetentionDays = 30,
    [switch]$ForceClose,      # Offene Firefox-Prozesse beenden (Vorsicht auf TS!)
    [switch]$WhatIf           # Nur prüfen, nicht installieren
)
```

## Coding Style

- **All comments in the PowerShell script must be written in English**
- Use clear, concise comments explaining the *why*, not just the *what*

## Wichtige Hinweise

- **Terminal Server**: Niemals aktive Benutzersitzungen unterbrechen ohne explizites `-ForceClose`
- **TLS**: `[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12` setzen
- **Proxy**: Script soll System-Proxy respektieren (kein explizites Proxy-Handling nötig)
- **Berechtigungen**: Script muss als Administrator laufen (Prüfung einbauen)
- **Checksum**: SHA256-Hash von Mozilla herunterladen und vor Installation verifizieren

## Task Scheduler Einbindung

- Trigger: Wöchentlich (z.B. Sonntag 03:00 Uhr)
- Ausführen als: `DOMAIN\service_user`
- PowerShell Aufruf:
  ```
  powershell.exe -NonInteractive -ExecutionPolicy Bypass -File "D:\apps\scripts\Update-FirefoxESR.ps1"
  ```
- "Bei Fehler neu starten": Nein
- "Aufgabe beenden wenn länger als": 1 Stunde

## Wiki / Second Brain

Projektwissen (Architektur, ADRs, Log, offene Fragen) liegt im Obsidian-Vault:
`~/Documents/Obsidian/second_brain/02 Projects/RIT Firefox ESR Updater/`
(`index.md` · `overview.md` · `architecture.md` · `decisions.md` · `log.md` · `open_questions.md`).
Nach abgeschlossenen Arbeitsschritten dort `log.md` nachziehen (Skill `/log-obsidian`),
neue Architektur-Entscheidungen als ADR in `decisions.md`.

