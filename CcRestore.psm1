# cc-restore: logic for remembering and restoring Claude Code terminal sessions.
# This file must stay ASCII-only (Windows PowerShell 5.1 reads BOM-less files as ANSI).

Set-StrictMode -Version 2

function Get-Prop {
    # Reads a property that may be absent (strict mode would throw on a plain access).
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    $p = $Object.PSObject.Properties[$Name]
    if ($null -eq $p) { return $null }
    return $p.Value
}

function ConvertFrom-AgentsJson {
    # Parses the output of `claude agents --json` and keeps interactive sessions only.
    # The only place that knows the shape of that output.
    param([string]$Json)
    if ($null -eq $Json -or -not $Json.TrimStart().StartsWith('[')) {
        throw 'claude agents --json did not return a JSON array'
    }
    # 5.1 emits the whole array as one pipeline object; going through a variable
    # gives the elements for both one-element and many-element arrays.
    if (($Json -replace '\s', '') -eq '[]') { return @() }
    $parsed = ConvertFrom-Json -InputObject $Json
    $result = @()
    $recognized = 0
    foreach ($i in @($parsed)) {
        if ($null -eq $i) { continue }
        $kind = Get-Prop $i 'kind'
        if ($null -eq $kind) { continue }
        $recognized++
        if ($kind -ne 'interactive') { continue }
        $sid = Get-Prop $i 'sessionId'
        $cwd = Get-Prop $i 'cwd'
        if ([string]::IsNullOrEmpty($sid) -or [string]::IsNullOrEmpty($cwd)) { continue }
        $result += [pscustomobject]@{
            pid       = [int](Get-Prop $i 'pid')
            startedAt = [long](Get-Prop $i 'startedAt')
            sessionId = [string]$sid
            cwd       = [string]$cwd
            name      = [string](Get-Prop $i 'name')
            status    = [string](Get-Prop $i 'status')
        }
    }
    # A non-empty array without a single record we recognize means the output
    # format changed. Reporting that as "no sessions" would quietly empty the
    # restore set, so it is a failure instead.
    if ($recognized -eq 0) {
        throw 'claude agents --json returned an array without a single session record (has the format changed?)'
    }
    return $result
}

function Get-SafeFlags {
    # Picks the launch flags that are safe to replay on restore out of a process
    # command line. Everything else is dropped on purpose: a positional prompt or a
    # session selector must never be replayed.
    param([string]$CommandLine)
    $noValue   = @('--dangerously-skip-permissions', '--chrome')
    $oneValue  = @('--permission-mode', '--model')
    $manyValue = @('--add-dir')
    $out = @()
    if ([string]::IsNullOrEmpty($CommandLine)) { return $out }
    # An escaped quote (\") makes the simple tokenizer below lose track of where a
    # quoted prompt ends, and flag-like words inside the prompt would be taken for
    # flags. Restoring without flags is the safe side.
    if ($CommandLine.Contains('\"')) { return $out }

    $raw = @([regex]::Matches($CommandLine, '(?:"[^"]*"|[^\s"])+') | ForEach-Object { $_.Value })
    # Index 0 is the program itself.
    for ($i = 1; $i -lt $raw.Count; $i++) {
        $token = $raw[$i]
        if ($token.StartsWith('"')) { continue }   # a quoted argument is never a flag
        $name = $token -replace '"', ''
        if ($noValue -ccontains $name) {
            $out += $name
        }
        elseif ($oneValue -ccontains $name) {
            if (($i + 1) -lt $raw.Count -and -not $raw[$i + 1].StartsWith('-')) {
                $out += $name
                $out += ($raw[$i + 1] -replace '"', '')
                $i++
            }
        }
        elseif ($manyValue -ccontains $name) {
            $values = @()
            while (($i + 1) -lt $raw.Count -and -not $raw[$i + 1].StartsWith('-')) {
                $values += ($raw[$i + 1] -replace '"', '')
                $i++
            }
            if ($values.Count -gt 0) { $out += $name; $out += $values }
        }
        else {
            foreach ($f in ($oneValue + $manyValue)) {
                if ($name.StartsWith($f + '=') -and $name.Length -gt ($f.Length + 1)) { $out += $name; break }
            }
        }
    }
    return $out
}

# ---- state -------------------------------------------------------------------
# State shape: { lastTick: <unix ms>; sessions: [ entry, ... ] }
# Entry: key ("<pid>:<startedAt>", identifies one process), pid, startedAt,
#        sessionId, cwd, name, status, flags (string[]), lastSeen (unix ms).

$script:MaxEntryAgeMs = 86400000

