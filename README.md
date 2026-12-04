# Parsec Display Watcher

**English** | [简体中文](README.zh-CN.md)

**Free, lightweight Privacy Mode for Parsec on Windows** — automatically blacks out your physical monitors during remote Parsec sessions by switching Windows to a temporary software virtual display, restores your monitor layout on disconnect, and **optionally locks your PC automatically (`-LockOnDisconnect`)**.

When you connect to your Windows PC via Parsec, the host screen stays visible to anyone nearby unless you pay for Parsec's **Privacy Mode** (Parsec Warp/Teams) or use hardware workarounds. This background watcher provides a native, zero-cost alternative: as soon as a Parsec client connects, it creates a Parsec virtual display and disables all physical monitor outputs so your physical screens lose signal and go dark. Once the last client disconnects, it restores your exact single- or multi-monitor layout, removes the virtual display, and—if enabled—immediately locks Windows so your PC is never left unlocked unattended.

## Key Features & Workflow

- **Blackout Privacy Mode (Free)**: Automatically disables physical display outputs on connect—no Parsec Warp subscription or HDMI dummy plug required. If a physical monitor is re-enabled mid-session, the watcher re-applies virtual-display-only without overwriting the saved pre-connection snapshot.
- **Auto-Lock on Disconnect (`-LockOnDisconnect`)**: Optionally locks Windows (`LockWorkStation`) *before* restoring your physical monitors when the last Parsec client disconnects or the Parsec host restarts during a session, so physical screens never briefly flash an unlocked desktop—even if display restoration fails.
- **Zero-Config Multi-Monitor Restore**: Automatically snapshots and restores single-monitor, dual-monitor, and multi-monitor layouts via native Windows DisplayConfig APIs.

### How It Works

1. **On connect**: Saves your active Windows display topology, creates a temporary Parsec Virtual Display (`PSCCDD0`), and switches Windows to **Virtual Display Only**—turning off physical monitors. If the initial switch hits a transient failure, the watcher retries with bounded backoff and stops immediately if all clients disconnect.
2. **During session**: Keeps the virtual display alive cleanly in the background and monitors active outputs so any re-enabled physical display is immediately turned off again without losing the original layout snapshot. If the watcher itself restarts mid-session, it recovers connected clients from the host log instead of turning physical screens back on, while still restoring pending layouts when Parsec is offline.
3. **On disconnect**: When `-LockOnDisconnect` is enabled, locks Windows first and waits briefly for the lock transition; because Windows blocks display topology changes while locked, it immediately removes the virtual display so physical screens show the lock screen, then finishes restoring the exact saved multi-monitor layout as soon as Windows is unlocked. Otherwise, it restores the saved layout and removes the virtual display right away.

## Requirements

- Windows 10 21H2 or later with a working Windows Parsec host.
- **Parsec Virtual Display Driver** installed (available under **Settings → Host** in Parsec). [VDD installation guide](https://support.parsec.app/hc/en-us/articles/32381178803604-VDD-Overview-Prerequisites-and-Installation)
- Windows PowerShell 5.1 (built into Windows) or PowerShell 7.2+, along with Windows Task Scheduler and Windows Script Host (built into Windows).

This project uses the existing Parsec driver and native Windows DisplayConfig APIs—no HDMI dummy plug, MultiMonitorTool, extra Windows service, or paid Parsec subscription required. Let this tool manage the Parsec virtual display exclusively; if another tool already has a Parsec virtual display active, the watcher preserves the current layout and logs the conflict.

## Installation & Usage

Clone the repository into a local folder you plan to keep (if you downloaded it via GitHub's **Download ZIP**, run `Unblock-File *.ps1` inside the folder after extracting). Start the Parsec host, open **PowerShell** (built-in Windows PowerShell 5.1 or PowerShell 7) in the same Windows user desktop session, and run:

> **Note for Windows PowerShell 5.1:** Fresh Windows installations default to the `Restricted` execution policy. If running `.ps1` scripts is blocked, run `Set-ExecutionPolicy -Scope CurrentUser RemoteSigned` once first.

```powershell
.\Watch-ParsecDisplay.ps1 -Check
.\Manage-ParsecDisplay.ps1
```

`-Check` verifies the host log path, active display count, and virtual display driver access. Running `Manage-ParsecDisplay.ps1` registers and immediately starts the **Parsec Display Watcher** logon task, which runs hidden whenever you sign in to Windows. If a task with the same name already belongs to another copy, the installer preserves it—uninstall or remove the old task before migrating.

By default, the watcher picks the most recently modified host log between `%APPDATA%\Parsec\log.txt` and `%ProgramData%\Parsec\log.txt`. If both exist, check **Help → Log File Host** in Parsec and pass that path explicitly when installing. [Parsec Windows log locations](https://support.parsec.app/hc/en-us/articles/32381199341716-Parsec-App-for-Windows)

```powershell
.\Manage-ParsecDisplay.ps1 -LogPath 'C:\Path\To\Parsec\log.txt'
.\Manage-ParsecDisplay.ps1 -LockOnDisconnect
.\Manage-ParsecDisplay.ps1 -Action Status
```

Pass `-LockOnDisconnect` during installation if you want Windows to automatically lock the workstation when the last Parsec client disconnects or the Parsec host restarts mid-session (before restoring your local monitors). To change installation options later, uninstall first and reinstall.

After installation, connect and disconnect once from another device to verify that the remote client gets video while your physical monitors turn off and restore afterward. When the watcher starts, it checks the Parsec host log (and whether the host is running in the current boot) to recover any active session without blindly lighting up physical screens, or to restore a pending layout if offline. Switching occurs right after Parsec completes the connection, so physical screens may briefly show the desktop before turning off; standby timing depends on the monitor itself.

## Testing, Recovery & Uninstall

While operating locally—with the scheduled task stopped and no remote clients connected—you can run a one-shot switch test. Your physical screens will briefly turn off and then automatically restore:

```powershell
.\Watch-ParsecDisplay.ps1 -TestSwitch
```

Status logs and temporary topology snapshots are stored outside the repository in `%LOCALAPPDATA%\ParsecDisplayWatcher`. On restore, the watcher replays the saved display layout (with fallback retries if display modes shift). If a monitor was unplugged, moved to another port, or its GPU driver restarted during a session, the exact layout may not be fully recoverable. After stopping the task, you can retry restoring a pending snapshot with:

```powershell
.\Watch-ParsecDisplay.ps1 -Restore
```

Uninstalling stops and unregisters the logon task installed by this copy and attempts to restore any pending layout. Parsec, the virtual display driver, and local status logs remain managed by the user.

```powershell
.\Manage-ParsecDisplay.ps1 -Action Uninstall
```

## Project Files

| File | Purpose |
| --- | --- |
| `Watch-ParsecDisplay.ps1` | Tails the Parsec host log, tracks connected clients, and orchestrates switching and restoration. |
| `DisplayTopology.cs` | Saves, switches, and restores monitor layouts via Windows DisplayConfig, verifying active outputs by device path. |
| `ParsecVirtualDisplay.cs` | Creates, keeps alive, and releases the virtual display through the installed Parsec VDD driver. |
| `Start-ParsecDisplay.js` | Launches the background watcher with a hidden window. |
| `Manage-ParsecDisplay.ps1` | Checks prerequisites and installs, inspects, or uninstalls the current user's scheduled task. |

Virtual display protocol reference: [nomi-san/parsec-vdd](https://github.com/nomi-san/parsec-vdd/blob/main/core/parsec-vdd.h). This project is an independent implementation; the Parsec host and display driver are provided by Parsec.
