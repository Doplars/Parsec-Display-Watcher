#Requires -Version 5.1
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
$watcherScript = Join-Path $repoRoot 'Watch-ParsecDisplay.ps1'

# Load production functions and C# types without launching the background loop.
. $watcherScript -LockOnDisconnect

$script:passed = 0
$script:failed = 0
$script:mock = @{}

function Assert-True([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw "Assertion failed: $Message" }
}

function Assert-Equal($Actual, $Expected, [string]$Message) {
    if ($Actual -ne $Expected) {
        throw "Assertion failed ($Message): expected '$Expected', actual '$Actual'"
    }
}

function New-FakeVirtualDisplay {
    param([scriptblock]$OnDispose)
    $obj = [pscustomobject]@{
        Healthy   = $true
        Disposed  = $false
        OnDispose = $OnDispose
    }
    $obj | Add-Member -MemberType ScriptMethod -Name CheckHealth -Value {
        if (-not $this.Healthy) { throw [System.ComponentModel.Win32Exception]::new(6, 'Invalid handle') }
    } -Force
    $obj | Add-Member -MemberType ScriptMethod -Name Dispose -Value {
        if (-not $this.Disposed) {
            $this.Disposed = $true
            if ($this.OnDispose) { & $this.OnDispose }
        }
    } -Force
    return $obj
}

