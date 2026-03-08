# Task Scheduler Setup – Firefox ESR Auto-Updater

This document describes how to set up the Windows Task Scheduler task that runs
`Update-FirefoxESR.ps1` automatically.

---

## Prerequisites

- The script file must be placed at `D:\apps\scripts\Update-FirefoxESR.ps1`
  (or adjust the path in the task action accordingly).
- The service account `DOMAIN\service_user` must have:
  - **Local Administrator** rights on the terminal server (required for registry
    reads and software installation).
  - **Read/Write** access to the log directory `D:\Logs\`.
  - **Read/Execute** access to `D:\apps\scripts\`.
- PowerShell 5.1 or later must be available (`powershell.exe`).

---

## Creating the Task (GUI)

### 1. Open Task Scheduler

```
Start → Administrative Tools → Task Scheduler
```

Or run `taskschd.msc` from a Run dialog.

### 2. Create a New Task

In the **Actions** pane on the right, click **Create Task…** (not "Create Basic Task").

### 3. General Tab

| Field | Value |
|---|---|
| Name | `Firefox ESR Auto-Update` |
| Description | `Checks for and silently installs Firefox ESR updates.` |
| Security options – Run as | `DOMAIN\service_user` |
| Run whether user is logged on or not | Selected |
| Run with highest privileges | **Checked** (required for elevation) |
| Configure for | Windows Server (your OS version) |

### 4. Triggers Tab

Click **New…** and configure:

| Field | Value |
|---|---|
| Begin the task | On a schedule |
| Settings | Weekly |
| Start | `03:00:00` (choose a low-traffic maintenance window) |
| Recur every | 1 week |
| On | Sunday |
| Enabled | Checked |

### 5. Actions Tab

Click **New…** and configure:

| Field | Value |
|---|---|
| Action | Start a program |
| Program/script | `powershell.exe` |
| Add arguments | `-NonInteractive -ExecutionPolicy Bypass -File "D:\apps\scripts\Update-FirefoxESR.ps1"` |
| Start in | `D:\apps\scripts` |

> **Note:** Do not wrap the `-File` path in extra quotes inside the argument box —
> Task Scheduler passes the argument string as-is to the process.

### 6. Conditions Tab

| Field | Value |
|---|---|
| Start only if the computer is on AC power | **Unchecked** (server is always on AC) |
| Wake the computer to run this task | **Unchecked** |
| Start only if the following network connection is available | Any connection (or leave default) |

### 7. Settings Tab

| Field | Value |
|---|---|
| Allow task to be run on demand | Checked (useful for manual testing) |
| Run task as soon as possible after a scheduled start is missed | Checked |
| If the task fails, restart every | **Do not restart** (leave unchecked) |
| Stop the task if it runs longer than | 1 hour |
| If the running task does not end when requested, force it to stop | Checked |
| If the task is already running | Do not start a new instance |

### 8. Save the Task

Click **OK** and enter the service account password when prompted.

---

## Creating the Task (PowerShell / Unattended)

Run the following on the server as Administrator to create the task via PowerShell:

```powershell
$action = New-ScheduledTaskAction `
    -Execute 'powershell.exe' `
    -Argument '-NonInteractive -ExecutionPolicy Bypass -File "D:\apps\scripts\Update-FirefoxESR.ps1"' `
    -WorkingDirectory 'D:\apps\scripts'

$trigger = New-ScheduledTaskTrigger `
    -Weekly `
    -DaysOfWeek Sunday `
    -At '03:00'

$settings = New-ScheduledTaskSettingsSet `
    -ExecutionTimeLimit (New-TimeSpan -Hours 1) `
    -MultipleInstances IgnoreNew `
    -RunOnlyIfNetworkAvailable `
    -StartWhenAvailable

$principal = New-ScheduledTaskPrincipal `
    -UserId 'DOMAIN\service_user' `
    -LogonType Password `
    -RunLevel Highest

Register-ScheduledTask `
    -TaskName 'Firefox ESR Auto-Update' `
    -Description 'Checks for and silently installs Firefox ESR updates.' `
    -Action $action `
    -Trigger $trigger `
    -Settings $settings `
    -Principal $principal `
    -Force
```

---

## Monitoring Exit Codes

The script returns a well-defined exit code that Task Scheduler records as the
**Last Run Result**.

| Exit Code | Meaning | Action Required |
|---|---|---|
| `0x0` (0) | Success – up to date or updated | None |
| `0x1` (1) | Failed to read installed version or missing admin rights | Check registry / service account |
| `0x2` (2) | Failed to query Mozilla API | Check network / proxy / TLS |
| `0x3` (3) | Download failed or checksum mismatch | Check network; retry manually |
| `0x4` (4) | Installation failed | Check installer logs; rerun manually |
| `0x5` (5) | Firefox is running; update skipped | Schedule outside business hours, or add `-ForceClose` |

In Task Scheduler, navigate to the task's **History** tab (enable history via
*Action → Enable All Tasks History* if it is turned off) to see exit codes for
each run.

---

## Manual Test Run

To test the script without making any changes:

```powershell
powershell.exe -NonInteractive -ExecutionPolicy Bypass `
    -File "D:\apps\scripts\Update-FirefoxESR.ps1" -WhatIf
```

To check the exit code after a test run:

```powershell
$LASTEXITCODE
```

To view the log:

```powershell
Get-Content "D:\Logs\FirefoxESR-Update.log" -Tail 50
```

---

## Forcing an Update During a Maintenance Window

If Firefox is open and an immediate update is required (e.g., a critical security
patch), use the `-ForceClose` switch. **This terminates all firefox.exe processes
on the server, including active user sessions. Coordinate with users before running.**

```powershell
powershell.exe -NonInteractive -ExecutionPolicy Bypass `
    -File "D:\apps\scripts\Update-FirefoxESR.ps1" -ForceClose
```

---

## Log Rotation

The script automatically deletes `.log` files in the log directory that are older
than 30 days (configurable via `-LogRetentionDays`). No additional cleanup job is
required.
