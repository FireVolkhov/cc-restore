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
    # To the console and to the log.
    param([string]$Message)
    Write-Output $Message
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
        while ($true) {
            $script:ListError = $null
            $ok = $false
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
    $state = $null
    try { $state = Read-State -Path (Join-Path $dir 'state.json') }
    catch { Write-Log "logon: state.json is unreadable, nothing to restore: $($_.Exception.Message)" }

    $liveIds = @()
    try { $liveIds = @(Get-LiveSessions | ForEach-Object { $_.sessionId }) }
    catch { Write-Log "logon: could not list running sessions, assuming none: $($_.Exception.Message)" }

    # Saved before the watcher starts, so the set survives it and can be replayed by hand.
    $set = @(Select-RestoreSet -State $state -LiveSessionIds $liveIds)
    Write-State -Path (Join-Path $dir 'pending.json') -State ([pscustomobject]@{ lastTick = (Get-NowMs); sessions = $set })
    Write-Log "logon: $($set.Count) session(s) were open at shutdown"

    try { Invoke-Restore -AssumeNoneRunningOnFailure | Out-Null }
    catch { Write-Log "logon: restore failed: $($_.Exception.Message)" }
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

switch ($Mode) {
    'watch'   { Start-Watch }
    'restore' { Invoke-Restore -DryRun:$DryRun }
    'logon'   { Invoke-Logon }
    'list'    { Show-List }
    default   {
        Write-Output 'Usage: cc-restore.ps1 <logon|watch|restore|list|install|uninstall> [-DryRun]'
    }
}
