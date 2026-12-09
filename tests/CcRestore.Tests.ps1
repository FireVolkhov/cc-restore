Import-Module "$PSScriptRoot\..\CcRestore.psm1" -Force -DisableNameChecking

Describe 'ConvertFrom-AgentsJson' {
    $two = '[{"pid":1,"cwd":"D:\\a","kind":"interactive","startedAt":1796634095925,"sessionId":"s1","name":"\u0444\u0438\u043a\u0441","status":"idle"},' +
           '{"pid":2,"cwd":"D:\\b","kind":"background","startedAt":5,"sessionId":"s2","name":"bg","status":"busy"}]'
    It 'keeps only interactive sessions' {
        $r = @(ConvertFrom-AgentsJson -Json $two)
        $r.Count | Should Be 1
        $r[0].sessionId | Should Be 's1'
        $r[0].startedAt | Should Be 1796634095925
    }
    It 'preserves a Cyrillic name' {
        (@(ConvertFrom-AgentsJson -Json $two))[0].name | Should Be (-join [char[]](0x444,0x438,0x43A,0x441))
    }
    It 'returns an empty array for []' {
        @(ConvertFrom-AgentsJson -Json '[]').Count | Should Be 0
    }
    It 'skips records without sessionId or cwd' {
        $j = '[{"pid":1,"kind":"interactive","startedAt":1,"cwd":"D:\\a"},{"pid":2,"kind":"interactive","startedAt":1,"sessionId":"s"}]'
        @(ConvertFrom-AgentsJson -Json $j).Count | Should Be 0
    }
    It 'throws on non-JSON and on a non-array' {
        { ConvertFrom-AgentsJson -Json 'Error: daemon unavailable' } | Should Throw
        { ConvertFrom-AgentsJson -Json '{"pid":1}' } | Should Throw
    }
}

Describe 'Get-SafeFlags' {
    function J($a) { @($a) -join '|' }
    It 'returns nothing for a bare launch' {
        @(Get-SafeFlags -CommandLine '"C:\Users\A\.local\bin\claude.exe"').Count | Should Be 0
    }
    It 'keeps whitelisted flags and drops the prompt' {
        J (Get-SafeFlags -CommandLine 'claude.exe --dangerously-skip-permissions --model opus "fix the bug"') |
            Should Be '--dangerously-skip-permissions|--model|opus'
    }
    It 'drops session selectors' {
        J (Get-SafeFlags -CommandLine 'claude.exe --resume abc-123 -c --session-id x --permission-mode plan') |
            Should Be '--permission-mode|plan'
    }
    It 'takes every value of --add-dir, unquoted' {
        J (Get-SafeFlags -CommandLine 'claude.exe --add-dir "D:\My Dir" D:\Other --chrome') |
            Should Be '--add-dir|D:\My Dir|D:\Other|--chrome'
    }
    It 'keeps the --flag=value form' {
        J (Get-SafeFlags -CommandLine 'claude.exe --model=opus') | Should Be '--model=opus'
    }
    It 'ignores flag-like text inside a quoted argument' {
        @(Get-SafeFlags -CommandLine 'claude.exe --append-system-prompt "--model evil"').Count | Should Be 0
    }
    It 'returns nothing for empty or null input' {
        @(Get-SafeFlags -CommandLine '').Count | Should Be 0
        @(Get-SafeFlags -CommandLine $null).Count | Should Be 0
    }
}

