#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateSet('Install', 'Status', 'Uninstall')][string]$Action = 'Install',
    [string]$LogPath,
    [switch]$LockOnDisconnect
)

$ErrorActionPreference = 'Stop'
if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) { throw 'Parsec Display Watcher requires Windows.' }
if (($LogPath -or $LockOnDisconnect) -and $Action -ne 'Install') {
    throw '-LogPath and -LockOnDisconnect apply to installation only.'
}

$name = 'Parsec Display Watcher'
$watcher = Join-Path $PSScriptRoot 'Watch-ParsecDisplay.ps1'
$launcher = Join-Path $PSScriptRoot 'Start-ParsecDisplay.js'
$task = Get-ScheduledTask -TaskName $name -TaskPath '\' -ErrorAction SilentlyContinue
$quotedWatcher = '"' + $watcher + '"'
if ($task -and -not ($task.Actions | Where-Object {
            $_.Execute -like '*\wscript.exe' -and $_.Arguments -and
                $_.Arguments.IndexOf($quotedWatcher, [StringComparison]::OrdinalIgnoreCase) -ge 0
        })) {
    throw "A task named '$name' already belongs to a different installation. This copy will not replace it."
}

if ($Action -eq 'Status') {
    if ($task) {
        $lockEnabled = [bool]($task.Actions | Where-Object {
                $_.Arguments -and $_.Arguments.IndexOf('-LockOnDisconnect', [StringComparison]::OrdinalIgnoreCase) -ge 0
            })
        $task | Select-Object TaskName, State, @{ Name = 'LockOnDisconnect'; Expression = { $lockEnabled } }
        Get-ScheduledTaskInfo -TaskName $name -TaskPath '\' | Select-Object LastRunTime, LastTaskResult
    } else {
        Write-Output 'This copy is not installed.'
    }
    $status = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'ParsecDisplayWatcher\status.log'
    if (Test-Path -LiteralPath $status) { Get-Content -LiteralPath $status -Tail 10 }
    return
}

if ($Action -eq 'Uninstall') {
    if (-not $task) { Write-Output 'This copy is not installed.'; return }
    if ($PSCmdlet.ShouldProcess($name, 'Stop and unregister the logon task')) {
        if ($task.State -eq 'Running') { Stop-ScheduledTask -TaskName $name -TaskPath '\' }
        & $watcher -Restore
        Unregister-ScheduledTask -TaskName $name -TaskPath '\' -Confirm:$false
        Write-Output 'Uninstalled the login task.'
    }
    return
}

if ($task) {
    if ($LogPath -or $LockOnDisconnect) {
        throw 'Uninstall this task before reinstalling with different options.'
    }
    if ($task.State -eq 'Disabled') { throw 'The task exists but is disabled. Uninstall it before reinstalling.' }
    if ($task.State -ne 'Running' -and $PSCmdlet.ShouldProcess($name, 'Start the existing task')) {
        Start-ScheduledTask -TaskName $name -TaskPath '\'
    }
    return
}

$checkArguments = @{}
if ($LogPath) {
    $LogPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($LogPath)
    $checkArguments.LogPath = $LogPath
}
& $watcher -Check @checkArguments

$engineName = if ($PSVersionTable.PSEdition -eq 'Core') { 'pwsh.exe' } else { 'powershell.exe' }
$engine = Join-Path $PSHOME $engineName
if ($engineName -eq 'pwsh.exe') {
    $storeAlias = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'Microsoft\WindowsApps\pwsh.exe'
    if ($engine -like '*\WindowsApps\*' -and (Test-Path -LiteralPath $storeAlias -PathType Leaf)) {
        $engine = $storeAlias
    }
}
$wscript = Join-Path $env:SystemRoot 'System32\wscript.exe'
$arguments = '//B //Nologo //E:JScript "{0}" "{1}" {2}' -f $launcher, $engine, $quotedWatcher
if ($LogPath) { $arguments += ' -LogPath "' + $LogPath + '"' }
if ($LockOnDisconnect) { $arguments += ' -LockOnDisconnect' }

$user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
$taskAction = New-ScheduledTaskAction -Execute $wscript -Argument $arguments -WorkingDirectory $PSScriptRoot
$trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
$principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) `
    -MultipleInstances IgnoreNew
if ($PSCmdlet.ShouldProcess($name, 'Register and start the logon task')) {
    Register-ScheduledTask -TaskName $name -TaskPath '\' -Action $taskAction -Trigger $trigger `
        -Principal $principal -Settings $settings -Description 'Switch to a software virtual display during Parsec hosting.' | Out-Null
    Start-ScheduledTask -TaskName $name -TaskPath '\'
    Write-Output "Registered and started '$name'."
}