function ConvertTo-Entry {
    # Canonical copy of an entry. Arrays are rebuilt explicitly: 5.1 turns a
    # one-element array into a scalar and an empty one into $null on the way
    # through JSON and the pipeline.
    param($Entry)
    $flags = New-Object System.Collections.Generic.List[string]
    foreach ($f in @(Get-Prop $Entry 'flags')) {
        if ($null -ne $f) { $flags.Add([string]$f) }
    }
    return [pscustomobject]@{
        key       = [string](Get-Prop $Entry 'key')
        pid       = [int](Get-Prop $Entry 'pid')
        startedAt = [long](Get-Prop $Entry 'startedAt')
        sessionId = [string](Get-Prop $Entry 'sessionId')
        cwd       = [string](Get-Prop $Entry 'cwd')
        name      = [string](Get-Prop $Entry 'name')
        status    = [string](Get-Prop $Entry 'status')
        flags     = $flags.ToArray()
        lastSeen  = [long](Get-Prop $Entry 'lastSeen')
    }
}

function Get-StateEntries {
    param($State)
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($e in @(Get-Prop $State 'sessions')) {
        if ($null -ne $e) { $list.Add((ConvertTo-Entry $e)) }
    }
    return ,$list
}

function Update-State {
    # Folds the currently live sessions into the state. Never mutates its input.
    # GetFlags (pid -> string[]) is called once per process, when it is first seen.
    param($State, [object[]]$Live, [long]$NowMs, [scriptblock]$GetFlags)
    $entries = Get-StateEntries $State
    $byKey = @{}
    foreach ($e in $entries) { $byKey[$e.key] = $e }

    foreach ($l in @($Live)) {
        if ($null -eq $l) { continue }
        $key = '{0}:{1}' -f $l.pid, $l.startedAt
        if ($byKey.ContainsKey($key)) {
            $e = $byKey[$key]
            $e.sessionId = [string]$l.sessionId
            $e.cwd = [string]$l.cwd
            $e.name = [string]$l.name
            $e.status = [string]$l.status
            $e.lastSeen = $NowMs
        }
        else {
            $flags = @()
            try { $flags = @(& $GetFlags $l.pid) } catch { $flags = @() }
            $e = ConvertTo-Entry ([pscustomobject]@{
                key = $key; pid = $l.pid; startedAt = $l.startedAt; sessionId = $l.sessionId
                cwd = $l.cwd; name = $l.name; status = $l.status; flags = $flags; lastSeen = $NowMs
            })
            $byKey[$key] = $e
            $entries.Add($e)
        }
    }

    $kept = New-Object System.Collections.Generic.List[object]
    foreach ($e in $entries) {
        if (($NowMs - $e.lastSeen) -le $script:MaxEntryAgeMs) { $kept.Add($e) }
    }
    return [pscustomobject]@{ lastTick = $NowMs; sessions = $kept.ToArray() }
}

function Read-State {
    # Returns $null when the file does not exist; throws when it cannot be parsed.
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $text = [IO.File]::ReadAllText($Path, (New-Object Text.UTF8Encoding($false)))
    if ([string]::IsNullOrWhiteSpace($text)) { throw "state file is empty: $Path" }
    $o = ConvertFrom-Json -InputObject $text
    if ($null -eq $o -or $null -eq $o.PSObject.Properties['lastTick']) {
        throw "state file has no lastTick: $Path"
    }
    $entries = Get-StateEntries $o
    return [pscustomobject]@{ lastTick = [long]$o.lastTick; sessions = $entries.ToArray() }
}