Describe 'Update-State' {
    $live = @([pscustomobject]@{ pid=100; startedAt=1000; sessionId='s1'; cwd='D:\a'; name='n1'; status='idle' })
    $s1 = Update-State -State $null -Live $live -NowMs 50000 -GetFlags { param($p) @('--chrome') }
    It 'records a new session' {
        $s1.lastTick | Should Be 50000
        @($s1.sessions).Count | Should Be 1
        $s1.sessions[0].key | Should Be '100:1000'
        (@($s1.sessions[0].flags) -join '|') | Should Be '--chrome'
        $s1.sessions[0].lastSeen | Should Be 50000
    }
    $live2 = @([pscustomobject]@{ pid=100; startedAt=1000; sessionId='s2'; cwd='D:\a'; name='n1'; status='busy' })
    $s2 = Update-State -State $s1 -Live $live2 -NowMs 60000 -GetFlags { throw 'must not be called for a known process' }
    It 'follows a changed sessionId and does not re-read flags' {
        @($s2.sessions).Count | Should Be 1
        $s2.sessions[0].sessionId | Should Be 's2'
        $s2.sessions[0].status | Should Be 'busy'
        (@($s2.sessions[0].flags) -join '|') | Should Be '--chrome'
        $s2.sessions[0].lastSeen | Should Be 60000
    }
    It 'keeps entries and advances lastTick when nothing is alive' {
        $s3 = Update-State -State $s2 -Live @() -NowMs 70000 -GetFlags { @() }
        $s3.lastTick | Should Be 70000
        $s3.sessions[0].lastSeen | Should Be 60000
    }
    It 'drops entries not seen for more than 86400000 ms' {
        $s4 = Update-State -State $s2 -Live @() -NowMs (60000 + 86400000 + 1) -GetFlags { @() }
        @($s4.sessions).Count | Should Be 0
    }
    It 'records the session with no flags when GetFlags fails' {
        $s5 = Update-State -State $null -Live $live -NowMs 1 -GetFlags { throw 'access denied' }
        @($s5.sessions).Count | Should Be 1
        @($s5.sessions[0].flags).Count | Should Be 0
    }
}

Describe 'Read-State / Write-State' {
    $name = -join [char[]](0x444,0x438,0x43A,0x441)
    $path = Join-Path $TestDrive 'state.json'
    $live = @([pscustomobject]@{ pid=7; startedAt=9; sessionId='s'; cwd='D:\a'; name=$name; status='idle' })
    Write-State -Path $path -State (Update-State -State $null -Live $live -NowMs 5 -GetFlags { @() })
    $r = Read-State -Path $path
    It 'round-trips one session with a Cyrillic name and empty flags' {
        @($r.sessions).Count | Should Be 1
        $r.sessions[0].name | Should Be $name
        @($r.sessions[0].flags).Count | Should Be 0
        $r.lastTick | Should Be 5
    }
    It 'writes UTF-8 without BOM and leaves no temp file' {
        ([IO.File]::ReadAllBytes($path))[0] | Should Be 0x7B
        @(Get-ChildItem $TestDrive).Count | Should Be 1
    }
    It 'returns null for a missing file and throws for a corrupt one' {
        Read-State -Path (Join-Path $TestDrive 'nope.json') | Should BeNullOrEmpty
        $bad = Join-Path $TestDrive 'bad.json'; [IO.File]::WriteAllText($bad, '{"lastTick":')
        { Read-State -Path $bad } | Should Throw
    }
}

Describe 'Invoke-WatchTick' {
    $path = Join-Path $TestDrive 'tick.json'
    $one = { @([pscustomobject]@{ pid=1; startedAt=2; sessionId='s'; cwd='D:\a'; name='n'; status='idle' }) }
    It 'writes state on success' {
        Invoke-WatchTick -StatePath $path -GetLive $one -GetFlags { @() } -NowMs 100 | Should Be $true
        (Read-State -Path $path).lastTick | Should Be 100
    }
    It 'leaves the file untouched when the listing fails' {
        $before = [IO.File]::ReadAllText($path)
        Invoke-WatchTick -StatePath $path -GetLive { throw 'boom' } -GetFlags { @() } -NowMs 200 | Should Be $false
        [IO.File]::ReadAllText($path) | Should Be $before
    }
    It 'starts over when the state file is corrupt' {
        [IO.File]::WriteAllText($path, 'garbage')
        Invoke-WatchTick -StatePath $path -GetLive $one -GetFlags { @() } -NowMs 300 | Should Be $true
        (Read-State -Path $path).lastTick | Should Be 300
    }
}

