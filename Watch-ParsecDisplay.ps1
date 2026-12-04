#Requires -Version 5.1
[CmdletBinding(DefaultParameterSetName = 'Watch')]
param(
    [string]$LogPath,
    [Parameter(ParameterSetName = 'Watch')][switch]$LockOnDisconnect,
    [Parameter(Mandatory, ParameterSetName = 'Check')][switch]$Check,
    [Parameter(Mandatory, ParameterSetName = 'Test')][switch]$TestSwitch,
    [Parameter(Mandatory, ParameterSetName = 'Restore')][switch]$Restore
)

$ErrorActionPreference = 'Stop'
if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) { throw 'Parsec Display Watcher requires Windows.' }

$script:state = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'ParsecDisplayWatcher'
$script:snapshot = Join-Path $script:state 'restore-topology.bin'
$script:status = Join-Path $script:state 'status.log'
$script:virtualDisplay = $null
$script:virtualTarget = $null
$script:switchRetryPending = $false
$script:switchRetryAttempt = 0
$script:switchNextRetryAt = [datetime]::MinValue
$script:reapplyNextRetryAt = [datetime]::MinValue
$script:reapplyFailureCount = 0
$script:reapplyLockedLogged = $false
$script:deferredRestorePending = $false
$script:deferredRestoreLogged = $false
$script:restoreFailed = $false
$script:hostOfflineTicks = 0

$script:SwitchRetryDelaysSeconds = @(2, 4, 8, 15)
$script:ReapplyRetryDelaysSeconds = @(2, 4, 8, 15)
$script:HostOfflineThreshold = 5

if (-not ('DisplayTopology' -as [type]) -or -not ('ParsecVirtualDisplay' -as [type])) {
    Add-Type -Path (Join-Path $PSScriptRoot 'DisplayTopology.cs'), (Join-Path $PSScriptRoot 'ParsecVirtualDisplay.cs')
}

function Get-ActiveMonitors { [DisplayTopology]::ActiveMonitors() }
function Get-AvailableMonitors { [DisplayTopology]::AvailableMonitors() }
function Save-DisplayTopology([string]$Path) { [DisplayTopology]::Save($Path) }
function Set-OnlyDisplay([string]$MonitorId) { [DisplayTopology]::Only($MonitorId) }
function Restore-DisplayTopology([string]$Path, [bool]$AllowChanges, [bool]$UseDatabase) {
    [DisplayTopology]::Restore($Path, $AllowChanges, $UseDatabase)
}
function Invoke-LockWorkStation { [DisplayTopology]::LockScreen() }
function Test-SessionLocked { [DisplayTopology]::IsSessionLocked() }
function New-VirtualDisplay { [ParsecVirtualDisplay]::new() }
function Test-VirtualDisplayAccess { [ParsecVirtualDisplay]::CheckAccess() }
function Test-ParsecHostRunning { [bool](Get-Process -Name 'parsecd' -ErrorAction SilentlyContinue) }
function Get-SystemBootTime { (Get-CimInstance -ClassName Win32_OperatingSystem).LastBootUpTime }
function Wait-Milliseconds([int]$Milliseconds) { Start-Sleep -Milliseconds $Milliseconds }
function Get-CurrentTime { Get-Date }

function Get-MonitorIdFromDevicePath([string]$DevicePath) {
    if ([string]::IsNullOrEmpty($DevicePath)) { return '' }
    $parts = $DevicePath.Split('#')
    if ($parts.Length -gt 1) { return $parts[1] }
    return $DevicePath
}

function Test-VirtualDisplayOnlyActive {
    $monitor = [ParsecVirtualDisplay]::MonitorId
    $active = @(Get-ActiveMonitors)
    return $active.Count -eq 1 -and [string]::Equals((Get-MonitorIdFromDevicePath $active[0]), $monitor, [StringComparison]::OrdinalIgnoreCase)
}

function Test-IsAccessDeniedError([Exception]$Exception) {
    $current = $Exception
    while ($current) {
        if ($current -is [ComponentModel.Win32Exception] -and $current.NativeErrorCode -eq 5) {
            return $true
        }
        $current = $current.InnerException
    }
    return $false
}

function Reset-SwitchRetryState {
    $script:switchRetryPending = $false
    $script:switchRetryAttempt = 0
    $script:switchNextRetryAt = [datetime]::MinValue
}