function Invoke-TestCase([string]$Name, [scriptblock]$Body) {
    $tempDir = Join-Path ([IO.Path]::GetTempPath()) ('pdw-test-' + [Guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($tempDir)
    try {
        $script:state = Join-Path $tempDir 'state'
        $script:snapshot = Join-Path $script:state 'restore-topology.bin'
        $script:status = Join-Path $script:state 'status.log'
        [void][IO.Directory]::CreateDirectory($script:state)

        $script:virtualDisplay = $null
        $script:virtualTarget = $null
        Reset-SwitchRetryState
        Reset-ReapplyState
        $script:deferredRestorePending = $false
        $script:deferredRestoreLogged = $false
        $script:restoreFailed = $false
        $script:hostOfflineTicks = 0
        $script:mock = @{}

        & $Body $tempDir
        Write-Host "[PASS] $Name"
        $script:passed++
    } catch {
        Write-Host "[FAIL] $Name -> $($_.Exception.Message)" -ForegroundColor Red
        $script:failed++
    } finally {
        if ($script:virtualDisplay) {
            try { $script:virtualDisplay.Dispose() } catch {}
            $script:virtualDisplay = $null
        }
        Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# 0. Direct C# IsSessionLocked smoke check (read-only on current unlocked desktop)
Invoke-TestCase 'C# DisplayTopology.IsSessionLocked returns false on active desktop' {
    param($dir)
    Assert-Equal ([DisplayTopology]::IsSessionLocked()) $false 'Current session should be unlocked'
}

# 1a. Requirement 1: Online physical display re-enable re-applies virtual-only without overwriting snapshot
Invoke-TestCase 'Req1: Online physical monitor re-enabled triggers virtual-only re-apply without overwriting snapshot' {
    param($dir)
    $logFile = Join-Path $dir 'parsec.log'
    $script:mock = @{
        Now             = [datetime]::new(2026, 12, 1, 12, 0, 0)
        PhysicalActive  = $true
        VirtualAttached = $false
        VirtualOnly     = $false
        SaveCount       = 0
        OnlyCount       = 0
    }

    function script:Get-CurrentTime { $script:mock.Now }
    function script:Wait-Milliseconds([int]$Milliseconds) { }
    function script:Test-ParsecHostRunning { $true }
    function script:Get-SystemBootTime { $script:mock.Now.AddHours(-2) }
    function script:Test-SessionLocked { $false }
    function script:Get-AvailableMonitors {
        $list = @('DELA001')
        if ($script:mock.VirtualAttached) { $list += 'PSCCDD0' }
        $list
    }
    function script:Get-ActiveMonitors {
        if ($script:mock.VirtualOnly -and -not $script:mock.PhysicalActive) { return @('\\?\DISPLAY#PSCCDD0#mock') }
        if ($script:mock.VirtualAttached -and $script:mock.PhysicalActive -and $script:mock.VirtualOnly) { return @('\\?\DISPLAY#DELA001#mock', '\\?\DISPLAY#PSCCDD0#mock') }
        return @('\\?\DISPLAY#DELA001#mock')
    }
    function script:Save-DisplayTopology([string]$Path) {
        $script:mock.SaveCount++
        [IO.File]::WriteAllText($Path, 'ORIGINAL-SNAPSHOT-BYTES')
    }
    function script:New-VirtualDisplay {
        $script:mock.VirtualAttached = $true
        New-FakeVirtualDisplay -OnDispose { $script:mock.VirtualAttached = $false; $script:mock.VirtualOnly = $false }
    }
    function script:Set-OnlyDisplay([string]$MonitorId) {
        $script:mock.OnlyCount++
        $script:mock.PhysicalActive = $false
        $script:mock.VirtualOnly = $true
        '\\?\DISPLAY#PSCCDD0#mock'
    }
    function script:Restore-DisplayTopology([string]$Path, [bool]$AllowChanges, [bool]$UseDatabase) {
        $script:mock.PhysicalActive = $true
        $script:mock.VirtualOnly = $false
        @('\\?\DISPLAY#DELA001#mock')
    }
    function script:Invoke-LockWorkStation { }

    Set-Content -LiteralPath $logFile -Value "[D 2026-12-01 10:00:00] log: Parsec release16`n"
    $ws = Initialize-WatcherSession -InitialLogPath $logFile

    Add-Content -LiteralPath $logFile -Value "[I 2026-12-01 12:00:01] User#1001 connected.`n"
    Step-WatcherCycle -StateObj $ws
    Assert-Equal $script:mock.SaveCount 1 'Snapshot saved once on connect'
    Assert-Equal $script:mock.OnlyCount 1 'Only applied once on connect'
    Assert-Equal ([IO.File]::ReadAllText($script:snapshot)) 'ORIGINAL-SNAPSHOT-BYTES' 'Original snapshot written'

    # Simulate physical monitor turning back on mid-session (e.g. Extend/wakeup)
    $script:mock.PhysicalActive = $true
    Step-WatcherCycle -StateObj $ws
    Assert-Equal $script:mock.OnlyCount 2 'Virtual-only re-applied after physical monitor woke up'
    Assert-Equal $script:mock.SaveCount 1 'Snapshot MUST NOT be overwritten during online re-apply'
    Assert-Equal ([IO.File]::ReadAllText($script:snapshot)) 'ORIGINAL-SNAPSHOT-BYTES' 'Original snapshot intact'
    Assert-True (Test-VirtualDisplayOnlyActive) 'Virtual display is only active output again'
}

# 1b. Requirement 1: Lock screen access denied during online re-apply does not crash or spam, resumes on unlock
Invoke-TestCase 'Req1: Online re-apply defers cleanly while locked on AccessDenied and resumes on unlock' {
    param($dir)
    $logFile = Join-Path $dir 'parsec.log'
    $script:mock = @{
        Now             = [datetime]::new(2026, 12, 1, 12, 0, 0)
        Locked          = $false
        PhysicalActive  = $true
        VirtualAttached = $false
        VirtualOnly     = $false
        OnlyCalls       = 0
    }

    function script:Get-CurrentTime { $script:mock.Now }
    function script:Wait-Milliseconds([int]$Milliseconds) { }
    function script:Test-ParsecHostRunning { $true }
    function script:Get-SystemBootTime { $script:mock.Now.AddHours(-2) }
    function script:Test-SessionLocked { $script:mock.Locked }
    function script:Get-AvailableMonitors { if ($script:mock.VirtualAttached) { @('DELA001', 'PSCCDD0') } else { @('DELA001') } }
    function script:Get-ActiveMonitors {
        if ($script:mock.VirtualOnly -and -not $script:mock.PhysicalActive) { return @('\\?\DISPLAY#PSCCDD0#mock') }
        return @('\\?\DISPLAY#DELA001#mock', '\\?\DISPLAY#PSCCDD0#mock')
    }
    function script:Save-DisplayTopology([string]$Path) { [IO.File]::WriteAllText($Path, 'ORIG') }
    function script:New-VirtualDisplay { $script:mock.VirtualAttached = $true; New-FakeVirtualDisplay -OnDispose { $script:mock.VirtualAttached = $false } }
    function script:Set-OnlyDisplay([string]$MonitorId) {
        $script:mock.OnlyCalls++
        if ($script:mock.Locked) { throw [System.ComponentModel.Win32Exception]::new(5, 'Access is denied') }
        $script:mock.PhysicalActive = $false
        $script:mock.VirtualOnly = $true
        '\\?\DISPLAY#PSCCDD0#mock'
    }
    function script:Restore-DisplayTopology([string]$Path, [bool]$AllowChanges, [bool]$UseDatabase) { @('\\?\DISPLAY#DELA001#mock') }
    function script:Invoke-LockWorkStation { }

    Set-Content -LiteralPath $logFile -Value "[D 2026-12-01 10:00:00] log: Parsec release16`n"
    $ws = Initialize-WatcherSession -InitialLogPath $logFile
    Add-Content -LiteralPath $logFile -Value "[I 2026-12-01 12:00:01] User#1001 connected.`n"
    Step-WatcherCycle -StateObj $ws
    Assert-Equal $script:mock.OnlyCalls 1 'Initial switch succeeded'

    # Now session locks and physical output activates
    $script:mock.Locked = $true
    $script:mock.PhysicalActive = $true
    Step-WatcherCycle -StateObj $ws
    Step-WatcherCycle -StateObj $ws
    Step-WatcherCycle -StateObj $ws
    Assert-Equal $script:mock.OnlyCalls 2 'Should not spam Set-OnlyDisplay repeatedly while locked'
    Assert-True (Test-Path -LiteralPath $script:snapshot) 'Snapshot preserved while locked'

    # Unlock: should immediately re-apply
    $script:mock.Locked = $false
    Step-WatcherCycle -StateObj $ws
    Assert-Equal $script:mock.OnlyCalls 3 'Re-applied immediately upon unlock'
    Assert-True (Test-VirtualDisplayOnlyActive) 'Virtual-only restored after unlock'
}

# 2a. Requirement 2: Lock precedes restore, waits for async LockWorkStation, defers SetDisplayConfig while locked, completes on unlock
Invoke-TestCase 'Req2: Lock runs before restore, waits for async lock, closes VDD while locked, restores on unlock' {
    param($dir)
    $logFile = Join-Path $dir 'parsec.log'
    $script:mock = @{
        Now             = [datetime]::new(2026, 12, 1, 12, 0, 0)
        Order           = [Collections.Generic.List[string]]::new()
        LockCalls       = 0
        LockPending     = $false
        LockPollCount   = 0
        Locked          = $false
        VirtualAttached = $false
        PhysicalActive  = $true
    }

    function script:Get-CurrentTime { $script:mock.Now }
    function script:Wait-Milliseconds([int]$Milliseconds) { $script:mock.Now = $script:mock.Now.AddMilliseconds($Milliseconds) }
    function script:Test-ParsecHostRunning { $true }
    function script:Get-SystemBootTime { $script:mock.Now.AddHours(-2) }
    function script:Test-SessionLocked {
        if ($script:mock.LockPending -and -not $script:mock.Locked) {
            $script:mock.LockPollCount++
            if ($script:mock.LockPollCount -ge 3) {
                $script:mock.Locked = $true
                $script:mock.LockPending = $false
            }
        }
        $script:mock.Locked
    }
    function script:Invoke-LockWorkStation {
        $script:mock.LockCalls++
        $script:mock.LockPending = $true
        $script:mock.LockPollCount = 0
        $script:mock.Order.Add('LOCK_CALL')
    }
    function script:Get-AvailableMonitors { if ($script:mock.VirtualAttached) { @('DELA001', 'PSCCDD0') } else { @('DELA001') } }
    function script:Get-ActiveMonitors {
        if (-not $script:mock.PhysicalActive) { return @('\\?\DISPLAY#PSCCDD0#mock') }
        return @('\\?\DISPLAY#DELA001#mock')
    }
    function script:Save-DisplayTopology([string]$Path) { [IO.File]::WriteAllText($Path, 'ORIG-MULTI') }
    function script:New-VirtualDisplay {
        $script:mock.VirtualAttached = $true
        New-FakeVirtualDisplay -OnDispose {
            $script:mock.VirtualAttached = $false
            $script:mock.PhysicalActive = $true
            $script:mock.Order.Add('VDD_DISPOSE')
        }
    }
    function script:Set-OnlyDisplay([string]$MonitorId) { $script:mock.PhysicalActive = $false; '\\?\DISPLAY#PSCCDD0#mock' }
    function script:Restore-DisplayTopology([string]$Path, [bool]$AllowChanges, [bool]$UseDatabase) {
        $script:mock.Order.Add("RESTORE_TRY(locked=$($script:mock.Locked))")
        if ($script:mock.Locked) { throw [System.ComponentModel.Win32Exception]::new(5, 'Access is denied') }
        $script:mock.PhysicalActive = $true
        @('\\?\DISPLAY#DELA001#mock')
    }

    Set-Content -LiteralPath $logFile -Value "[D 2026-12-01 10:00:00] log: Parsec release16`n"
    $ws = Initialize-WatcherSession -InitialLogPath $logFile
    Add-Content -LiteralPath $logFile -Value "[I 2026-12-01 12:00:01] User#1001 connected.`n"
    Step-WatcherCycle -StateObj $ws

    # Last client disconnects
    Add-Content -LiteralPath $logFile -Value "[I 2026-12-01 12:00:10] User#1001 disconnected.`n"
    Step-WatcherCycle -StateObj $ws

    Assert-Equal $script:mock.Order[0] 'LOCK_CALL' 'LockWorkStation called first'
    Assert-Equal $script:mock.Order[1] 'RESTORE_TRY(locked=True)' 'Restore waited until async lock took effect'
    Assert-Equal $script:mock.Order[2] 'VDD_DISPOSE' 'Virtual display removed so physical monitor shows lock screen'
    Assert-True (Test-Path -LiteralPath $script:snapshot) 'Snapshot kept until unlock for exact layout restore'
    Assert-Equal $script:mock.VirtualAttached $false 'Virtual display handle closed'

    # Subsequent tick while still locked should NOT re-lock or spam restore
    Step-WatcherCycle -StateObj $ws
    Assert-Equal $script:mock.LockCalls 1 'Should not call LockWorkStation again while waiting for unlock'
    Assert-Equal $script:mock.Order.Count 3 'Should not retry SetDisplayConfig while locked'

    # User unlocks PC locally
    $script:mock.Locked = $false
    Step-WatcherCycle -StateObj $ws
    Assert-Equal $script:mock.LockCalls 1 'Unlock restore must not re-lock'
    Assert-Equal $script:mock.Order[3] 'RESTORE_TRY(locked=False)' 'Exact layout restored upon unlock'
    Assert-True (-not (Test-Path -LiteralPath $script:snapshot)) 'Snapshot removed after unlock restore'
}

# 2b. Requirement 2: Restore failure on disconnect & host restart NEVER skips lock and does not crash watcher
Invoke-TestCase 'Req2: Restore failure on disconnect and host restart still locks workstation and keeps watcher alive' {
    param($dir)
    $logFile = Join-Path $dir 'parsec.log'
    $script:mock = @{
        Now             = [datetime]::new(2026, 12, 1, 12, 0, 0)
        LockCalls       = 0
        Locked          = $false
        VirtualAttached = $false
        PhysicalActive  = $true
        Order           = [Collections.Generic.List[string]]::new()
    }

    function script:Get-CurrentTime { $script:mock.Now }
    function script:Wait-Milliseconds([int]$Milliseconds) { }
    function script:Test-ParsecHostRunning { $true }
    function script:Get-SystemBootTime { $script:mock.Now.AddHours(-2) }
    function script:Test-SessionLocked { $script:mock.Locked }
    function script:Invoke-LockWorkStation { $script:mock.LockCalls++; $script:mock.Locked = $true; $script:mock.Order.Add('LOCK') }
    function script:Get-AvailableMonitors { if ($script:mock.VirtualAttached) { @('DELA001', 'PSCCDD0') } else { @('DELA001') } }
    function script:Get-ActiveMonitors { if (-not $script:mock.PhysicalActive) { @('\\?\DISPLAY#PSCCDD0#mock') } else { @('\\?\DISPLAY#DELA001#mock') } }
    function script:Save-DisplayTopology([string]$Path) { [IO.File]::WriteAllText($Path, 'ORIG') }
    function script:New-VirtualDisplay { $script:mock.VirtualAttached = $true; New-FakeVirtualDisplay -OnDispose { $script:mock.VirtualAttached = $false } }
    function script:Set-OnlyDisplay([string]$MonitorId) { $script:mock.PhysicalActive = $false; '\\?\DISPLAY#PSCCDD0#mock' }
    function script:Restore-DisplayTopology([string]$Path, [bool]$AllowChanges, [bool]$UseDatabase) {
        $script:mock.Order.Add('RESTORE_FAIL')
        throw [System.ComponentModel.Win32Exception]::new(31, 'A device attached to the system is not functioning')
    }

    Set-Content -LiteralPath $logFile -Value "[D 2026-12-01 10:00:00] log: Parsec release16`n"
    $ws = Initialize-WatcherSession -InitialLogPath $logFile

    # Case A: Client disconnect with non-lock restore failure
    Add-Content -LiteralPath $logFile -Value "[I 2026-12-01 12:00:01] User#1001 connected.`n"
    Step-WatcherCycle -StateObj $ws
    Add-Content -LiteralPath $logFile -Value "[I 2026-12-01 12:00:05] User#1001 disconnected.`n"
    Step-WatcherCycle -StateObj $ws
    Assert-Equal $script:mock.LockCalls 1 'Lock executed on disconnect despite restore error'
    Assert-Equal $script:mock.Order[0] 'LOCK' 'Lock ran before restore on disconnect'
    Assert-True ($script:restoreFailed) 'Restore failure recorded without throwing out of Step-WatcherCycle'

    # Case B: New client connects, then Parsec host restarts while restore fails
    $script:mock.Locked = $false
    $script:mock.Order.Clear()
    Add-Content -LiteralPath $logFile -Value "[I 2026-12-01 12:00:10] User#1002 connected.`n"
    Step-WatcherCycle -StateObj $ws
    Add-Content -LiteralPath $logFile -Value "[D 2026-12-01 12:00:15] log: Parsec release16`n"
    Step-WatcherCycle -StateObj $ws
    Assert-Equal $script:mock.LockCalls 2 'Lock executed on host restart despite restore error'
    Assert-Equal $script:mock.Order[0] 'LOCK' 'Lock ran before restore on host restart'
    Assert-Equal $ws.Clients.Count 0 'Clients cleared on host restart'
}

# 3a. Requirement 3: Watcher restart while client is online preserves snapshot and does NOT restore physical screens
Invoke-TestCase 'Req3: Watcher restart while online recovers clients, skips restore, preserves snapshot, restores on later disconnect' {
    param($dir)
    $logFile = Join-Path $dir 'parsec.log'
    $script:mock = @{
        Now             = [datetime]::new(2026, 12, 1, 12, 0, 0)
        RestoreCalls    = 0
        SaveCalls       = 0
        OnlyCalls       = 0
        VirtualAttached = $false
        PhysicalActive  = $true
    }

    function script:Get-CurrentTime { $script:mock.Now }
    function script:Wait-Milliseconds([int]$Milliseconds) { }
    function script:Test-ParsecHostRunning { $true }
    function script:Get-SystemBootTime { $script:mock.Now.AddHours(-2) }
    function script:Test-SessionLocked { $false }
    function script:Invoke-LockWorkStation { }
    function script:Get-AvailableMonitors { if ($script:mock.VirtualAttached) { @('DELA001', 'PSCCDD0') } else { @('DELA001') } }
    function script:Get-ActiveMonitors { if (-not $script:mock.PhysicalActive) { @('\\?\DISPLAY#PSCCDD0#mock') } else { @('\\?\DISPLAY#DELA001#mock') } }
    function script:Save-DisplayTopology([string]$Path) { $script:mock.SaveCalls++; [IO.File]::WriteAllText($Path, 'NEW-OVERWRITE') }
    function script:New-VirtualDisplay { $script:mock.VirtualAttached = $true; New-FakeVirtualDisplay -OnDispose { $script:mock.VirtualAttached = $false } }
    function script:Set-OnlyDisplay([string]$MonitorId) { $script:mock.OnlyCalls++; $script:mock.PhysicalActive = $false; '\\?\DISPLAY#PSCCDD0#mock' }
    function script:Restore-DisplayTopology([string]$Path, [bool]$AllowChanges, [bool]$UseDatabase) {
        $script:mock.RestoreCalls++
        $script:mock.PhysicalActive = $true
        @('\\?\DISPLAY#DELA001#mock')
    }

    # Existing snapshot from before crash + log showing client #2002 still connected
    [IO.File]::WriteAllText($script:snapshot, 'ORIGINAL-BEFORE-CRASH')
    Set-Content -LiteralPath $logFile -Value @(
        '[D 2026-12-01 10:00:00] log: Parsec release16'
        '[I 2026-12-01 11:00:00] User#1001 connected.'
        '[I 2026-12-01 11:05:00] User#1001 disconnected.'
        '[I 2026-12-01 11:50:00] User#2002 connected.'
    )

    $ws = Initialize-WatcherSession -InitialLogPath $logFile
    Assert-Equal $ws.Clients.Count 1 'Recovered 1 active client'
    Assert-True ($ws.Clients.Contains('2002')) 'Recovered exact client ID 2002'
    Assert-Equal $script:mock.RestoreCalls 0 'MUST NOT restore physical displays when client is online at startup'
    Assert-Equal $script:mock.SaveCalls 0 'MUST NOT overwrite existing snapshot on online recovery'
    Assert-Equal ([IO.File]::ReadAllText($script:snapshot)) 'ORIGINAL-BEFORE-CRASH' 'Original snapshot untouched'
    Assert-Equal $script:mock.OnlyCalls 1 'Re-established virtual-only display'

    # Later, recovered client disconnects -> restores original snapshot
    Add-Content -LiteralPath $logFile -Value "[I 2026-12-01 12:00:05] User#2002 disconnected.`n"
    Step-WatcherCycle -StateObj $ws
    Assert-Equal $script:mock.RestoreCalls 1 'Restored original layout when recovered client disconnected'
    Assert-True (-not (Test-Path -LiteralPath $script:snapshot)) 'Snapshot cleaned up on disconnect'
}

# 3b. Requirement 3: Offline recovery (Parsec not running OR pre-boot stale log) restores snapshot
Invoke-TestCase 'Req3: Offline startup restores leftover snapshot even if log lacks disconnect line when Parsec is not running' {
    param($dir)
    $logFile = Join-Path $dir 'parsec.log'
    $script:mock = @{
        Now            = [datetime]::new(2026, 12, 1, 12, 0, 0)
        RestoreCalls   = 0
        PhysicalActive = $false
    }

    function script:Get-CurrentTime { $script:mock.Now }
    function script:Wait-Milliseconds([int]$Milliseconds) { }
    function script:Test-ParsecHostRunning { $false }
    function script:Get-SystemBootTime { $script:mock.Now.AddMinutes(-5) }
    function script:Test-SessionLocked { $false }
    function script:Get-AvailableMonitors { @('DELA001') }
    function script:Get-ActiveMonitors { if ($script:mock.PhysicalActive) { @('\\?\DISPLAY#DELA001#mock') } else { @() } }
    function script:Restore-DisplayTopology([string]$Path, [bool]$AllowChanges, [bool]$UseDatabase) {
        $script:mock.RestoreCalls++
        $script:mock.PhysicalActive = $true
        @('\\?\DISPLAY#DELA001#mock')
    }

    [IO.File]::WriteAllText($script:snapshot, 'LEFTOVER-SNAPSHOT')
    Set-Content -LiteralPath $logFile -Value @(
        '[D 2026-12-01 10:00:00] log: Parsec release16'
        '[I 2026-12-01 11:50:00] User#2002 connected.'
    )

    $ws = Initialize-WatcherSession -InitialLogPath $logFile
    Assert-Equal $ws.Clients.Count 0 'Stale connected client cleared because Parsec host is offline'
    Assert-Equal $script:mock.RestoreCalls 1 'Leftover snapshot restored when offline'
    Assert-True (-not (Test-Path -LiteralPath $script:snapshot)) 'Snapshot deleted after offline restore'
}

# 3c. Requirement 3: Pre-boot stale log connection clears clients and restores snapshot even if parsecd started after reboot
Invoke-TestCase 'Req3: Pre-boot stale log connection is treated as offline and restores leftover snapshot' {
    param($dir)
    $logFile = Join-Path $dir 'parsec.log'
    $script:mock = @{
        Now            = [datetime]::new(2026, 12, 1, 12, 0, 0)
        RestoreCalls   = 0
        PhysicalActive = $false
    }

    function script:Get-CurrentTime { $script:mock.Now }
    function script:Wait-Milliseconds([int]$Milliseconds) { }
    function script:Test-ParsecHostRunning { $true }
    function script:Get-SystemBootTime { [datetime]::new(2026, 12, 1, 11, 55, 0) }
    function script:Test-SessionLocked { $false }
    function script:Get-AvailableMonitors { @('DELA001') }
    function script:Get-ActiveMonitors { if ($script:mock.PhysicalActive) { @('\\?\DISPLAY#DELA001#mock') } else { @() } }
    function script:Restore-DisplayTopology([string]$Path, [bool]$AllowChanges, [bool]$UseDatabase) {
        $script:mock.RestoreCalls++
        $script:mock.PhysicalActive = $true
        @('\\?\DISPLAY#DELA001#mock')
    }

    [IO.File]::WriteAllText($script:snapshot, 'PREBOOT-SNAPSHOT')
    Set-Content -LiteralPath $logFile -Value @(
        '[D 2026-12-01 10:00:00] log: Parsec release16'
        '[I 2026-12-01 11:50:00] User#2002 connected.'
    )

    $ws = Initialize-WatcherSession -InitialLogPath $logFile
    Assert-Equal $ws.Clients.Count 0 'Pre-boot connection cleared as stale'
    Assert-Equal $script:mock.RestoreCalls 1 'Leftover snapshot restored after reboot'
    Assert-True (-not (Test-Path -LiteralPath $script:snapshot)) 'Snapshot deleted after reboot restore'
}

# 4a. Requirement 4: Transient first-switch failure performs bounded backoff retries and succeeds
Invoke-TestCase 'Req4: Transient first-switch failure retries with bounded backoff and succeeds' {
    param($dir)
    $logFile = Join-Path $dir 'parsec.log'
    $script:mock = @{
        Now             = [datetime]::new(2026, 12, 1, 12, 0, 0)
        OnlyAttempts    = 0
        VirtualAttached = $false
        PhysicalActive  = $true
    }

    function script:Get-CurrentTime { $script:mock.Now }
    function script:Wait-Milliseconds([int]$Milliseconds) { }
    function script:Test-ParsecHostRunning { $true }
    function script:Get-SystemBootTime { $script:mock.Now.AddHours(-2) }
    function script:Test-SessionLocked { $false }
    function script:Get-AvailableMonitors { if ($script:mock.VirtualAttached) { @('DELA001', 'PSCCDD0') } else { @('DELA001') } }
    function script:Get-ActiveMonitors { if (-not $script:mock.PhysicalActive) { @('\\?\DISPLAY#PSCCDD0#mock') } else { @('\\?\DISPLAY#DELA001#mock') } }
    function script:Save-DisplayTopology([string]$Path) { [IO.File]::WriteAllText($Path, 'ORIG') }
    function script:New-VirtualDisplay { $script:mock.VirtualAttached = $true; New-FakeVirtualDisplay -OnDispose { $script:mock.VirtualAttached = $false } }
    function script:Set-OnlyDisplay([string]$MonitorId) {
        $script:mock.OnlyAttempts++
        if ($script:mock.OnlyAttempts -le 2) { throw [System.ComponentModel.Win32Exception]::new(31, 'Transient modeset failure') }
        $script:mock.PhysicalActive = $false
        '\\?\DISPLAY#PSCCDD0#mock'
    }
    function script:Restore-DisplayTopology([string]$Path, [bool]$AllowChanges, [bool]$UseDatabase) {
        $script:mock.PhysicalActive = $true
        @('\\?\DISPLAY#DELA001#mock')
    }

    Set-Content -LiteralPath $logFile -Value "[D 2026-12-01 10:00:00] log: Parsec release16`n"
    $ws = Initialize-WatcherSession -InitialLogPath $logFile

    Add-Content -LiteralPath $logFile -Value "[I 2026-12-01 12:00:01] User#1001 connected.`n"
    Step-WatcherCycle -StateObj $ws
    Assert-Equal $script:mock.OnlyAttempts 1 'Initial attempt ran'
    Assert-True ($script:switchRetryPending) 'Retry scheduled after failure 1'
    Assert-True (-not (Test-Path -LiteralPath $script:snapshot)) 'Failed initial attempt cleaned up snapshot'

    # 1s later: too early for 2s backoff
    $script:mock.Now = $script:mock.Now.AddSeconds(1)
    Step-WatcherCycle -StateObj $ws
    Assert-Equal $script:mock.OnlyAttempts 1 'Should wait for 2s backoff'

    # +1s (total 2s): retry 1 runs and fails -> next backoff 4s
    $script:mock.Now = $script:mock.Now.AddSeconds(1)
    Step-WatcherCycle -StateObj $ws
    Assert-Equal $script:mock.OnlyAttempts 2 'Retry 1 ran at +2s'
    Assert-True ($script:switchRetryPending) 'Retry 2 scheduled after failure 2'

    # +3s: too early for 4s backoff
    $script:mock.Now = $script:mock.Now.AddSeconds(3)
    Step-WatcherCycle -StateObj $ws
    Assert-Equal $script:mock.OnlyAttempts 2 'Should wait full 4s backoff'

    # +1s (total 4s): retry 2 runs and succeeds!
    $script:mock.Now = $script:mock.Now.AddSeconds(1)
    Step-WatcherCycle -StateObj $ws
    Assert-Equal $script:mock.OnlyAttempts 3 'Retry 2 ran at +4s and succeeded'
    Assert-True (-not $script:switchRetryPending) 'Retry state cleared on success'
    Assert-True (Test-VirtualDisplayOnlyActive) 'Virtual display active after retry success'
}

# 4b. Requirement 4: Max retries bounded AND disconnect cancels pending retries immediately
Invoke-TestCase 'Req4: Retries are bounded and disconnect immediately cancels pending retries' {
    param($dir)
    $logFile = Join-Path $dir 'parsec.log'
    $script:mock = @{
        Now             = [datetime]::new(2026, 12, 1, 12, 0, 0)
        OnlyAttempts    = 0
        LockCalls       = 0
        VirtualAttached = $false
    }

    function script:Get-CurrentTime { $script:mock.Now }
    function script:Wait-Milliseconds([int]$Milliseconds) { }
    function script:Test-ParsecHostRunning { $true }
    function script:Get-SystemBootTime { $script:mock.Now.AddHours(-2) }
    function script:Test-SessionLocked { $true }
    function script:Invoke-LockWorkStation { $script:mock.LockCalls++ }
    function script:Get-AvailableMonitors { if ($script:mock.VirtualAttached) { @('DELA001', 'PSCCDD0') } else { @('DELA001') } }
    function script:Get-ActiveMonitors { @('\\?\DISPLAY#DELA001#mock') }
    function script:Save-DisplayTopology([string]$Path) { [IO.File]::WriteAllText($Path, 'ORIG') }
    function script:New-VirtualDisplay { $script:mock.VirtualAttached = $true; New-FakeVirtualDisplay -OnDispose { $script:mock.VirtualAttached = $false } }
    function script:Set-OnlyDisplay([string]$MonitorId) {
        $script:mock.OnlyAttempts++
        throw [System.ComponentModel.Win32Exception]::new(31, 'Persistent failure')
    }
    function script:Restore-DisplayTopology([string]$Path, [bool]$AllowChanges, [bool]$UseDatabase) { @('\\?\DISPLAY#DELA001#mock') }

    Set-Content -LiteralPath $logFile -Value "[D 2026-12-01 10:00:00] log: Parsec release16`n"
    $ws = Initialize-WatcherSession -InitialLogPath $logFile

    # Subcase A: Disconnect cancels pending retry
    Add-Content -LiteralPath $logFile -Value "[I 2026-12-01 12:00:01] User#1001 connected.`n"
    Step-WatcherCycle -StateObj $ws
    Assert-Equal $script:mock.OnlyAttempts 1 'Initial attempt ran'
    Assert-True ($script:switchRetryPending) 'Retry pending'

    Add-Content -LiteralPath $logFile -Value "[I 2026-12-01 12:00:02] User#1001 disconnected.`n"
    $script:mock.Now = $script:mock.Now.AddSeconds(2)
    Step-WatcherCycle -StateObj $ws
    Assert-Equal $script:mock.OnlyAttempts 1 'Disconnect cancelled retry before it ran'
    Assert-True (-not $script:switchRetryPending) 'Retry flag cleared on disconnect'
    Assert-Equal $script:mock.LockCalls 1 'Lock still ran on disconnect even though switch had failed'

    $script:mock.Now = $script:mock.Now.AddSeconds(60)
    Step-WatcherCycle -StateObj $ws
    Assert-Equal $script:mock.OnlyAttempts 1 'No retries after disconnect'

    # Subcase B: Exhausting bounded retries (1 initial + 4 retries = 5 total)
    $script:mock.OnlyAttempts = 0
    Add-Content -LiteralPath $logFile -Value "[I 2026-12-01 12:01:10] User#1002 connected.`n"
    Step-WatcherCycle -StateObj $ws
    foreach ($sec in @(2, 4, 8, 15, 60, 120)) {
        $script:mock.Now = $script:mock.Now.AddSeconds($sec)
        Step-WatcherCycle -StateObj $ws
    }
    Assert-Equal $script:mock.OnlyAttempts 5 'Total attempts bounded to 1 initial + 4 retries'
    Assert-True (-not $script:switchRetryPending) 'Retry state stops after max retries'
}

# 5a. Review P1-a: Transient Get-ActiveMonitors exception during online check does not crash watcher and recovers on retry
Invoke-TestCase 'P1: Transient ActiveMonitors exception during online check keeps watcher alive and retries' {
    param($dir)
    $logFile = Join-Path $dir 'parsec.log'
    $script:mock = @{
        Now             = [datetime]::new(2026, 12, 1, 12, 0, 0)
        VirtualAttached = $false
        PhysicalActive  = $true
        ThrowQuery      = $false
        OnlyCalls       = 0
    }

    function script:Get-CurrentTime { $script:mock.Now }
    function script:Wait-Milliseconds([int]$Milliseconds) { }
    function script:Test-ParsecHostRunning { $true }
    function script:Get-SystemBootTime { $script:mock.Now.AddHours(-2) }
    function script:Test-SessionLocked { $false }
    function script:Get-AvailableMonitors { if ($script:mock.VirtualAttached) { @('DELA001', 'PSCCDD0') } else { @('DELA001') } }
    function script:Get-ActiveMonitors {
        if ($script:mock.ThrowQuery) { throw [InvalidOperationException]::new('The Windows display topology is changing.') }
        if (-not $script:mock.PhysicalActive) { return @('\\?\DISPLAY#PSCCDD0#mock') }
        return @('\\?\DISPLAY#DELA001#mock', '\\?\DISPLAY#PSCCDD0#mock')
    }
    function script:Save-DisplayTopology([string]$Path) { [IO.File]::WriteAllText($Path, 'ORIG') }
    function script:New-VirtualDisplay { $script:mock.VirtualAttached = $true; New-FakeVirtualDisplay -OnDispose { $script:mock.VirtualAttached = $false } }
    function script:Set-OnlyDisplay([string]$MonitorId) { $script:mock.OnlyCalls++; $script:mock.PhysicalActive = $false; '\\?\DISPLAY#PSCCDD0#mock' }
    function script:Restore-DisplayTopology([string]$Path, [bool]$AllowChanges, [bool]$UseDatabase) { @('\\?\DISPLAY#DELA001#mock') }
    function script:Invoke-LockWorkStation { }

    Set-Content -LiteralPath $logFile -Value "[D 2026-12-01 10:00:00] log: Parsec release16`n"
    $ws = Initialize-WatcherSession -InitialLogPath $logFile
    Add-Content -LiteralPath $logFile -Value "[I 2026-12-01 12:00:01] User#1001 connected.`n"
    Step-WatcherCycle -StateObj $ws
    Assert-Equal $script:mock.OnlyCalls 1 'Initial switch succeeded'

    # Query throws transiently while online -> must NOT throw out of Step-WatcherCycle
    $script:mock.ThrowQuery = $true
    Step-WatcherCycle -StateObj $ws
    Assert-True ($null -ne $script:virtualDisplay) 'Watcher stayed alive and kept virtual display'

    # Query recovers showing physical screen active; after backoff elapses, re-applies virtual-only
    $script:mock.ThrowQuery = $false
    $script:mock.PhysicalActive = $true
    $script:mock.Now = $script:mock.Now.AddSeconds(2)
    Step-WatcherCycle -StateObj $ws
    Assert-Equal $script:mock.OnlyCalls 2 'Re-applied virtual-only after transient query failure cleared'
    Assert-True (Test-VirtualDisplayOnlyActive) 'Virtual display is sole active output again'
}

# 5b. Review P1-b: AvailableMonitors exception inside Close-VirtualDisplay during locked restore still records deferredRestorePending
Invoke-TestCase 'P1: AvailableMonitors exception in Close-VirtualDisplay still sets deferredRestorePending and restores on unlock' {
    param($dir)
    $logFile = Join-Path $dir 'parsec.log'
    $script:mock = @{
        Now             = [datetime]::new(2026, 12, 1, 12, 0, 0)
        Locked          = $false
        VirtualAttached = $false
        PhysicalActive  = $true
        ThrowAvail      = $false
        RestoreCalls    = 0
    }

    function script:Get-CurrentTime { $script:mock.Now }
    function script:Wait-Milliseconds([int]$Milliseconds) { }
    function script:Test-ParsecHostRunning { $true }
    function script:Get-SystemBootTime { $script:mock.Now.AddHours(-2) }
    function script:Test-SessionLocked { $script:mock.Locked }
    function script:Invoke-LockWorkStation { $script:mock.Locked = $true }
    function script:Get-AvailableMonitors {
        if ($script:mock.ThrowAvail) { throw [System.ComponentModel.Win32Exception]::new(5, 'Access is denied') }
        if ($script:mock.VirtualAttached) { @('DELA001', 'PSCCDD0') } else { @('DELA001') }
    }
    function script:Get-ActiveMonitors {
        if (-not $script:mock.PhysicalActive) { return @('\\?\DISPLAY#PSCCDD0#mock') }
        return @('\\?\DISPLAY#DELA001#mock')
    }
    function script:Save-DisplayTopology([string]$Path) { [IO.File]::WriteAllText($Path, 'ORIG') }
    function script:New-VirtualDisplay {
        $script:mock.VirtualAttached = $true
        New-FakeVirtualDisplay -OnDispose { $script:mock.VirtualAttached = $false; $script:mock.PhysicalActive = $true }
    }
    function script:Set-OnlyDisplay([string]$MonitorId) { $script:mock.PhysicalActive = $false; '\\?\DISPLAY#PSCCDD0#mock' }
    function script:Restore-DisplayTopology([string]$Path, [bool]$AllowChanges, [bool]$UseDatabase) {
        $script:mock.RestoreCalls++
        if ($script:mock.Locked) { throw [System.ComponentModel.Win32Exception]::new(5, 'Access is denied') }
        $script:mock.PhysicalActive = $true
        @('\\?\DISPLAY#DELA001#mock')
    }

    Set-Content -LiteralPath $logFile -Value "[D 2026-12-01 10:00:00] log: Parsec release16`n"
    $ws = Initialize-WatcherSession -InitialLogPath $logFile
    Add-Content -LiteralPath $logFile -Value "[I 2026-12-01 12:00:01] User#1001 connected.`n"
    Step-WatcherCycle -StateObj $ws

    # Disconnect while AvailableMonitors throws during Close-VirtualDisplay under lock screen
    $script:mock.ThrowAvail = $true
    Add-Content -LiteralPath $logFile -Value "[I 2026-12-01 12:00:10] User#1001 disconnected.`n"
    Step-WatcherCycle -StateObj $ws
    Assert-True ($script:deferredRestorePending) 'deferredRestorePending MUST be set even if AvailableMonitors throws in Close-VirtualDisplay'
    Assert-True (Test-Path -LiteralPath $script:snapshot) 'Snapshot preserved for unlock'

    # Unlock -> completes deferred restore
    $script:mock.Locked = $false
    $script:mock.ThrowAvail = $false
    Step-WatcherCycle -StateObj $ws
    Assert-True (-not (Test-Path -LiteralPath $script:snapshot)) 'Snapshot restored and removed on unlock'
    Assert-True (-not $script:deferredRestorePending) 'deferredRestorePending cleared after unlock restore'
}

# 5c. Review P2-a: Cross-second disconnect appended right after startup replay is NOT dropped
Invoke-TestCase 'P2: Cross-second disconnect appended between replay cursor and post-replay clock is not dropped' {
    param($dir)
    $logFile = Join-Path $dir 'parsec.log'
    $script:mock = @{
        Now             = [datetime]::new(2026, 12, 1, 12, 0, 2)
        VirtualAttached = $false
        PhysicalActive  = $true
        RestoreCalls    = 0
    }

    function script:Get-CurrentTime { $script:mock.Now }
    function script:Wait-Milliseconds([int]$Milliseconds) { }
    function script:Test-ParsecHostRunning { $true }
    function script:Get-SystemBootTime { $script:mock.Now.AddHours(-2) }
    function script:Test-SessionLocked { $false }
    function script:Invoke-LockWorkStation { }
    function script:Get-AvailableMonitors { if ($script:mock.VirtualAttached) { @('DELA001', 'PSCCDD0') } else { @('DELA001') } }
    function script:Get-ActiveMonitors { if (-not $script:mock.PhysicalActive) { @('\\?\DISPLAY#PSCCDD0#mock') } else { @('\\?\DISPLAY#DELA001#mock') } }
    function script:Save-DisplayTopology([string]$Path) { [IO.File]::WriteAllText($Path, 'ORIG') }
    function script:New-VirtualDisplay { $script:mock.VirtualAttached = $true; New-FakeVirtualDisplay -OnDispose { $script:mock.VirtualAttached = $false } }
    function script:Set-OnlyDisplay([string]$MonitorId) { $script:mock.PhysicalActive = $false; '\\?\DISPLAY#PSCCDD0#mock' }
    function script:Restore-DisplayTopology([string]$Path, [bool]$AllowChanges, [bool]$UseDatabase) {
        $script:mock.RestoreCalls++
        $script:mock.PhysicalActive = $true
        @('\\?\DISPLAY#DELA001#mock')
    }

    # Log ends at 12:00:00 while wall clock is already 12:00:02
    Set-Content -LiteralPath $logFile -Value @(
        '[D 2026-12-01 10:00:00] log: Parsec release16'
        '[I 2026-12-01 12:00:00] User#3001 connected.'
    )
    $ws = Initialize-WatcherSession -InitialLogPath $logFile
    Assert-Equal $ws.Clients.Count 1 'Recovered client at startup'

    # Disconnect with timestamp 12:00:01 (between 12:00:00 replay watermark and 12:00:02 wall clock)
    Add-Content -LiteralPath $logFile -Value "[I 2026-12-01 12:00:01] User#3001 disconnected.`n"
    Step-WatcherCycle -StateObj $ws
    Assert-Equal $ws.Clients.Count 0 'Cross-second disconnect was consumed and not dropped'
    Assert-Equal $script:mock.RestoreCalls 1 'Display restore ran on cross-second disconnect'
}

# 5d. Review P2-b: Post-unlock non-lock deferred restore failure clears deferredRestorePending and does not loop
Invoke-TestCase 'P2: Post-unlock non-lock restore failure clears deferredRestorePending and avoids infinite retry loop' {
    param($dir)
    $logFile = Join-Path $dir 'parsec.log'
    $script:mock = @{
        Now             = [datetime]::new(2026, 12, 1, 12, 0, 0)
        Locked          = $false
        VirtualAttached = $false
        PhysicalActive  = $true
        RestoreCalls    = 0
    }

    function script:Get-CurrentTime { $script:mock.Now }
    function script:Wait-Milliseconds([int]$Milliseconds) { }
    function script:Test-ParsecHostRunning { $true }
    function script:Get-SystemBootTime { $script:mock.Now.AddHours(-2) }
    function script:Test-SessionLocked { $script:mock.Locked }
    function script:Invoke-LockWorkStation { $script:mock.Locked = $true }
    function script:Get-AvailableMonitors { if ($script:mock.VirtualAttached) { @('DELA001', 'PSCCDD0') } else { @('DELA001') } }
    function script:Get-ActiveMonitors { if (-not $script:mock.PhysicalActive) { @('\\?\DISPLAY#PSCCDD0#mock') } else { @('\\?\DISPLAY#DELA001#mock') } }
    function script:Save-DisplayTopology([string]$Path) { [IO.File]::WriteAllText($Path, 'ORIG') }
    function script:New-VirtualDisplay { $script:mock.VirtualAttached = $true; New-FakeVirtualDisplay -OnDispose { $script:mock.VirtualAttached = $false } }
    function script:Set-OnlyDisplay([string]$MonitorId) { $script:mock.PhysicalActive = $false; '\\?\DISPLAY#PSCCDD0#mock' }
    function script:Restore-DisplayTopology([string]$Path, [bool]$AllowChanges, [bool]$UseDatabase) {
        $script:mock.RestoreCalls++
        if ($script:mock.Locked) { throw [System.ComponentModel.Win32Exception]::new(5, 'Access is denied') }
        throw [System.ComponentModel.Win32Exception]::new(31, 'Persistent hardware error')
    }

    Set-Content -LiteralPath $logFile -Value "[D 2026-12-01 10:00:00] log: Parsec release16`n"
    $ws = Initialize-WatcherSession -InitialLogPath $logFile
    Add-Content -LiteralPath $logFile -Value "[I 2026-12-01 12:00:01] User#1001 connected.`n"
    Step-WatcherCycle -StateObj $ws
    Add-Content -LiteralPath $logFile -Value "[I 2026-12-01 12:00:05] User#1001 disconnected.`n"
    Step-WatcherCycle -StateObj $ws
    Assert-True ($script:deferredRestorePending) 'Deferred restore pending while locked'
    Assert-Equal $script:mock.RestoreCalls 1 'Single locked attempt'

    # Unlock -> fails 4 attempts with Win32 error 31
    $script:mock.Locked = $false
    Step-WatcherCycle -StateObj $ws
    Assert-Equal $script:mock.RestoreCalls 5 'Ran 4 restore attempts on unlock (1 locked + 4 unlocked)'
    Assert-True ($script:restoreFailed) 'restoreFailed set'
    Assert-True (-not $script:deferredRestorePending) 'deferredRestorePending cleared after non-lock failure'

    # Subsequent ticks must NOT keep re-running Restore-LocalLayout
    Step-WatcherCycle -StateObj $ws
    Step-WatcherCycle -StateObj $ws
    Assert-Equal $script:mock.RestoreCalls 5 'No repeated restore loops on subsequent ticks'
}

# 15. Audit fix 1: parsecd crash mid-session ends session after offline threshold, locks, and restores
Invoke-TestCase 'Audit: Parsec host crash mid-session triggers lock and layout restore after offline threshold' {
    param($dir)
    $logFile = Join-Path $dir 'parsec.log'
    $script:mock = @{
        Now             = [datetime]::new(2026, 12, 4, 11, 0, 0)
        HostRunning     = $true
        Locked          = $false
        LockCalls       = 0
        PhysicalActive  = $true
        VirtualAttached = $false
        RestoreCalls    = 0
    }

    function script:Get-CurrentTime { $script:mock.Now }
    function script:Wait-Milliseconds([int]$Milliseconds) { }
    function script:Test-ParsecHostRunning { $script:mock.HostRunning }
    function script:Get-SystemBootTime { $script:mock.Now.AddHours(-2) }
    function script:Test-SessionLocked { $script:mock.Locked }
    function script:Invoke-LockWorkStation { $script:mock.LockCalls++; $script:mock.Locked = $true }
    function script:Get-AvailableMonitors { if ($script:mock.VirtualAttached) { @('DELA001', 'PSCCDD0') } else { @('DELA001') } }
    function script:Get-ActiveMonitors { if (-not $script:mock.PhysicalActive) { @('\\?\DISPLAY#PSCCDD0#mock') } else { @('\\?\DISPLAY#DELA001#mock') } }
    function script:Save-DisplayTopology([string]$Path) { [IO.File]::WriteAllText($Path, 'ORIG') }
    function script:New-VirtualDisplay { $script:mock.VirtualAttached = $true; New-FakeVirtualDisplay -OnDispose { $script:mock.VirtualAttached = $false } }
    function script:Set-OnlyDisplay([string]$MonitorId) { $script:mock.PhysicalActive = $false; '\\?\DISPLAY#PSCCDD0#mock' }
    function script:Restore-DisplayTopology([string]$Path, [bool]$AllowChanges, [bool]$UseDatabase) {
        $script:mock.RestoreCalls++
        if ($script:mock.Locked) { throw [System.ComponentModel.Win32Exception]::new(5, 'Access is denied') }
        $script:mock.PhysicalActive = $true
        @('\\?\DISPLAY#DELA001#mock')
    }

    Set-Content -LiteralPath $logFile -Value "[D 2026-12-04 10:00:00] log: Parsec release16`n"
    $ws = Initialize-WatcherSession -InitialLogPath $logFile
    Add-Content -LiteralPath $logFile -Value "[I 2026-12-04 11:00:01] User#1001 connected.`n"
    Step-WatcherCycle -StateObj $ws
    Assert-Equal $ws.Clients.Count 1 'Client connected'

    # Host crashes abruptly without writing a disconnect log line
    $script:mock.HostRunning = $false
    for ($tick = 1; $tick -lt $script:HostOfflineThreshold; $tick++) {
        Step-WatcherCycle -StateObj $ws
        Assert-Equal $ws.Clients.Count 1 "Still waiting before offline threshold (tick $tick)"
        Assert-Equal $script:mock.LockCalls 0 "Not locked yet on tick $tick"
    }

    # Threshold tick triggers lock-before-restore and removes VDD while locked
    Step-WatcherCycle -StateObj $ws
    Assert-Equal $ws.Clients.Count 0 'Clients cleared after host crash threshold'
    Assert-Equal $script:mock.LockCalls 1 'Workstation locked on host crash'
    Assert-True (-not $script:mock.VirtualAttached) 'VDD closed while locked'
    Assert-True ($script:deferredRestorePending) 'Exact restore deferred until unlock'

    # Unlock finishes exact restore
    $script:mock.Locked = $false
    Step-WatcherCycle -StateObj $ws
    Assert-True (-not (Test-Path -LiteralPath $script:snapshot)) 'Snapshot removed after unlock restore'
    Assert-True ($script:mock.PhysicalActive) 'Physical display restored'
}

# 16. Audit fix 2: Online CheckHealth failure recreates VDD via retry while preserving original snapshot
Invoke-TestCase 'Audit: Online virtual display handle loss retries switch and preserves original snapshot' {
    param($dir)
    $logFile = Join-Path $dir 'parsec.log'
    $script:mock = @{
        Now             = [datetime]::new(2026, 12, 4, 11, 10, 0)
        PhysicalActive  = $true
        VirtualAttached = $false
        SaveCount       = 0
        CreateCount     = 0
        RestoreCount    = 0
    }

    function script:Get-CurrentTime { $script:mock.Now }
    function script:Wait-Milliseconds([int]$Milliseconds) { }
    function script:Test-ParsecHostRunning { $true }
    function script:Get-SystemBootTime { $script:mock.Now.AddHours(-2) }
    function script:Test-SessionLocked { $false }
    function script:Get-AvailableMonitors { if ($script:mock.VirtualAttached) { @('DELA001', 'PSCCDD0') } else { @('DELA001') } }
    function script:Get-ActiveMonitors { if (-not $script:mock.PhysicalActive) { @('\\?\DISPLAY#PSCCDD0#mock') } else { @('\\?\DISPLAY#DELA001#mock') } }
    function script:Save-DisplayTopology([string]$Path) { $script:mock.SaveCount++; [IO.File]::WriteAllText($Path, 'ORIGINAL-SNAP') }
    function script:New-VirtualDisplay {
        $script:mock.CreateCount++
        $script:mock.VirtualAttached = $true
        New-FakeVirtualDisplay -OnDispose { $script:mock.VirtualAttached = $false }
    }
    function script:Set-OnlyDisplay([string]$MonitorId) { $script:mock.PhysicalActive = $false; '\\?\DISPLAY#PSCCDD0#mock' }
    function script:Restore-DisplayTopology([string]$Path, [bool]$AllowChanges, [bool]$UseDatabase) {
        $script:mock.RestoreCount++
        $script:mock.PhysicalActive = $true
        @('\\?\DISPLAY#DELA001#mock')
    }

    Set-Content -LiteralPath $logFile -Value "[D 2026-12-04 10:00:00] log: Parsec release16`n"
    $ws = Initialize-WatcherSession -InitialLogPath $logFile
    Add-Content -LiteralPath $logFile -Value "[I 2026-12-04 11:10:01] User#1001 connected.`n"
    Step-WatcherCycle -StateObj $ws
    Assert-Equal $script:mock.CreateCount 1 'Initial VDD created'
    Assert-Equal $script:mock.SaveCount 1 'Initial snapshot saved'

    # Simulate GPU TDR / invalid driver handle mid-session
    $script:virtualDisplay.Healthy = $false
    $script:mock.PhysicalActive = $true
    Step-WatcherCycle -StateObj $ws

    Assert-Equal $script:mock.RestoreCount 0 'Must NOT prematurely restore & discard snapshot while client is online'
    Assert-True (Test-Path -LiteralPath $script:snapshot) 'Original snapshot preserved'
    Assert-Equal ([IO.File]::ReadAllText($script:snapshot)) 'ORIGINAL-SNAP' 'Snapshot content untouched'
    Assert-True ($script:switchRetryPending) 'Scheduled retry to recreate virtual display'

    # Advance past 2s backoff -> recreates fresh VDD and re-blacks physical screen
    $script:mock.Now = $script:mock.Now.AddSeconds(3)
    Step-WatcherCycle -StateObj $ws
    Assert-Equal $script:mock.CreateCount 2 'Fresh VDD created on retry'
    Assert-Equal $script:mock.SaveCount 1 'Original snapshot was NOT overwritten'
    Assert-True (-not $script:mock.PhysicalActive) 'Physical screen blanked again'
    Assert-True (-not $script:switchRetryPending) 'Retry cleared after recovery'
}

# 17. Audit fix 3: Startup log replay retries transient IOException and still recovers online client
Invoke-TestCase 'Audit: Startup log replay retries transient IOException and preserves active online session' {
    param($dir)
    $logFile = Join-Path $dir 'parsec.log'
    $script:mock = @{
        Now             = [datetime]::new(2026, 12, 4, 11, 20, 0)
        IoFailuresLeft  = 2
        VirtualAttached = $false
        PhysicalActive  = $true
        RestoreCount    = 0
    }

    $realReadLog = (Get-Command Read-LogLinesFromOffset).ScriptBlock
    function script:Read-LogLinesFromOffset([string]$Path, [long]$Offset, [string]$Pending) {
        if ($script:mock.IoFailuresLeft -gt 0) {
            $script:mock.IoFailuresLeft--
            throw [IO.IOException]::new('Sharing violation')
        }
        & $realReadLog $Path $Offset $Pending
    }
    function script:Get-CurrentTime { $script:mock.Now }
    function script:Wait-Milliseconds([int]$Milliseconds) { }
    function script:Test-ParsecHostRunning { $true }
    function script:Get-SystemBootTime { $script:mock.Now.AddHours(-2) }
    function script:Test-SessionLocked { $false }
    function script:Get-AvailableMonitors { if ($script:mock.VirtualAttached) { @('DELA001', 'PSCCDD0') } else { @('DELA001') } }
    function script:Get-ActiveMonitors { if (-not $script:mock.PhysicalActive) { @('\\?\DISPLAY#PSCCDD0#mock') } else { @('\\?\DISPLAY#DELA001#mock') } }
    function script:Save-DisplayTopology([string]$Path) { [IO.File]::WriteAllText($Path, 'NEW-SNAP') }
    function script:New-VirtualDisplay { $script:mock.VirtualAttached = $true; New-FakeVirtualDisplay -OnDispose { $script:mock.VirtualAttached = $false } }
    function script:Set-OnlyDisplay([string]$MonitorId) { $script:mock.PhysicalActive = $false; '\\?\DISPLAY#PSCCDD0#mock' }
    function script:Restore-DisplayTopology([string]$Path, [bool]$AllowChanges, [bool]$UseDatabase) { $script:mock.RestoreCount++; @('\\?\DISPLAY#DELA001#mock') }

    [IO.File]::WriteAllText($script:snapshot, 'ORIGINAL-SNAP')
    Set-Content -LiteralPath $logFile -Value "[D 2026-12-04 10:00:00] log: Parsec release16`n[I 2026-12-04 11:19:50] User#1001 connected.`n"

    $ws = Initialize-WatcherSession -InitialLogPath $logFile
    Assert-Equal $script:mock.IoFailuresLeft 0 'Consumed transient IOExceptions via retry'
    Assert-Equal $ws.Clients.Count 1 'Recovered online client despite initial sharing violations'
    Assert-Equal $script:mock.RestoreCount 0 'Did NOT falsely restore physical display while client is online'
    Assert-Equal ([IO.File]::ReadAllText($script:snapshot)) 'ORIGINAL-SNAP' 'Original snapshot preserved'
    Assert-True (-not $script:mock.PhysicalActive) 'Re-established virtual display only'
}

Write-Host ''
Write-Host "Summary: $($script:passed) passed, $($script:failed) failed."
if ($script:failed -gt 0) { exit 1 }
