#Requires -Version 7.2
[CmdletBinding(DefaultParameterSetName = 'Watch')]
param(
    [string]$LogPath,
    [Parameter(ParameterSetName = 'Watch')][switch]$LockOnDisconnect,
    [Parameter(Mandatory, ParameterSetName = 'Check')][switch]$Check,
    [Parameter(Mandatory, ParameterSetName = 'Test')][switch]$TestSwitch,
    [Parameter(Mandatory, ParameterSetName = 'Restore')][switch]$Restore
)

$ErrorActionPreference = 'Stop'
if (-not $IsWindows) { throw 'Parsec Display Watcher requires Windows.' }

$state = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'ParsecDisplayWatcher'
$snapshot = Join-Path $state 'restore-topology.bin'
$status = Join-Path $state 'status.log'
$script:virtualDisplay = $null
Add-Type -Path (Join-Path $PSScriptRoot 'DisplayTopology.cs'), (Join-Path $PSScriptRoot 'ParsecVirtualDisplay.cs')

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
    if (-not (Test-Path -LiteralPath $state)) { [void][IO.Directory]::CreateDirectory($state) }
    Add-Content -LiteralPath $status -Value ('{0:yyyy-MM-dd HH:mm:ss} {1}' -f (Get-Date), $message)
    $info = Get-Item -LiteralPath $status -ErrorAction SilentlyContinue
    if ($info -and $info.Length -gt 131072) {
        Set-Content -LiteralPath $status -Value (Get-Content -LiteralPath $status -Tail 200)
    }
}

function Lock-LocalScreen {
    try {
        [DisplayTopology]::LockScreen()
        Write-Status 'Workstation locked.'
    } catch {
        Write-Status ('Workstation lock failed: ' + $_.Exception.Message)
    }
}

function Close-VirtualDisplay {
    if (-not $script:virtualDisplay) { return }
    try { $script:virtualDisplay.Dispose() }
    catch { Write-Status ('Virtual display cleanup: ' + $_.Exception.Message) }
    finally { $script:virtualDisplay = $null }

    for ($attempt = 0; $attempt -lt 8; $attempt++) {
        if ([ParsecVirtualDisplay]::MonitorId -notin ([DisplayTopology]::AvailableMonitors())) { return }
        Start-Sleep -Milliseconds 250
    }
    Write-Status 'The virtual monitor was still enumerated after releasing the driver handle.'
}

function Restore-LocalLayout {
    for ($attempt = 1; $attempt -le 4; $attempt++) {
        try {
            $allowChanges = $attempt -eq 3
            $useDatabase = $attempt -eq 4
            if ($useDatabase -and $script:virtualDisplay) {
                Close-VirtualDisplay
                Start-Sleep -Milliseconds 700
            }
            $expected = [DisplayTopology]::Restore($snapshot, $allowChanges, $useDatabase) -join ','
            Start-Sleep -Milliseconds 650
            if (([DisplayTopology]::ActiveMonitors() -join ',') -ne $expected) {
                throw 'The active outputs do not match the saved layout.'
            }
            if ($script:virtualDisplay) {
                Close-VirtualDisplay
                Start-Sleep -Milliseconds 700
                if (([DisplayTopology]::ActiveMonitors() -join ',') -ne $expected) {
                    throw 'The layout changed when Windows removed the virtual output.'
                }
            }
            Remove-Item -LiteralPath $snapshot
            Write-Status 'Local displays restored.'
            return
        } catch {
            if ($attempt -eq 4) { throw }
            Start-Sleep -Milliseconds 800
        }
    }
}

function Switch-ToVirtualDisplay {
    $monitor = [ParsecVirtualDisplay]::MonitorId
    if ($monitor -in ([DisplayTopology]::AvailableMonitors())) {
        throw 'Another application already has a Parsec virtual display.'
    }
    if (Test-Path -LiteralPath $snapshot) { throw 'A previous layout still needs to be restored.' }
    $temporarySnapshot = "$snapshot.new"
    [DisplayTopology]::Save($temporarySnapshot)
    [IO.File]::Move($temporarySnapshot, $snapshot)

    $script:virtualDisplay = [ParsecVirtualDisplay]::new()
    for ($attempt = 0; $attempt -lt 20; $attempt++) {
        if ($monitor -in ([DisplayTopology]::AvailableMonitors())) { break }
        Start-Sleep -Milliseconds 250
    }
    $script:virtualDisplay.CheckHealth()
    $target = [DisplayTopology]::Only($monitor)
    Start-Sleep -Milliseconds 700
    $active = [DisplayTopology]::ActiveMonitors()
    if ($active.Count -ne 1 -or $active[0] -ne $target) {
        throw 'Windows did not switch to the software virtual display only.'
    }
    $script:virtualDisplay.CheckHealth()
    Write-Status 'The Parsec software virtual display is the only active output.'
}

if ($Check) {
    $log = Find-HostLog
    if (-not $log -or -not (Test-Path -LiteralPath $log -PathType Leaf)) {
        throw 'No Parsec host log found. Start the Windows host or supply -LogPath.'
    }
    [ParsecVirtualDisplay]::CheckAccess()
    [pscustomobject]@{
        HostLog = $log
        ActiveOutputs = ([DisplayTopology]::ActiveMonitors()).Count
        VirtualDisplayDriver = 'Accessible'
        RecoveryPending = Test-Path -LiteralPath $snapshot
    }
    return
}