function Reset-ReapplyState {
    $script:reapplyNextRetryAt = [datetime]::MinValue
    $script:reapplyFailureCount = 0
    $script:reapplyLockedLogged = $false
}

function Find-HostLog {
    if ($LogPath) { return $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($LogPath) }

    $candidates = @(
        Join-Path ([Environment]::GetFolderPath('ApplicationData')) 'Parsec\log.txt'
        Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'Parsec\log.txt'
    )
    (Get-Item -LiteralPath $candidates -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1).FullName
}

function Write-Status([string]$message) {
    if (-not (Test-Path -LiteralPath $script:state)) { [void][IO.Directory]::CreateDirectory($script:state) }
    Add-Content -LiteralPath $script:status -Value ('{0:yyyy-MM-dd HH:mm:ss} {1}' -f (Get-CurrentTime), $message)
    $info = Get-Item -LiteralPath $script:status -ErrorAction SilentlyContinue
    if ($info -and $info.Length -gt 131072) {
        Set-Content -LiteralPath $script:status -Value (Get-Content -LiteralPath $script:status -Tail 200)
    }
}

function Lock-LocalScreen {
    try {
        Invoke-LockWorkStation
        $deadline = (Get-CurrentTime).AddMilliseconds(2500)
        for ($poll = 0; $poll -lt 50 -and -not (Test-SessionLocked) -and (Get-CurrentTime) -lt $deadline; $poll++) {
            Wait-Milliseconds 50
        }
        if (Test-SessionLocked) {
            Write-Status 'Workstation locked.'
        } else {
            Write-Status 'Workstation lock requested (lock state not confirmed within 2500 ms).'
        }
    } catch {
        Write-Status ('Workstation lock failed: ' + $_.Exception.Message)
    }
}

function Close-VirtualDisplay {
    if (-not $script:virtualDisplay) { return }
    try { $script:virtualDisplay.Dispose() }
    catch { Write-Status ('Virtual display cleanup: ' + $_.Exception.Message) }
    finally {
        $script:virtualDisplay = $null
        $script:virtualTarget = $null
    }

    for ($attempt = 0; $attempt -lt 8; $attempt++) {
        try {
            if ([ParsecVirtualDisplay]::MonitorId -notin @(Get-AvailableMonitors)) { return }
        } catch {
            Write-Status ('Virtual monitor enumeration during cleanup failed: ' + $_.Exception.Message)
        }
        Wait-Milliseconds 250
    }
    Write-Status 'The virtual monitor was still enumerated after releasing the driver handle.'
}

function Restore-LocalLayout {
    if (-not (Test-Path -LiteralPath $script:snapshot)) {
        Close-VirtualDisplay
        $script:deferredRestorePending = $false
        $script:deferredRestoreLogged = $false
        $script:restoreFailed = $false
        return $true
    }

    for ($attempt = 1; $attempt -le 4; $attempt++) {
        try {
            $allowChanges = $attempt -eq 3
            $useDatabase = $attempt -eq 4
            if ($useDatabase -and $script:virtualDisplay) {
                Close-VirtualDisplay
                Wait-Milliseconds 700
            }
            $expected = (Restore-DisplayTopology -Path $script:snapshot -AllowChanges $allowChanges -UseDatabase $useDatabase) -join ','
            Wait-Milliseconds 650
            if (((Get-ActiveMonitors) -join ',') -ne $expected) {
                throw 'The active outputs do not match the saved layout.'
            }
            if ($script:virtualDisplay) {
                Close-VirtualDisplay
                Wait-Milliseconds 700
                if (((Get-ActiveMonitors) -join ',') -ne $expected) {
                    throw 'The layout changed when Windows removed the virtual output.'
                }
            }
            Remove-Item -LiteralPath $script:snapshot -ErrorAction SilentlyContinue
            $script:deferredRestorePending = $false
            $script:deferredRestoreLogged = $false
            $script:restoreFailed = $false
            Write-Status 'Local displays restored.'
            return $true
        } catch {
            if ((Test-IsAccessDeniedError $_.Exception) -and (Test-SessionLocked)) {
                $script:deferredRestorePending = $true
                Close-VirtualDisplay
                if (-not $script:deferredRestoreLogged) {
                    Write-Status 'Workstation is locked; virtual display removed and exact layout restore deferred until unlock.'
                    $script:deferredRestoreLogged = $true
                }
                return $false
            }
            if ($attempt -eq 4) {
                if ($script:virtualDisplay) { Close-VirtualDisplay }
                throw
            }
            Wait-Milliseconds 800
        }
    }
}