function Write-State {
    # UTF-8 without BOM, written to a temp file and swapped in, so a crash
    # mid-write cannot leave a half-written state file.
    param([string]$Path, $State)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $entries = Get-StateEntries $State
    $obj = [ordered]@{ lastTick = [long](Get-Prop $State 'lastTick'); sessions = $entries.ToArray() }
    $json = ConvertTo-Json -InputObject $obj -Depth 6
    $tmp = $Path + '.tmp'
    $bytes = (New-Object Text.UTF8Encoding($false)).GetBytes($json)
    $stream = New-Object IO.FileStream($tmp, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try {
        $stream.Write($bytes, 0, $bytes.Length)
        # Through to the disk: after a power cut the rename may survive while
        # unflushed data does not.
        $stream.Flush($true)
    }
    finally { $stream.Dispose() }
    if (Test-Path -LiteralPath $Path) {
        # The previous state stays as <file>.bak, see Read-StateOrBackup.
        [IO.File]::Replace($tmp, $Path, ($Path + '.bak'))
    }
    else {
        [IO.File]::Move($tmp, $Path)
    }
}

function Read-StateOrBackup {
    # The state, or the previous one when the file is damaged (power cut, blue
    # screen). $null when there is nothing usable. Never throws.
    param([string]$Path)
    try { return (Read-State -Path $Path) } catch { }
    try { return (Read-State -Path ($Path + '.bak')) } catch { }
    return $null
}

# ---- watcher health ------------------------------------------------------------
# The heartbeat is the time of the watcher's last attempt; lastTick in the state is
# the time of its last successful snapshot. The gap between them tells a watcher
# that could not list sessions from a machine that was simply switched off.

$script:MaxBlindMs = 300000      # 5 minutes without a snapshot: do not trust it
$script:HealthyAgeMs = 30000     # 3 ticks

function Write-Heartbeat {
    param([string]$Path, [long]$NowMs)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    [IO.File]::WriteAllText($Path, [string]$NowMs, (New-Object Text.UTF8Encoding($false)))
}

function Read-Heartbeat {
    # 0 when there is no usable heartbeat.
    param([string]$Path)
    try {
        if (-not (Test-Path -LiteralPath $Path)) { return [long]0 }
        $value = [long]0
        if ([long]::TryParse(([IO.File]::ReadAllText($Path)).Trim(), [ref]$value)) { return $value }
    }
    catch { }
    return [long]0
}

function Test-SnapshotFresh {
    # $false when the watcher kept running for more than 5 minutes after its last
    # snapshot: it could not see the sessions, so the snapshot says nothing about
    # what was open at shutdown.
    param($State, [long]$HeartbeatMs)
    if ($null -eq $State -or $HeartbeatMs -le 0) { return $true }
    return (($HeartbeatMs - [long](Get-Prop $State 'lastTick')) -le $script:MaxBlindMs)
}

function Get-WatcherHealth {
    # 'recording', 'blind' (runs but cannot list sessions) or 'stopped'.
    param($State, [long]$HeartbeatMs, [long]$NowMs)
    if ($HeartbeatMs -le 0 -or ($NowMs - $HeartbeatMs) -gt $script:HealthyAgeMs) { return 'stopped' }
    if ($null -eq $State -or ($NowMs - [long](Get-Prop $State 'lastTick')) -gt $script:HealthyAgeMs) { return 'blind' }
    return 'recording'
}

function Invoke-WatchTick {
    # One watcher step. Returns $false and leaves the state file alone when the
    # list of live sessions could not be obtained: a failed listing is not the
    # same as "no sessions".
    param([string]$StatePath, [scriptblock]$GetLive, [scriptblock]$GetFlags, [long]$NowMs)
    try { $live = @(& $GetLive) } catch { return $false }
    $state = $null
    $state = Read-StateOrBackup -Path $StatePath   # damaged: previous state, else start over
    $new = Update-State -State $state -Live $live -NowMs $NowMs -GetFlags $GetFlags
    Write-State -Path $StatePath -State $new
    return $true
}

# ---- restore -----------------------------------------------------------------

function Select-RestoreSet {
    # Sessions that were alive within WindowMs before the watcher's last tick,
    # i.e. the ones that died together with the system rather than being closed
    # earlier by the user. Oldest first, one entry per sessionId, minus the ones
    # that are already running.
    param($State, [string[]]$LiveSessionIds, [long]$WindowMs = 90000)
    if ($null -eq $State) { return @() }
    $lastTick = [long](Get-Prop $State 'lastTick')
    $best = @{}
    foreach ($e in @(Get-Prop $State 'sessions')) {
        if ($null -eq $e) { continue }
        $sid = [string](Get-Prop $e 'sessionId')
        $seen = [long](Get-Prop $e 'lastSeen')
        if ($seen -lt ($lastTick - $WindowMs)) { continue }
        if (@($LiveSessionIds) -contains $sid) { continue }
        if ($best.ContainsKey($sid)) {
            $other = $best[$sid]
            $otherSeen = [long](Get-Prop $other 'lastSeen')
            $newer = ($seen -gt $otherSeen) -or
                     (($seen -eq $otherSeen) -and ([long](Get-Prop $e 'startedAt') -gt [long](Get-Prop $other 'startedAt')))
            if (-not $newer) { continue }
        }
        $best[$sid] = $e
    }
    return @($best.Values | Sort-Object { [long](Get-Prop $_ 'startedAt') })
}

function New-RestorePlan {
    # Decides per session: resume it, start a fresh one (nothing was ever said in
    # it, so there is no transcript to resume), or skip it.
    param([object[]]$Entries, [scriptblock]$TestCwd, [scriptblock]$TestTranscript)
    $plan = @()
    foreach ($e in @($Entries)) {
        if ($null -eq $e) { continue }
        $action = 'resume'; $reason = $null
        if (-not (& $TestCwd $e.cwd)) { $action = 'skip'; $reason = 'cwd-missing' }
        elseif (-not (& $TestTranscript $e.sessionId)) { $action = 'fresh' }
        $plan += [pscustomobject]@{ action = $action; reason = $reason; entry = $e }
    }
    return $plan
}

function ConvertTo-PsLiteral {
    # A PowerShell single-quoted literal. PowerShell also accepts the typographic
    # quotes U+2018..U+201B as delimiters; the engine's own escaper doubles all of them.
    param([string]$Text)
    return "'" + [System.Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($Text) + "'"
}

function Build-WtArguments {
    # Argument string for wt.exe: one new window, one tab per session.
    # The claude command travels base64-encoded (-EncodedCommand), so no quote,
    # space or semicolon in a path or flag can break out of it; wt splits its own
    # command line on ';'.
    param([object[]]$Plan)
    $tabs = @()
    foreach ($item in @($Plan)) {
        if ($null -eq $item) { continue }
        if ($item.action -ne 'resume' -and $item.action -ne 'fresh') { continue }
        $e = $item.entry
        $parts = @('claude')
        if ($item.action -eq 'resume') {
            $parts += '--resume'
            $parts += (ConvertTo-PsLiteral ([string]$e.sessionId))
        }
        foreach ($f in @(Get-Prop $e 'flags')) {
            if ($null -ne $f) { $parts += (ConvertTo-PsLiteral ([string]$f)) }
        }
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($parts -join ' '))

        $dir = ([string]$e.cwd).Replace(';', '\;')
        # A trailing backslash would escape the closing quote.
        if ($dir.EndsWith('\')) { $dir += '\' }
        $tabs += ('new-tab -d "{0}" powershell.exe -NoExit -EncodedCommand {1}' -f $dir, $encoded)
    }
    if ($tabs.Count -eq 0) { return $null }
    return '-w new ' + ($tabs -join ' ; ')
}

# ---- input/output (thin, not unit-tested) ------------------------------------

function Get-DataDir {
    # CC_RESTORE_HOME lets checks run against a scratch folder.
    if ($env:CC_RESTORE_HOME) { return $env:CC_RESTORE_HOME }
    return (Join-Path $env:LOCALAPPDATA 'cc-restore')
}

function Get-LiveSessions {
    # Throws when the list cannot be obtained, so that callers can tell a failed
    # listing from "no sessions".
    $exe = (Get-Command claude -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    $out = Invoke-NativeCapture -FilePath $exe -Arguments 'agents --json' -TimeoutMs 15000
    return ConvertFrom-AgentsJson -Json $out
}

function Invoke-NativeCapture {
    # Runs a program and returns its standard output decoded as UTF-8. Throws on a
    # non-zero exit code and when the program does not finish in time: a watcher
    # stuck on a hung call would stop recording without a trace.
    param([string]$FilePath, [string]$Arguments, [int]$TimeoutMs = 15000)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = $Arguments
    $psi.WorkingDirectory = $env:USERPROFILE
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $process = [System.Diagnostics.Process]::Start($psi)
    try {
        $process.StandardInput.Close()
        $reading = $process.StandardOutput.ReadToEndAsync()
        if (-not $process.WaitForExit($TimeoutMs)) {
            try { $process.Kill() } catch { }
            throw "no answer within $TimeoutMs ms: $FilePath $Arguments"
        }
        $process.WaitForExit()   # lets the asynchronous read finish
        if ($process.ExitCode -ne 0) { throw "exit code $($process.ExitCode): $FilePath $Arguments" }
        return $reading.Result
    }
    finally { $process.Dispose() }
}

function Get-ProcessCommandLine {
    param([int]$ProcessId)
    $p = Get-CimInstance Win32_Process -Filter "ProcessId=$ProcessId" -ErrorAction Stop
    return [string](Get-Prop $p 'CommandLine')
}

function Test-Transcript {
    # Is there a saved conversation for this session id? Found by file name, so
    # this does not depend on how Claude Code names project folders.
    param([string]$SessionId)
    if ($SessionId -notmatch '^[0-9A-Za-z-]+$') { return $false }
    $root = $env:CLAUDE_CONFIG_DIR
    if (-not $root) { $root = Join-Path $env:USERPROFILE '.claude' }
    return (Test-Path -Path (Join-Path $root "projects\*\$SessionId.jsonl") -PathType Leaf)
}

function Write-Log {
    # Never throws: logging must not take the watcher down.
    param([string]$Message)
    try {
        $dir = Get-DataDir
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        $path = Join-Path $dir 'cc-restore.log'
        if ((Test-Path -LiteralPath $path) -and ((Get-Item -LiteralPath $path).Length -gt 1MB)) {
            Move-Item -LiteralPath $path -Destination ($path + '.1') -Force
        }
        $line = '{0} {1}{2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message, "`r`n"
        [IO.File]::AppendAllText($path, $line, (New-Object Text.UTF8Encoding($false)))
    }
    catch { }
}
