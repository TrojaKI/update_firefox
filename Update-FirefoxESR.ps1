#Requires -Version 5.1
<#
.SYNOPSIS
    Silently updates Mozilla Firefox ESR on a Windows Terminal Server.

.DESCRIPTION
    Checks the currently installed Firefox ESR version against the latest available
    version from Mozilla's Product Details API. If a newer version is available,
    downloads the installer, verifies its SHA256 checksum, and performs a silent
    installation without creating any shortcuts. Designed to run as a scheduled task.

.PARAMETER InstallDir
    Target installation directory. Default: D:\apps\Mozilla Firefox

.PARAMETER LogFile
    Path to the log file. Default: D:\Logs\FirefoxESR-Update.log

.PARAMETER TempDir
    Directory for temporary files (installer, INI). Default: $env:TEMP

.PARAMETER Language
    Firefox installer language. Default: en-US

.PARAMETER Architecture
    Installer architecture. Default: win64

.PARAMETER LogRetentionDays
    Number of days to keep old log files. Default: 30

.PARAMETER ForceClose
    If specified, terminates running firefox.exe processes before installing.
    Use only during maintenance windows - do NOT use on active Terminal Server sessions.

.PARAMETER WhatIf
    Performs version check only. Does not download or install anything.

.EXAMPLE
    .\Update-FirefoxESR.ps1 -WhatIf
    Checks versions and logs the result without making any changes.

.EXAMPLE
    .\Update-FirefoxESR.ps1 -LogFile "C:\Logs\firefox.log" -ForceClose
    Runs a full update, closing Firefox if running, with a custom log path.

.NOTES
    Exit Codes:
      0 - No update needed or update completed successfully
      1 - Failed to determine installed version (includes missing admin rights)
      2 - Failed to retrieve latest version from Mozilla API
      3 - Download error or SHA256 checksum mismatch
      4 - Installation error
      5 - Firefox is running and -ForceClose was not specified
#>