function Switch-ToVirtualDisplay {
    param([switch]$PreserveSnapshot)

    $monitor = [ParsecVirtualDisplay]::MonitorId
    if ($PreserveSnapshot) {
        # Give a departing watcher process a moment to release its VDD handle on restart.
        for ($wait = 0; $wait -lt 8; $wait++) {
            if ($monitor -notin @(Get-AvailableMonitors)) { break }
            Wait-Milliseconds 250
        }
    }
    if ($monitor -in @(Get-AvailableMonitors)) {
        throw 'Another application already has a Parsec virtual display.'
    }

    if (-not $PreserveSnapshot) {
        if (Test-Path -LiteralPath $script:snapshot) { throw 'A previous layout still needs to be restored.' }
        $temporarySnapshot = "$script:snapshot.new"
        Save-DisplayTopology -Path $temporarySnapshot
        [IO.File]::Move($temporarySnapshot, $script:snapshot)
    }

    $script:virtualDisplay = New-VirtualDisplay
    for ($attempt = 0; $attempt -lt 20; $attempt++) {
        if ($monitor -in @(Get-AvailableMonitors)) { break }
        Wait-Milliseconds 250
    }
    $script:virtualDisplay.CheckHealth()
    $target = Set-OnlyDisplay -MonitorId $monitor
    Wait-Milliseconds 700
    if (-not (Test-VirtualDisplayOnlyActive)) {
        throw 'Windows did not switch to the software virtual display only.'
    }
    $script:virtualDisplay.CheckHealth()
    $script:virtualTarget = $target
    $script:deferredRestorePending = $false
    $script:deferredRestoreLogged = $false
    $script:restoreFailed = $false
    Reset-ReapplyState
    Write-Status 'The Parsec software virtual display is the only active output.'
}

function Schedule-SwitchRetry {
    if ($script:switchRetryAttempt -lt $script:SwitchRetryDelaysSeconds.Count) {
        $delay = $script:SwitchRetryDelaysSeconds[$script:switchRetryAttempt]
        $script:switchRetryAttempt++
        $script:switchRetryPending = $true
        $script:switchNextRetryAt = (Get-CurrentTime).AddSeconds($delay)
        Write-Status ("Retrying virtual display switch in ${delay}s (attempt $($script:switchRetryAttempt)/$($script:SwitchRetryDelaysSeconds.Count)).")
    } else {
        $script:switchRetryPending = $false
        Write-Status 'Virtual display switch failed after maximum retries; keeping current displays.'
    }
}

function Invoke-SwitchAttempt([bool]$PreserveSnapshot) {
    try {
        Switch-ToVirtualDisplay -PreserveSnapshot:$PreserveSnapshot
        Reset-SwitchRetryState
        return $true
    } catch {
        Write-Status ('Switch failed: ' + $_.Exception.Message)
        if (-not $PreserveSnapshot -and (Test-Path -LiteralPath $script:snapshot)) {
            try { [void](Restore-LocalLayout) }
            catch {
                Write-Status ('Cleanup restore after failed switch failed: ' + $_.Exception.Message)
                Close-VirtualDisplay
            }
        } else {
            Close-VirtualDisplay
        }
        Schedule-SwitchRetry
        return $false
    }
}