Describe 'Select-RestoreSet' {
    function E($key, $sid, $started, $seen) {
        [pscustomobject]@{ key=$key; sessionId=$sid; startedAt=$started; lastSeen=$seen; cwd='D:\a'; flags=@() }
    }
    $state = [pscustomobject]@{ lastTick = 1000000; sessions = @(
        (E 'A' 'a'     30 1000000),
        (E 'B' 'b'     10 910000),    # exactly on the window edge: included
        (E 'C' 'c'     20 909999),    # just outside: excluded
        (E 'D' 'live1' 40 1000000),   # already running: excluded
        (E 'E' 'a'      5 950000)     # same sessionId as A, seen earlier: dropped
    ) }
    $r = @(Select-RestoreSet -State $state -LiveSessionIds @('live1'))
    It 'selects sessions alive within the window, deduplicated, oldest first' {
        ($r | ForEach-Object { $_.key }) -join ',' | Should Be 'B,A'
    }
    It 'returns nothing for a null state' {
        @(Select-RestoreSet -State $null -LiveSessionIds @()).Count | Should Be 0
    }
}

Describe 'New-RestorePlan' {
    $entries = @(
        [pscustomobject]@{ sessionId='has'; cwd='D:\ok' },
        [pscustomobject]@{ sessionId='empty'; cwd='D:\ok' },
        [pscustomobject]@{ sessionId='has'; cwd='D:\gone' })
    $p = @(New-RestorePlan -Entries $entries -TestCwd { param($c) $c -eq 'D:\ok' } -TestTranscript { param($s) $s -eq 'has' })
    It 'resumes, starts fresh, or skips' {
        ($p | ForEach-Object { $_.action }) -join ',' | Should Be 'resume,fresh,skip'
        $p[2].reason | Should Be 'cwd-missing'
    }
}

Describe 'Build-WtArguments' {
    function Dec($b64) { [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($b64)) }
    function P($action, $sid, $cwd, $flags) {
        [pscustomobject]@{ action=$action; reason=$null; entry=[pscustomobject]@{ sessionId=$sid; cwd=$cwd; flags=$flags } }
    }
    $plan = @(
        (P 'resume' 'aaaa-1' 'D:\Projects\Sample' @()),
        (P 'skip'   'zzzz-9' 'D:\gone' @()),
        (P 'resume' 'bbbb-2' 'C:\My Work\' @('--model','opus','--add-dir',"D:\O'Neil Dir")),
        (P 'fresh'  'cccc-3' 'D:\' @('--chrome')))
    $s = Build-WtArguments -Plan $plan
    $tabs = $s -split ' ; '
    $cmds = [regex]::Matches($s, '-EncodedCommand (\S+)') | ForEach-Object { Dec $_.Groups[1].Value }
    It 'opens one new window with a tab per non-skipped session' {
        $s.StartsWith('-w new new-tab -d "D:\Projects\Sample" powershell.exe -NoExit -EncodedCommand ') | Should Be $true
        $tabs.Count | Should Be 3
    }
    It 'doubles a trailing backslash so the closing quote survives' {
        $tabs[1].StartsWith('new-tab -d "C:\My Work\\" ') | Should Be $true
        $tabs[2].StartsWith('new-tab -d "D:\\" ') | Should Be $true
    }
    It 'encodes the claude command with single-quoted arguments' {
        $cmds[0] | Should Be "claude --resume 'aaaa-1'"
        $cmds[1] | Should Be "claude --resume 'bbbb-2' '--model' 'opus' '--add-dir' 'D:\O''Neil Dir'"
        $cmds[2] | Should Be "claude '--chrome'"
    }
    It 'escapes a semicolon in the directory' {
        (Build-WtArguments -Plan @((P 'resume' 'x' 'D:\a;b' @()))).Contains('-d "D:\a\;b"') | Should Be $true
    }
    It 'returns null when there is nothing to open' {
        Build-WtArguments -Plan @((P 'skip' 'x' 'D:\gone' @())) | Should BeNullOrEmpty
        Build-WtArguments -Plan @() | Should BeNullOrEmpty
    }
}
