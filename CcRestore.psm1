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
    $parsed = ConvertFrom-Json -InputObject $Json
    $result = @()
    foreach ($i in @($parsed)) {
        if ($null -eq $i) { continue }
        if ((Get-Prop $i 'kind') -ne 'interactive') { continue }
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