function Sync-OnlineVirtualDisplay {
    try {
        $script:virtualDisplay.CheckHealth()
    } catch {
        Write-Status ('Virtual display became unavailable: ' + $_.Exception.Message)
        Close-VirtualDisplay
        Reset-ReapplyState
        Reset-SwitchRetryState
        Schedule-SwitchRetry
        return
    }

    $virtualOnly = $false
    try {
        $virtualOnly = Test-VirtualDisplayOnlyActive
    } catch {
        if ((Test-IsAccessDeniedError $_.Exception) -and (Test-SessionLocked)) {
            if (-not $script:reapplyLockedLogged) {
                Write-Status 'Cannot query active display outputs while workstation is locked; waiting for unlock.'
                $script:reapplyLockedLogged = $true
            }
            return
        }
        if ((Get-CurrentTime) -ge $script:reapplyNextRetryAt) {
            $delayIndex = [Math]::Min($script:reapplyFailureCount, $script:ReapplyRetryDelaysSeconds.Count - 1)
            $delay = $script:ReapplyRetryDelaysSeconds[$delayIndex]
            $script:reapplyFailureCount++
            $script:reapplyNextRetryAt = (Get-CurrentTime).AddSeconds($delay)
            Write-Status ("Active display query failed: $($_.Exception.Message) Retrying in ${delay}s.")
        }
        return
    }

    if ($virtualOnly) {
        Reset-ReapplyState
        return
    }

    if ((Get-CurrentTime) -lt $script:reapplyNextRetryAt) { return }
    if ($script:reapplyLockedLogged -and (Test-SessionLocked)) { return }
    $script:reapplyLockedLogged = $false

    try {
        $monitor = [ParsecVirtualDisplay]::MonitorId
        if ($monitor -notin @(Get-AvailableMonitors)) {
            throw 'The virtual display output is no longer available.'
        }
        Write-Status 'Physical display output became active while connected; re-applying virtual display only.'
        $target = Set-OnlyDisplay -MonitorId $monitor
        Wait-Milliseconds 700
        if (-not (Test-VirtualDisplayOnlyActive)) {
            throw 'Windows did not return to the software virtual display only.'
        }
        $script:virtualDisplay.CheckHealth()
        $script:virtualTarget = $target
        Reset-ReapplyState
        Write-Status 'Re-applied virtual display only.'
    } catch {
        if ((Test-IsAccessDeniedError $_.Exception) -and (Test-SessionLocked)) {
            if (-not $script:reapplyLockedLogged) {
                Write-Status 'Cannot re-apply virtual display while workstation is locked; waiting for unlock.'
                $script:reapplyLockedLogged = $true
            }
        } else {
            $delayIndex = [Math]::Min($script:reapplyFailureCount, $script:ReapplyRetryDelaysSeconds.Count - 1)
            $delay = $script:ReapplyRetryDelaysSeconds[$delayIndex]
            $script:reapplyFailureCount++
            $script:reapplyNextRetryAt = (Get-CurrentTime).AddSeconds($delay)
            Write-Status ("Re-apply virtual display failed: $($_.Exception.Message) Retrying in ${delay}s.")
        }
    }
}

function Read-LogLinesFromOffset([string]$Path, [long]$Offset, [string]$Pending) {
    $stream = $null
    $lines = @()
    $newPending = $Pending
    $newOffset = $Offset
    try {
        $share = [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete
        $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, $share)
        if ($stream.Length -gt $Offset) {
            $stream.Position = $Offset
            $bytes = [byte[]]::new([int][Math]::Min(65536, $stream.Length - $Offset))
            $count = $stream.Read($bytes, 0, $bytes.Length)
            if ($count -gt 0) {
                $newOffset += $count
                # The fields used for matching are all ASCII, even when the account name is not.
                $split = ($Pending + [Text.Encoding]::ASCII.GetString($bytes, 0, $count)).Split("`n")
                $newPending = $split[-1]
                if ($split.Length -gt 1) {
                    $lines = $split[0..($split.Length - 2)]
                }
            }
        }
    } finally {
        if ($stream) { $stream.Dispose() }
    }
    [pscustomobject]@{
        Lines   = $lines
        Offset  = $newOffset
        Pending = $newPending
    }
}

