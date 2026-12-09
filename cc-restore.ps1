# cc-restore: remembers the Claude Code sessions open in the terminal and reopens
# them after the next Windows logon.
#
#   cc-restore.ps1 logon               wait, restore what was open at shutdown, then watch
#   cc-restore.ps1 watch               record live sessions every 10 seconds
#   cc-restore.ps1 restore [-DryRun]   repeat the restore prepared at the last logon
#   cc-restore.ps1 list                show live sessions and the last prepared restore
#   cc-restore.ps1 install|uninstall   add or remove the logon task
#
# This file must stay ASCII-only (Windows PowerShell 5.1 reads BOM-less files as ANSI).

param(
    [Parameter(Position = 0)]
    [ValidateSet('logon', 'watch', 'restore', 'list', 'install', 'uninstall')]
    [string]$Mode,
    [switch]$DryRun
)

Set-StrictMode -Version 2
Import-Module (Join-Path $PSScriptRoot 'CcRestore.psm1') -Force -DisableNameChecking

$TickSeconds = 10
$LogonDelaySeconds = 20

function Get-NowMs { [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() }

function Say {
    # To the console and to the log. Write-Host, not Write-Output: this is called
    # from functions that return values, and pipeline output would become part of
    # what they return.
    param([string]$Message)
    Write-Host $Message
    Write-Log $Message
}

function Start-Watch {
    # One watcher per data folder.
    $suffix = [Math]::Abs((Get-DataDir).ToLowerInvariant().GetHashCode())
    $created = $false
    $mutex = New-Object System.Threading.Mutex($true, "Local\cc-restore-watch-$suffix", [ref]$created)
    if (-not $created) {
        Say 'watch: another watcher is already running, exiting'
        return
    }
    try {
        Write-Log "watch: started (pid $PID)"
        $statePath = Join-Path (Get-DataDir) 'state.json'
        $failing = $false
        $heartbeatPath = Join-Path (Get-DataDir) 'heartbeat'
        while ($true) {
            $script:ListError = $null
            $ok = $false
            # The time of this attempt, kept apart from the state: see Test-SnapshotFresh.
            try { Write-Heartbeat -Path $heartbeatPath -NowMs (Get-NowMs) } catch { }
            try {
                $ok = Invoke-WatchTick -StatePath $statePath -NowMs (Get-NowMs) `
                    -GetLive { try { Get-LiveSessions } catch { $script:ListError = $_.Exception.Message; throw } } `
                    -GetFlags { param($p) Get-SafeFlags -CommandLine (Get-ProcessCommandLine -ProcessId $p) }
            }
            catch {
                $script:ListError = "tick failed: $($_.Exception.Message)"
            }
            # One log line per failure streak, not one every 10 seconds.
            if (-not $ok -and -not $failing) { Write-Log "watch: state not updated: $script:ListError" }
            if ($ok -and $failing) { Write-Log 'watch: working again' }
            $failing = -not $ok
            Start-Sleep -Seconds $TickSeconds
        }
    }
    finally {
        $mutex.ReleaseMutex()
        $mutex.Dispose()
    }
}

function Get-PendingPlan {
    # Reads pending.json and works out what to do with each session.
    # Returns $null when there is nothing to work with (the reason is printed).
    param([switch]$AssumeNoneRunningOnFailure)
    $pendingPath = Join-Path (Get-DataDir) 'pending.json'
    $pending = $null
    try { $pending = Read-State -Path $pendingPath }
    catch { Say "restore: pending.json is unreadable: $($_.Exception.Message)"; return $null }
    if ($null -eq $pending) { Say 'restore: no pending.json yet, nothing to restore'; return $null }

    $liveIds = @()
    try { $liveIds = @(Get-LiveSessions | ForEach-Object { $_.sessionId }) }
    catch {
        if (-not $AssumeNoneRunningOnFailure) {
            Say "restore: cannot tell which sessions are already running ($($_.Exception.Message)); not opening anything"
            return $null
        }
        Write-Log "restore: could not list running sessions, assuming none: $($_.Exception.Message)"
    }

    $all = @($pending.sessions)
    $entries = @($all | Where-Object { $liveIds -notcontains $_.sessionId })
    $plan = @(New-RestorePlan -Entries $entries `
        -TestCwd { param($c) Test-Path -LiteralPath $c -PathType Container } `
        -TestTranscript { param($s) Test-Transcript -SessionId $s })
    return [pscustomobject]@{ plan = $plan; alreadyRunning = ($all.Count - $entries.Count) }
}

function Format-PlanItem {
    param($Item)
    $e = $Item.entry
    $text = '{0,-6} {1}  [{2}]' -f $Item.action, $e.cwd, $e.name
    if ($Item.reason) { $text += "  ($($Item.reason))" }
    if ($e.status -eq 'busy') { $text += '  (was busy at shutdown)' }
    return $text
}

function Invoke-Restore {
    param([switch]$DryRun, [switch]$AssumeNoneRunningOnFailure)
    $r = Get-PendingPlan -AssumeNoneRunningOnFailure:$AssumeNoneRunningOnFailure
    if ($null -eq $r) { return }
    $plan = @($r.plan)
    $wtArgs = Build-WtArguments -Plan $plan
    $prefix = 'restore'
    if ($DryRun) { $prefix = 'restore (dry run)' }

    foreach ($item in $plan) { Say ("{0}: {1}" -f $prefix, (Format-PlanItem $item)) }
    if ($r.alreadyRunning -gt 0) { Say "${prefix}: $($r.alreadyRunning) session(s) already running, left alone" }
    if ($null -eq $wtArgs) { Say "${prefix}: nothing to open"; return }
    if ($DryRun) { Write-Output "wt.exe $wtArgs"; return }

    Start-Process -FilePath 'wt.exe' -ArgumentList $wtArgs
    $opened = @($plan | Where-Object { $_.action -ne 'skip' }).Count
    Say "restore: opened $opened tab(s)"
}

function Invoke-Logon {
    Start-Sleep -Seconds $LogonDelaySeconds
    $dir = Get-DataDir
    $state = Read-StateOrBackup -Path (Join-Path $dir 'state.json')
    if ($null -eq $state) { Write-Log 'logon: no usable saved state, nothing to restore' }
    # Read before the watcher starts and overwrites it.
    $heartbeat = Read-Heartbeat -Path (Join-Path $dir 'heartbeat')

    $liveIds = @()
    try { $liveIds = @(Get-LiveSessions | ForEach-Object { $_.sessionId }) }
    catch { Write-Log "logon: could not list running sessions, assuming none: $($_.Exception.Message)" }

    # Saved before the watcher starts, so the set survives it and can be replayed by hand.
    $set = @(Select-RestoreSet -State $state -LiveSessionIds $liveIds)
    Write-State -Path (Join-Path $dir 'pending.json') -State ([pscustomobject]@{ lastTick = (Get-NowMs); sessions = $set })
    Write-Log "logon: $($set.Count) session(s) were open at shutdown"

    if (Test-SnapshotFresh -State $state -HeartbeatMs $heartbeat) {
        try { Invoke-Restore -AssumeNoneRunningOnFailure | Out-Null }
        catch { Write-Log "logon: restore failed: $($_.Exception.Message)" }
    }
    else {
        $minutes = [int](($heartbeat - $state.lastTick) / 60000)
        Write-Log ("logon: NOT opening anything: before shutdown the watcher ran for $minutes min without being " +
            "able to list sessions, so the saved list is out of date. See 'restore -DryRun'; 'restore' opens it anyway.")
    }
    Start-Watch
}

function Show-List {
    $live = $null
    try { $live = @(Get-LiveSessions) } catch { Write-Output "Cannot list live sessions: $($_.Exception.Message)" }
    if ($null -ne $live) {
        Write-Output "Live sessions: $($live.Count)"
        foreach ($s in ($live | Sort-Object startedAt)) {
            Write-Output ('  {0,-5} {1}  [{2}]  {3}' -f $s.status, $s.cwd, $s.name, $s.sessionId)
        }
    }
    Write-Output ''
    Write-Output "Data folder: $(Get-DataDir)"
    $state = Read-StateOrBackup -Path (Join-Path (Get-DataDir) 'state.json')
    $heartbeat = Read-Heartbeat -Path (Join-Path (Get-DataDir) 'heartbeat')
    $now = Get-NowMs
    switch (Get-WatcherHealth -State $state -HeartbeatMs $heartbeat -NowMs $now) {
        'recording' {
            $recent = @(Select-RestoreSet -State $state -LiveSessionIds @())
            Write-Output ("Watcher: recording, last snapshot {0} s ago, {1} session(s) in it" -f [int](($now - $state.lastTick) / 1000), $recent.Count)
        }
        'blind'     { Write-Output 'Watcher: RUNNING BUT NOT RECORDING - it cannot list sessions, see cc-restore.log' }
        default     { Write-Output 'Watcher: NOT RUNNING - nothing is being recorded (run "install")' }
    }
    $pendingPath = Join-Path (Get-DataDir) 'pending.json'
    if (-not (Test-Path -LiteralPath $pendingPath)) {
        Write-Output 'Last prepared restore: none yet'
        return
    }
    Write-Output 'Last prepared restore (what "restore" would do now):'
    $r = Get-PendingPlan
    if ($null -eq $r) { return }
    foreach ($item in @($r.plan)) { Write-Output ('  ' + (Format-PlanItem $item)) }
    Write-Output "  already running: $($r.alreadyRunning)"
}

# ---- install / uninstall -----------------------------------------------------

$TaskName = 'cc-restore'

function Get-LaunchArguments {
    # conhost --headless runs the script with a console but without a window.
    param([string]$ModeName)
    return ('--headless powershell.exe -NoProfile -ExecutionPolicy Bypass -File "{0}" {1}' -f $PSCommandPath, $ModeName)
}

function Get-ShortcutPath {
    return (Join-Path ([Environment]::GetFolderPath('Startup')) 'cc-restore.lnk')
}

function Stop-Watchers {
    # Stops other instances of this script that are in watch or logon mode.
    $stopped = 0
    $procs = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'")
    foreach ($p in $procs) {
        if ($p.ProcessId -eq $PID -or -not $p.CommandLine) { continue }
        if ($p.CommandLine.IndexOf($PSCommandPath, [StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
        if ($p.CommandLine -notmatch '\s(watch|logon)\s*$') { continue }
        try { Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop; $stopped++ } catch { }
    }
    return $stopped
}

function Install-CcRestore {
    $user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $method = $null
    try {
        $action = New-ScheduledTaskAction -Execute 'conhost.exe' -Argument (Get-LaunchArguments 'logon')
        $trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
        # Interactive: the task runs in the user's desktop session, so the terminal window is visible.
        $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
        # No time limit: by default Task Scheduler kills a task after 72 hours.
        $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) `
            -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew
        Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal `
            -Settings $settings -Force -ErrorAction Stop | Out-Null
        $method = "scheduled task '$TaskName' (at logon)"
        if (Test-Path -LiteralPath (Get-ShortcutPath)) { Remove-Item -LiteralPath (Get-ShortcutPath) -Force }
    }
    catch {
        Write-Output "Could not register a scheduled task ($($_.Exception.Message)); using the Startup folder instead."
        $shell = New-Object -ComObject WScript.Shell
        $lnk = $shell.CreateShortcut((Get-ShortcutPath))
        $lnk.TargetPath = Join-Path $env:SystemRoot 'System32\conhost.exe'
        $lnk.Arguments = Get-LaunchArguments 'logon'
        $lnk.WindowStyle = 7
        $lnk.Save()
        $method = "shortcut $(Get-ShortcutPath)"
    }

    # Start recording right away. Deliberately "watch", not "logon": a logon run in
    # the middle of a working day would reopen sessions closed a minute ago.
    $null = Stop-Watchers
    Start-Process -FilePath 'conhost.exe' -ArgumentList (Get-LaunchArguments 'watch') -WindowStyle Hidden

    Say "install: autostart via $method; watcher started"
    Write-Output "Data folder: $(Get-DataDir)"
    if ($env:CC_RESTORE_HOME) {
        Write-Output 'Note: CC_RESTORE_HOME is set only for this console; after a logon the default data folder is used.'
    }
}

function Uninstall-CcRestore {
    $removed = @()
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        $removed += "scheduled task '$TaskName'"
    }
    if (Test-Path -LiteralPath (Get-ShortcutPath)) {
        Remove-Item -LiteralPath (Get-ShortcutPath) -Force
        $removed += 'Startup shortcut'
    }
    $stopped = Stop-Watchers
    if ($removed.Count -eq 0) { $removed = @('nothing was installed') }
    Say "uninstall: removed $($removed -join ', '); stopped $stopped watcher(s)"
    Write-Output "Data folder left in place: $(Get-DataDir)"
}

switch ($Mode) {
    'watch'     { Start-Watch }
    'restore'   { Invoke-Restore -DryRun:$DryRun }
    'logon'     { Invoke-Logon }
    'list'      { Show-List }
    'install'   { Install-CcRestore }
    'uninstall' { Uninstall-CcRestore }
    default     {
        Write-Output 'Usage: cc-restore.ps1 <logon|watch|restore|list|install|uninstall> [-DryRun]'
    }
}
