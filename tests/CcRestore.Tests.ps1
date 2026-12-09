Import-Module "$PSScriptRoot\..\CcRestore.psm1" -Force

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