param(
    [string]$InstallDir       = "D:\apps\Mozilla Firefox",
    [string]$LogFile          = "D:\Logs\FirefoxESR-Update.log",
    [string]$TempDir          = $env:TEMP,
    [string]$Language         = "en-US",
    [string]$Architecture     = "win64",
    [int]   $LogRetentionDays = 30,
    [switch]$ForceClose,
    [switch]$WhatIf
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Force TLS 1.2 for all web requests - required for Mozilla CDN
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# Mozilla Product Details API endpoint
$ApiUrl = 'https://product-details.mozilla.org/1.0/firefox_versions.json'

# Download URL template - VERSION must include the "esr" suffix (e.g. "128.15.0esr")
$DownloadUrlTemplate = 'https://releases.mozilla.org/pub/firefox/releases/{0}/{1}/{2}/Firefox%20Setup%20{0}.exe'

# SHA256 checksum file URL template
$ChecksumUrlTemplate = 'https://releases.mozilla.org/pub/firefox/releases/{0}/SHA256SUMS'

#region Helper Functions

function Write-Log {
    <#
    .SYNOPSIS
        Writes a timestamped entry to the log file and to the console.
    #>
    param(
        [Parameter(Mandatory)]
        [string]$Message,

        [ValidateSet('INFO', 'WARN', 'ERROR')]
        [string]$Level = 'INFO'
    )

    $timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $line = "[$timestamp] [$Level] $Message"

    # Ensure log directory exists before first write
    $logDir = Split-Path -Parent $LogFile
    if ($logDir -and -not (Test-Path -LiteralPath $logDir)) {
        New-Item -ItemType Directory -Path $logDir -Force | Out-Null
    }

    Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8
    Write-Host $line
}

function Test-AdminPrivileges {
    <#
    .SYNOPSIS
        Returns $true if the current process has administrator privileges.
    #>
    $identity  = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-InstalledFirefoxVersion {
    <#
    .SYNOPSIS
        Reads the installed Firefox ESR version from the Windows registry.
        Falls back to reading the FileVersion of firefox.exe in the install directory.

    .OUTPUTS
        [System.Version] The installed version, or $null if Firefox is not installed.
    #>

    # Primary: registry key written by the Firefox installer (64-bit entry)
    $regPaths = @(
        'HKLM:\SOFTWARE\Mozilla\Mozilla Firefox ESR',
        'HKLM:\SOFTWARE\WOW6432Node\Mozilla\Mozilla Firefox ESR',
        # Some Firefox ESR installs register without the " ESR" suffix
        'HKLM:\SOFTWARE\Mozilla\Mozilla Firefox',
        'HKLM:\SOFTWARE\WOW6432Node\Mozilla\Mozilla Firefox'
    )

    foreach ($regPath in $regPaths) {
        if (Test-Path -LiteralPath $regPath) {
            try {
                $currentVersion = (Get-ItemProperty -LiteralPath $regPath).CurrentVersion
                if ($currentVersion) {
                    # Registry value may contain build metadata; keep only first three parts
                    $versionString = ($currentVersion -split ' ')[0].TrimEnd('esr', 'b', 'a')
                    return [System.Version]$versionString
                }
            }
            catch {
                # Key exists but property is missing or malformed - try next path
            }
        }
    }

    # Fallback: read FileVersion from the executable in the configured install directory
    $exePath = Join-Path $InstallDir 'firefox.exe'
    if (Test-Path -LiteralPath $exePath) {
        try {
            $fileVersion = (Get-Item -LiteralPath $exePath).VersionInfo.FileVersion
            if ($fileVersion) {
                $versionString = ($fileVersion -split ' ')[0]
                return [System.Version]$versionString
            }
        }
        catch {
            # Fall through to "not found" handling below
        }
    }

    return $null
}

function Get-LatestESRVersion {
    <#
    .SYNOPSIS
        Queries Mozilla's Product Details API and returns the latest ESR version.

    .OUTPUTS
        [hashtable] with keys:
          - Version    [System.Version]  - comparable version object (suffix stripped)
          - VersionRaw [string]          - original string including "esr" suffix, for URLs
    #>

    function Convert-ToVersionInfo {
        param(
            [Parameter(Mandatory)]
            [string]$RawVersion,

            [Parameter(Mandatory)]
            [string]$Source
        )

        $versionString = $RawVersion.Trim().ToLower() -replace 'esr$', ''

        try {
            $parsedVersion = [System.Version]$versionString
        }
        catch {
            return $null
        }

        return [PSCustomObject]@{
            Version    = $parsedVersion
            VersionRaw = $RawVersion.Trim()
            Source     = $Source
        }
    }

    $candidates = @()

    # Query API with explicit no-cache headers + cache-busting query parameter.
    # Some enterprise proxies can otherwise serve stale version metadata.
    $cacheBuster = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $apiUri = "$($ApiUrl)?ts=$cacheBuster"
    $headers = @{
        'Cache-Control' = 'no-cache, no-store, must-revalidate'
        'Pragma'        = 'no-cache'
        'Expires'       = '0'
    }

    $response = Invoke-RestMethod -Uri $apiUri -Headers $headers -UseBasicParsing

    # Prefer ESR keys only (e.g. FIREFOX_ESR, FIREFOX_ESR115), then pick the highest semantic version.
    foreach ($property in $response.PSObject.Properties) {
        if ($property.Name -match '^FIREFOX_ESR(\d+)?$' -and $property.Value) {
            $candidate = Convert-ToVersionInfo -RawVersion $property.Value -Source "Mozilla API ($($property.Name))"
            if ($candidate) {
                $candidates += $candidate
            }
        }
    }

    # Fallback source: download redirect endpoint usually points to latest ESR build folder.
    try {
        $redirectProbeUrl = "https://download.mozilla.org/?product=firefox-esr-latest-ssl&os=$Architecture&lang=$Language"

        $request = [System.Net.HttpWebRequest]::Create($redirectProbeUrl)
        $request.Method = 'HEAD'
        $request.AllowAutoRedirect = $false
        $request.Timeout = 15000

        $redirectResponse = $request.GetResponse()
        $redirectLocation = $redirectResponse.Headers['Location']
        $redirectResponse.Close()

        if ($redirectLocation -and $redirectLocation -match '/releases/([^/]+)/') {
            $redirectRawVersion = $matches[1]
            $redirectCandidate = Convert-ToVersionInfo -RawVersion $redirectRawVersion -Source 'download.mozilla.org redirect'
            if ($redirectCandidate) {
                $candidates += $redirectCandidate
            }
        }
    }
    catch {
        # Non-fatal: API data may still be sufficient.
    }

    if (-not $candidates) {
        throw "Could not determine latest ESR version from Mozilla endpoints."
    }

    $best = $candidates | Sort-Object -Property Version -Descending | Select-Object -First 1

    Write-Log "Latest ESR source: $($best.Source)"

    return @{
        Version    = $best.Version
        VersionRaw = $best.VersionRaw
    }
}

function Get-InstallerChecksum {
    <#
    .SYNOPSIS
        Downloads the Mozilla SHA256SUMS file and extracts the expected checksum
        for the specific architecture/language installer.

    .PARAMETER VersionRaw
        Version string including "esr" suffix (e.g. "128.15.0esr").

    .OUTPUTS
        [string] The expected SHA256 hash (lowercase hex, 64 characters).
    #>
    param(
        [Parameter(Mandatory)]
        [string]$VersionRaw
    )

    $checksumUrl = $ChecksumUrlTemplate -f $VersionRaw

    Write-Log "Downloading checksum file from: $checksumUrl"

    $checksumContent = Invoke-WebRequest -Uri $checksumUrl -UseBasicParsing |
                       Select-Object -ExpandProperty Content

    # Each line: "<hash>  <path>" - find the line for our exact installer path
    $targetPath = "$Architecture/$Language/Firefox Setup $VersionRaw.exe"

    $matchedLine = $checksumContent -split "`n" |
                   Where-Object { $_ -match [regex]::Escape($targetPath) } |
                   Select-Object -First 1

    if (-not $matchedLine) {
        throw "Could not find checksum for '$targetPath' in the SHA256SUMS file."
    }

    # Extract the hex hash (first token on the line)
    $hash = ($matchedLine.Trim() -split '\s+')[0].ToLower()

    if ($hash.Length -ne 64) {
        throw "Extracted checksum has unexpected length ($($hash.Length) chars): $hash"
    }

    return $hash
}

function Invoke-FirefoxUpdate {
    <#
    .SYNOPSIS
        Downloads the Firefox ESR installer, verifies its checksum, and installs silently.

    .PARAMETER VersionRaw
        Version string including "esr" suffix (e.g. "128.15.0esr").
    #>
    param(
        [Parameter(Mandatory)]
        [string]$VersionRaw
    )

    $downloadUrl  = $DownloadUrlTemplate -f $VersionRaw, $Architecture, $Language
    $installerName = "Firefox Setup $VersionRaw.exe"
    $installerPath = Join-Path $TempDir $installerName
    $iniPath       = Join-Path $TempDir 'firefox-install.ini'

    try {
        # --- Step 1: Get expected checksum ---
        $expectedHash = Get-InstallerChecksum -VersionRaw $VersionRaw

        # --- Step 2: Download installer ---
        Write-Log "Downloading installer from: $downloadUrl"

        # Use Invoke-WebRequest for binary download; OutFile handles large files efficiently
        Invoke-WebRequest -Uri $downloadUrl -OutFile $installerPath -UseBasicParsing

        if (-not (Test-Path -LiteralPath $installerPath)) {
            throw "Installer file not found after download: $installerPath"
        }

        $installerSize = (Get-Item -LiteralPath $installerPath).Length
        Write-Log "Download complete. Size: $([Math]::Round($installerSize / 1MB, 2)) MB"

        # --- Step 3: Verify SHA256 checksum ---
        Write-Log "Verifying SHA256 checksum..."

        $actualHash = (Get-FileHash -LiteralPath $installerPath -Algorithm SHA256).Hash.ToLower()

        if ($actualHash -ne $expectedHash) {
            throw "Checksum mismatch!`n  Expected: $expectedHash`n  Actual:   $actualHash"
        }

        Write-Log "Checksum verified: $actualHash"

        # --- Step 4: Create silent install INI ---
        # Firefox 62+ reads installation settings from an INI file passed via /INI=
        # CLI switches like /InstallDirectoryPath are no longer supported.
        $iniContent = @"
[Install]
InstallDirectoryPath=$InstallDir
DesktopShortcut=false
StartMenuShortcut=false
TaskbarShortcut=false
QuickLaunchShortcut=false
PrivateBrowsingShortcut=false
MaintenanceService=false
"@
        Set-Content -LiteralPath $iniPath -Value $iniContent -Encoding ASCII
        Write-Log "Created install INI: $iniPath"

        # --- Step 5: Run silent installer ---
        Write-Log "Starting silent installation to: $InstallDir"

        $process = Start-Process `
            -FilePath $installerPath `
            -ArgumentList "/S", "/INI=`"$iniPath`"" `
            -Wait `
            -PassThru `
            -NoNewWindow

        if ($process.ExitCode -ne 0) {
            throw "Installer exited with code: $($process.ExitCode)"
        }

        Write-Log "Installation completed successfully."
    }
    finally {
        # --- Cleanup: always remove temp files, even on error ---
        foreach ($tempFile in @($installerPath, $iniPath)) {
            if (Test-Path -LiteralPath $tempFile) {
                Remove-Item -LiteralPath $tempFile -Force -ErrorAction SilentlyContinue
                Write-Log "Removed temporary file: $tempFile"
            }
        }
    }
}

function Remove-OldLogs {
    <#
    .SYNOPSIS
        Deletes log files in the same directory as $LogFile that are older than
        $LogRetentionDays days. Only files with a .log extension are affected.
    #>

    $logDir = Split-Path -Parent $LogFile

    if (-not $logDir -or -not (Test-Path -LiteralPath $logDir)) {
        return
    }

    $cutoff   = (Get-Date).AddDays(-$LogRetentionDays)
    $oldLogs  = Get-ChildItem -LiteralPath $logDir -Filter '*.log' |
                Where-Object { $_.LastWriteTime -lt $cutoff }

    foreach ($file in $oldLogs) {
        Remove-Item -LiteralPath $file.FullName -Force -ErrorAction SilentlyContinue
        Write-Log "Removed old log file: $($file.Name)"
    }
}

#endregion Helper Functions

#region Main Execution

Write-Log "=========================================="
Write-Log "Firefox ESR Update Script started"
Write-Log "InstallDir : $InstallDir"
Write-Log "WhatIf     : $($WhatIf.IsPresent)"
Write-Log "ForceClose : $($ForceClose.IsPresent)"

# --- Check 1: Administrator privileges ---
# Registry reads and software installation both require elevation.
if (-not (Test-AdminPrivileges)) {
    Write-Log "Script is not running with administrator privileges. Elevation required." -Level 'ERROR'
    exit 1
}

# --- Check 2: Firefox process check ---
# On a Terminal Server, killing firefox.exe would interrupt active user sessions.
# Only force-close when the operator explicitly passes -ForceClose (e.g. maintenance window).
$firefoxProcesses = Get-Process -Name 'firefox' -ErrorAction SilentlyContinue

if ($firefoxProcesses) {
    if ($ForceClose) {
        Write-Log "Firefox is running. -ForceClose specified - terminating processes." -Level 'WARN'
        $firefoxProcesses | Stop-Process -Force
        Start-Sleep -Seconds 3  # Give the OS a moment to release file locks
        Write-Log "Firefox processes terminated."
    }
    else {
        Write-Log "Firefox is currently running. Use -ForceClose to override. Exiting." -Level 'WARN'
        exit 5
    }
}

# --- Check 3: Installed version ---
Write-Log "Reading installed Firefox ESR version..."

$installedVersion = $null
try {
    $installedVersion = Get-InstalledFirefoxVersion
}
catch {
    Write-Log "Exception while reading installed version: $_" -Level 'ERROR'
    exit 1
}

if ($installedVersion) {
    Write-Log "Installed version: $installedVersion"
}
else {
    # Firefox is not installed at all - treat as version 0.0.0 so the update proceeds
    Write-Log "Firefox ESR does not appear to be installed. Proceeding with fresh installation."
    $installedVersion = [System.Version]'0.0.0'
}

# --- Check 4: Latest available version ---
Write-Log "Querying Mozilla API for latest ESR version..."

$latestInfo = $null
try {
    $latestInfo = Get-LatestESRVersion
}
catch {
    Write-Log "Exception while querying Mozilla API: $_" -Level 'ERROR'
    exit 2
}

Write-Log "Latest ESR version: $($latestInfo.Version) (raw: $($latestInfo.VersionRaw))"

# --- Check 5: Version comparison ---
# Use [System.Version] objects for correct numeric comparison (not lexicographic string compare).
if ($installedVersion -ge $latestInfo.Version) {
    Write-Log "Firefox ESR is up to date. No action required."
    Remove-OldLogs
    exit 0
}

Write-Log "Update available: $installedVersion -> $($latestInfo.Version)"

# --- Check 6: WhatIf mode - stop here without making any changes ---
if ($WhatIf) {
    Write-Log "WhatIf mode: skipping download and installation."
    exit 0
}

# --- Step 7-11: Download, verify, install, cleanup ---
try {
    Invoke-FirefoxUpdate -VersionRaw $latestInfo.VersionRaw
}
catch {
    # Distinguish download/checksum errors (exit 3) from install errors (exit 4).
    # The exception message set in Invoke-FirefoxUpdate makes this deterministic.
    $msg = $_.Exception.Message
    Write-Log "Update failed: $msg" -Level 'ERROR'

    if ($msg -match 'Checksum|download|Download|not found after') {
        exit 3
    }
    else {
        exit 4
    }
}

# --- Step 12: Log rotation ---
Remove-OldLogs

Write-Log "Firefox ESR update to version $($latestInfo.Version) completed successfully."
Write-Log "=========================================="

exit 0

#endregion Main Execution