function Parse-HostLogEvent([string]$Line) {
    $trimmed = $Line.TrimEnd("`r")
    if ($trimmed -notmatch '^\[(?<level>[ID]) (?<time>\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)\] (?<message>.*)$') { return $null }
    $timestamp = $Matches.time
    $message = $Matches.message
    $restarted = $Matches.level -eq 'D' -and $message.StartsWith('log: Parsec release')
    $eventType = $null
    $clientId = $null
    if ($restarted) {
        $eventType = 'restarted'
    } elseif ($Matches.level -eq 'I' -and $message -match '^.+#(?<id>\d+)\s+(?<event>connected|disconnected)\.\s*$') {
        $eventType = $Matches.event
        $clientId = $Matches.id
    } else {
        return $null
    }
    $eventAt = [datetime]::ParseExact($timestamp, 'yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
    [pscustomobject]@{
        EventAt  = $eventAt
        Type     = $eventType
        ClientId = $clientId
    }
}

function Read-HostLogState([string]$LogFile) {
    $clients = [Collections.Generic.HashSet[string]]::new()
    $offset = [long]0
    $created = $null
    $pending = ''
    $lastLogEventAt = $null
    $staleReason = $null

    $item = if ($LogFile) { Get-Item -LiteralPath $LogFile -ErrorAction SilentlyContinue } else { $null }
    if ($item) {
        $created = $item.CreationTimeUtc
        do {
            $before = $offset
            $chunk = $null
            for ($ioTry = 0; $ioTry -lt 5; $ioTry++) {
                try {
                    $chunk = Read-LogLinesFromOffset -Path $LogFile -Offset $offset -Pending $pending
                    break
                } catch [IO.IOException] {
                    if ($ioTry -eq 4) { break }
                    Wait-Milliseconds 50
                }
            }
            if (-not $chunk) { break }
            $offset = $chunk.Offset
            $pending = $chunk.Pending
            foreach ($line in $chunk.Lines) {
                $ev = Parse-HostLogEvent $line
                if (-not $ev) { continue }
                $lastLogEventAt = $ev.EventAt
                if ($ev.Type -eq 'restarted') {
                    $clients.Clear()
                } elseif ($ev.Type -eq 'connected') {
                    [void]$clients.Add($ev.ClientId)
                } else {
                    [void]$clients.Remove($ev.ClientId)
                }
            }
        } while ($offset -gt $before -and $offset -lt $item.Length)
    }

    if ($clients.Count -gt 0) {
        if (-not (Test-ParsecHostRunning)) {
            $clients.Clear()
            $staleReason = 'offline'
        } else {
            try {
                $bootTime = Get-SystemBootTime
                if ($bootTime -and $lastLogEventAt -and $lastLogEventAt -lt $bootTime.AddSeconds(-5)) {
                    $clients.Clear()
                    $staleReason = 'reboot'
                }
            } catch {
                # Ignore WMI/CIM query failure and keep recovered log state when host is running.
            }
        }
    }

    @{
        Clients        = $clients
        Offset         = $offset
        Created        = $created
        Pending        = $pending
        LastLogEventAt = $lastLogEventAt
        StaleReason    = $staleReason
    }
}

function Initialize-WatcherSession([string]$InitialLogPath) {
    $replayStartAt = Get-CurrentTime
    $replayStartAt = $replayStartAt.AddTicks(-($replayStartAt.Ticks % [TimeSpan]::TicksPerSecond))
    $replay = Read-HostLogState -LogFile $InitialLogPath
    $watermark = if ($replay.LastLogEventAt) { $replay.LastLogEventAt } else { $replayStartAt }
    $stateObj = @{
        LogPath     = $InitialLogPath
        Clients     = $replay.Clients
        Offset      = $replay.Offset
        Created     = $replay.Created
        Pending     = $replay.Pending
        LastEventAt = $watermark
    }

    if ($replay.StaleReason -eq 'offline') {
        Write-Status 'Parsec host is not running; clearing stale connection state from log.'
    } elseif ($replay.StaleReason -eq 'reboot') {
        Write-Status 'Previous log connections predate system boot; treating host as offline.'
    }

    if ($stateObj.Clients.Count -gt 0) {
        Write-Status ("Recovered $($stateObj.Clients.Count) active Parsec client(s) at startup.")
        [void](Invoke-SwitchAttempt -PreserveSnapshot:(Test-Path -LiteralPath $script:snapshot))
    } elseif (Test-Path -LiteralPath $script:snapshot) {
        Write-Status 'No active Parsec clients at startup; restoring saved local displays.'
        try { [void](Restore-LocalLayout) }
        catch {
            Write-Status ('Startup restore failed: ' + $_.Exception.Message)
            $script:restoreFailed = $true
        }
    }

    Write-Status 'Watching for new Parsec host connections.'
    return $stateObj
}

function Step-WatcherCycle([hashtable]$StateObj) {
    if (-not $StateObj.LogPath) { $StateObj.LogPath = Find-HostLog }
    $current = if ($StateObj.LogPath) { Get-Item -LiteralPath $StateObj.LogPath -ErrorAction SilentlyContinue }
    $previousCount = $StateObj.Clients.Count
    if ($current -and ($current.CreationTimeUtc -ne $StateObj.Created -or $current.Length -lt $StateObj.Offset)) {
        $StateObj.Offset = [long]0
        $StateObj.Created = $current.CreationTimeUtc
        $StateObj.Pending = ''
    }

    if ($current -and $current.Length -gt $StateObj.Offset) {
        $allLines = [Collections.Generic.List[string]]::new()
        for ($readPass = 0; $readPass -lt 16; $readPass++) {
            $before = $StateObj.Offset
            try {
                $chunk = Read-LogLinesFromOffset -Path $StateObj.LogPath -Offset $StateObj.Offset -Pending $StateObj.Pending
            } catch [IO.IOException] {
                # Parsec briefly owns the file while writing. Retry on the next poll.
                break
            }
            $StateObj.Offset = $chunk.Offset
            $StateObj.Pending = $chunk.Pending
            foreach ($l in $chunk.Lines) { $allLines.Add($l) }
            if ($StateObj.Offset -eq $before -or $StateObj.Offset -ge $current.Length) { break }
        }

        if ($allLines.Count -gt 0) {
            $now = Get-CurrentTime
            $now = $now.AddTicks(-($now.Ticks % [TimeSpan]::TicksPerSecond))
            if ($now -lt $StateObj.LastEventAt.AddSeconds(-5)) { $StateObj.LastEventAt = $now }
            foreach ($line in $allLines) {
                $ev = Parse-HostLogEvent $line
                if (-not $ev) { continue }
                if ($ev.EventAt -lt $StateObj.LastEventAt) { continue }
                $StateObj.LastEventAt = $ev.EventAt
                if ($ev.Type -eq 'restarted') {
                    $hadSession = ($StateObj.Clients.Count -gt 0) -or (Test-Path -LiteralPath $script:snapshot) -or ($null -ne $script:virtualDisplay) -or $script:switchRetryPending
                    $StateObj.Clients.Clear()
                    Reset-SwitchRetryState
                    if ($hadSession -and $LockOnDisconnect) { Lock-LocalScreen }
                    if (Test-Path -LiteralPath $script:snapshot) {
                        try { [void](Restore-LocalLayout) }
                        catch {
                            Write-Status ('Restore failed on Parsec host restart: ' + $_.Exception.Message)
                            $script:restoreFailed = $true
                        }
                    } elseif ($script:virtualDisplay) {
                        Close-VirtualDisplay
                    }
                    $previousCount = 0
                } elseif ($ev.Type -eq 'connected') {
                    [void]$StateObj.Clients.Add($ev.ClientId)
                } else {
                    [void]$StateObj.Clients.Remove($ev.ClientId)
                }
            }
        }
    }

    if ($StateObj.Clients.Count -gt 0) {
        if (Test-ParsecHostRunning) {
            $script:hostOfflineTicks = 0
        } else {
            $script:hostOfflineTicks++
            if ($script:hostOfflineTicks -ge $script:HostOfflineThreshold) {
                $script:hostOfflineTicks = 0
                Write-Status 'Parsec host process is no longer running; treating active session as ended.'
                $StateObj.Clients.Clear()
                if ($previousCount -eq 0) { $previousCount = 1 }
            }
        }
    } else {
        $script:hostOfflineTicks = 0
    }

    if ($StateObj.Clients.Count -eq 0) {
        if ($script:switchRetryPending) {
            Reset-SwitchRetryState
            Write-Status 'Cancelled pending virtual display switch retries because no Parsec clients remain.'
        }
        if ($previousCount -gt 0) {
            Write-Status 'No Parsec clients remain.'
            if ($LockOnDisconnect) { Lock-LocalScreen }
            if (Test-Path -LiteralPath $script:snapshot) {
                try { [void](Restore-LocalLayout) }
                catch {
                    Write-Status ('Restore failed: ' + $_.Exception.Message)
                    $script:restoreFailed = $true
                }
            } elseif ($script:virtualDisplay) {
                Close-VirtualDisplay
            }
        } elseif (Test-Path -LiteralPath $script:snapshot) {
            if ($script:deferredRestorePending -and -not (Test-SessionLocked)) {
                try { [void](Restore-LocalLayout) }
                catch {
                    Write-Status ('Deferred restore failed: ' + $_.Exception.Message)
                    $script:deferredRestorePending = $false
                    $script:deferredRestoreLogged = $false
                    $script:restoreFailed = $true
                }
            } elseif (-not $script:deferredRestorePending -and -not $script:restoreFailed) {
                try { [void](Restore-LocalLayout) }
                catch {
                    Write-Status ('Restore failed: ' + $_.Exception.Message)
                    $script:restoreFailed = $true
                }
            }
        }
    } elseif ($previousCount -eq 0) {
        $script:restoreFailed = $false
        $script:deferredRestorePending = $false
        $script:deferredRestoreLogged = $false
        Write-Status 'First Parsec client connected.'
        [void](Invoke-SwitchAttempt -PreserveSnapshot:(Test-Path -LiteralPath $script:snapshot))
    } elseif ($script:switchRetryPending) {
        if ((Get-CurrentTime) -ge $script:switchNextRetryAt) {
            [void](Invoke-SwitchAttempt -PreserveSnapshot:(Test-Path -LiteralPath $script:snapshot))
        }
    } elseif ($script:virtualDisplay) {
        Sync-OnlineVirtualDisplay
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    if ($Check) {
        $log = Find-HostLog
        if (-not $log -or -not (Test-Path -LiteralPath $log -PathType Leaf)) {
            throw 'No Parsec host log found. Start the Windows host or supply -LogPath.'
        }
        Test-VirtualDisplayAccess
        [pscustomobject]@{
            HostLog              = $log
            ActiveOutputs        = (@(Get-ActiveMonitors)).Count
            VirtualDisplayDriver = 'Accessible'
            RecoveryPending      = Test-Path -LiteralPath $script:snapshot
        }
        return
    }

    $watchLock = [Threading.Mutex]::new($false, 'Local\ParsecDisplayWatcher')
    $ownsLock = $false
    try {
        try { $ownsLock = $watchLock.WaitOne($(if ($Restore) { 12000 } else { 0 })) }
        catch [Threading.AbandonedMutexException] { $ownsLock = $true }
        if (-not $ownsLock) { throw 'Another display watcher is running in this Windows session.' }

        [void][IO.Directory]::CreateDirectory($script:state)
        if ($Restore) {
            if (Test-Path -LiteralPath $script:snapshot) { [void](Restore-LocalLayout) }
            return
        }
        if ($TestSwitch) {
            if (Test-Path -LiteralPath $script:snapshot) { [void](Restore-LocalLayout) }
            Switch-ToVirtualDisplay
            return
        }

        $launcher = $null
        for ($cimTry = 0; $cimTry -lt 3; $cimTry++) {
            try {
                $parentId = (Get-CimInstance -ClassName Win32_Process -Filter "ProcessId = $PID").ParentProcessId
                if ($parentId) {
                    $candidate = Get-Process -Id $parentId -ErrorAction SilentlyContinue
                    if ($candidate -and $candidate.ProcessName -eq 'wscript') { $launcher = $candidate }
                }
                break
            } catch {
                if ($cimTry -eq 2) {
                    Write-Status ('Parent launcher check unavailable: ' + $_.Exception.Message)
                } else {
                    Wait-Milliseconds 500
                }
            }
        }

        $watcherState = Initialize-WatcherSession -InitialLogPath (Find-HostLog)
        while (-not $launcher -or -not $launcher.HasExited) {
            Wait-Milliseconds 400
            Step-WatcherCycle -StateObj $watcherState
        }
    } catch {
        if ($ownsLock) { Write-Status ('Watcher stopped: ' + $_.Exception.Message) }
        throw
    } finally {
        try {
            if ($ownsLock) {
                try {
                    if (Test-Path -LiteralPath $script:snapshot) {
                        try { [void](Restore-LocalLayout) }
                        catch { Write-Status ('Exit restore failed: ' + $_.Exception.Message) }
                    }
                } finally {
                    Close-VirtualDisplay
                    $watchLock.ReleaseMutex()
                }
            }
        } finally { $watchLock.Dispose() }
    }
}
