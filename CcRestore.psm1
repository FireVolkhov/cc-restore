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
