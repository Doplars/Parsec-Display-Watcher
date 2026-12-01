# Parsec Display Watcher

**English** | [简体中文](README.zh-CN.md)

**Free, lightweight Privacy Mode for Parsec on Windows** — automatically blacks out your physical monitors during remote Parsec sessions by switching Windows to a temporary software virtual display, restores your monitor layout on disconnect, and **optionally locks your PC automatically (`-LockOnDisconnect`)**.

When you connect to your Windows PC via Parsec, the host screen stays visible to anyone nearby unless you pay for Parsec's **Privacy Mode** (Parsec Warp/Teams) or use hardware workarounds. This background watcher provides a native, zero-cost alternative: as soon as a Parsec client connects, it creates a Parsec virtual display and disables all physical monitor outputs so your physical screens lose signal and go dark. Once the last client disconnects, it restores your exact single- or multi-monitor layout, removes the virtual display, and—if enabled—immediately locks Windows so your PC is never left unlocked unattended.

## Key Features & Workflow

- **Blackout Privacy Mode (Free)**: Automatically disables physical display outputs on connect—no Parsec Warp subscription or HDMI dummy plug required.
- **Auto-Lock on Disconnect (`-LockOnDisconnect`)**: Optionally locks Windows (`LockWorkStation`) right after restoring your physical monitors when the last Parsec client disconnects, preventing anyone near the host from accessing an unlocked session.
- **Zero-Config Multi-Monitor Restore**: Automatically snapshots and restores single-monitor, dual-monitor, and multi-monitor layouts via native Windows DisplayConfig APIs.

### How It Works

1. **On connect**: Saves your active Windows display topology, creates a temporary Parsec Virtual Display (`PSCCDD0`), and switches Windows to **Virtual Display Only**—turning off physical monitors.
2. **During session**: Keeps the virtual display alive cleanly in the background while you stream normally from your phone, tablet, or laptop.
3. **On disconnect**: Restores your saved single-monitor or multi-monitor layout, removes the virtual display, and **automatically locks Windows** (when installed with `-LockOnDisconnect`).

## Requirements

- Windows 10 21H2 or later with a working Windows Parsec host.
- **Parsec Virtual Display Driver** installed (available under **Settings → Host** in Parsec). [VDD installation guide](https://support.parsec.app/hc/en-us/articles/32381178803604-VDD-Overview-Prerequisites-and-Installation)
- PowerShell 7.2 or later, along with Windows Task Scheduler and Windows Script Host (built into Windows).

This project uses the existing Parsec driver and native Windows DisplayConfig APIs—no HDMI dummy plug, MultiMonitorTool, extra Windows service, or paid Parsec subscription required. Let this tool manage the Parsec virtual display exclusively; if another tool already has a Parsec virtual display active, the watcher preserves the current layout and logs the conflict.

## Installation & Usage

Clone the repository into a local folder you plan to keep (if you downloaded it via GitHub's **Download ZIP**, run `Unblock-File *.ps1` inside the folder after extracting). Start the Parsec host, open **PowerShell 7** in the same Windows user desktop session, and run:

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

Pass `-LockOnDisconnect` during installation if you want Windows to automatically lock the workstation after the last Parsec client disconnects (right after restoring your local monitors). To change installation options later, uninstall first and reinstall.

After installation, connect and disconnect once from another device to verify that the remote client gets video while your physical monitors turn off and restore afterward. The watcher only processes new log entries written after startup. Switching occurs right after Parsec completes the connection, so physical screens may briefly show the desktop before turning off; standby timing depends on the monitor itself.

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
