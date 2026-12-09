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