$watchLock = [Threading.Mutex]::new($false, 'Local\ParsecDisplayWatcher')
$ownsLock = $false
try {
    try { $ownsLock = $watchLock.WaitOne($(if ($Restore) { 12000 } else { 0 })) }
    catch [Threading.AbandonedMutexException] { $ownsLock = $true }
    if (-not $ownsLock) { throw 'Another display watcher is running in this Windows session.' }

    [void][IO.Directory]::CreateDirectory($state)
    if (Test-Path -LiteralPath $snapshot) { Restore-LocalLayout }
    if ($Restore) { return }
    if ($TestSwitch) { Switch-ToVirtualDisplay; return }

    $parentId = (Get-CimInstance -ClassName Win32_Process -Filter "ProcessId = $PID").ParentProcessId
    $launcher = Get-Process -Id $parentId -ErrorAction SilentlyContinue
    if ($launcher.ProcessName -ne 'wscript') { $launcher = $null }

    $clients = [Collections.Generic.HashSet[string]]::new()
    $log = Find-HostLog
    $initial = if ($log) { Get-Item -LiteralPath $log -ErrorAction SilentlyContinue }
    $offset = if ($initial) { $initial.Length } else { 0 }
    $created = if ($initial) { $initial.CreationTimeUtc } else { $null }
    $pending = ''
    $lastEventAt = Get-Date
    $lastEventAt = $lastEventAt.AddTicks(-($lastEventAt.Ticks % [TimeSpan]::TicksPerSecond))
    Write-Status 'Watching for new Parsec host connections.'

    while (-not $launcher -or -not $launcher.HasExited) {
        Start-Sleep -Milliseconds 400
        if (-not $log) { $log = Find-HostLog }
        $current = if ($log) { Get-Item -LiteralPath $log -ErrorAction SilentlyContinue }
        $previousCount = $clients.Count
        if ($current -and ($current.CreationTimeUtc -ne $created -or $current.Length -lt $offset)) {
            $offset = 0
            $created = $current.CreationTimeUtc
            $pending = ''
        }

        if ($current -and $current.Length -gt $offset) {
            $stream = $null
            $count = 0
            try {
                $share = [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete
                $stream = [IO.File]::Open($log, [IO.FileMode]::Open, [IO.FileAccess]::Read, $share)
                if ($stream.Length -gt $offset) {
                    $stream.Position = $offset
                    $bytes = [byte[]]::new([int][Math]::Min(65536, $stream.Length - $offset))
                    $count = $stream.Read($bytes, 0, $bytes.Length)
                    $offset += $count
                }
            } catch [IO.IOException] {
                # Parsec briefly owns the file while writing. Retry on the next poll.
            } finally {
                if ($stream) { $stream.Dispose() }
            }

            if ($count -gt 0) {
                $now = Get-Date
                $now = $now.AddTicks(-($now.Ticks % [TimeSpan]::TicksPerSecond))
                if ($now -lt $lastEventAt.AddSeconds(-5)) { $lastEventAt = $now }
                # The fields used for matching are all ASCII, even when the account name is not.
                $lines = ($pending + [Text.Encoding]::ASCII.GetString($bytes, 0, $count)).Split("`n")
                $pending = $lines[-1]
                for ($index = 0; $index -lt $lines.Length - 1; $index++) {
                    if ($lines[$index] -notmatch '^\[(?<level>[ID]) (?<time>\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)\] (?<message>.*)$') { continue }
                    $timestamp = $Matches.time
                    $message = $Matches.message
                    $restarted = $Matches.level -eq 'D' -and $message.StartsWith('log: Parsec release')
                    if (-not $restarted -and ($Matches.level -ne 'I' -or
                            $message -notmatch '^.+#(?<id>\d+)\s+(?<event>connected|disconnected)\.\s*$')) { continue }

                    $eventAt = [datetime]::ParseExact($timestamp, 'yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
                    if ($eventAt -lt $lastEventAt) { continue }
                    $lastEventAt = $eventAt
                    if ($restarted) {
                        $hadClients = $clients.Count -gt 0
                        $clients.Clear()
                        if (Test-Path -LiteralPath $snapshot) { Restore-LocalLayout }
                        if ($hadClients -and $LockOnDisconnect) { Lock-LocalScreen }
                        $previousCount = 0
                    } elseif ($Matches.event -eq 'connected') {
                        [void]$clients.Add($Matches.id)
                    } else {
                        [void]$clients.Remove($Matches.id)
                    }
                }
            }
        }

        if ($clients.Count -eq 0 -and ((Test-Path -LiteralPath $snapshot) -or $previousCount -gt 0)) {
            Write-Status 'No Parsec clients remain.'
            if (Test-Path -LiteralPath $snapshot) { Restore-LocalLayout }
            if ($LockOnDisconnect) { Lock-LocalScreen }
        } elseif ($previousCount -eq 0 -and $clients.Count -gt 0) {
            try {
                Write-Status 'First Parsec client connected.'
                Switch-ToVirtualDisplay
            } catch {
                Write-Status ('Switch failed: ' + $_.Exception.Message)
                if (Test-Path -LiteralPath $snapshot) { Restore-LocalLayout }
            }
        } elseif ($script:virtualDisplay) {
            try { $script:virtualDisplay.CheckHealth() }
            catch {
                Write-Status ('Virtual display became unavailable: ' + $_.Exception.Message)
                Restore-LocalLayout
            }
        }
    }
} catch {
    if ($ownsLock) { Write-Status ('Watcher stopped: ' + $_.Exception.Message) }
    throw
} finally {
    try {
        if ($ownsLock) {
            try {
                if (Test-Path -LiteralPath $snapshot) { Restore-LocalLayout }
            } finally {
                Close-VirtualDisplay
                $watchLock.ReleaseMutex()
            }
        }
    } finally { $watchLock.Dispose() }
}
