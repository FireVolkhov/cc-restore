# cc-restore Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** После входа в Windows автоматически открыть в одном окне Windows Terminal все сессии Claude Code, которые были живы на момент перезагрузки.

**Architecture:** Фоновый наблюдатель раз в 10 секунд вызывает `claude agents --json` и пишет снимок живых сессий в свой файл состояния. При входе в систему скрипт берёт сессии, которые были живы в последние 90 секунд перед последней записью, и открывает их вкладками через `wt.exe` с `claude --resume <id>`. Вся логика лежит в модуле из чистых функций, скрипт-обёртка делает только ввод-вывод.

**Tech Stack:** Windows PowerShell 5.1, Pester 3.4.0 (встроенный), Windows Terminal (`wt.exe`), планировщик задач Windows, git.

**Spec:** `docs/superpowers/specs/2026-12-09-cc-restore-design.md`

## Global Constraints

- Только Windows PowerShell 5.1; PowerShell 7 на машине нет. Никаких внешних модулей и пакетов.
- Тесты под Pester 3.4.0: `Should Be`, `Should Throw`, `Should BeNullOrEmpty` (без дефиса).
- Все файлы `.ps1`, `.psm1` строго ASCII. Кириллицу в тестах собирать из кодов: `-join [char[]](0x444,0x438,0x43A,0x441)` (это «фикс»).
- JSON читать и писать только в UTF-8 без BOM через `[IO.File]::ReadAllText` / `WriteAllText` с `New-Object Text.UTF8Encoding($false)`.
- Все времена: целое число миллисекунд Unix (`[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()`), тип `[long]`.
- Значения из спецификации: интервал наблюдателя 10 с; окно восстановления 90000 мс; задержка после входа 20 с; срок хранения записи 86400000 мс.
- Папка данных: `$env:CC_RESTORE_HOME`, если задана, иначе `$env:LOCALAPPDATA\cc-restore`. Файлы: `state.json`, `pending.json`, `cc-restore.log`.
- Белый список флагов: без значения `--dangerously-skip-permissions`, `--chrome`; с одним значением `--permission-mode`, `--model`; со списком значений `--add-dir`.
- Источник списка сессий только `claude agents --json`. В `%USERPROFILE%\.claude` утилита ничего не пишет; читает там только наличие файлов `projects\*\<sessionId>.jsonl`.
- **Исполнителю запрещено:** выходить из учётной записи, перезагружать машину, закрывать окна терминала, останавливать процессы `claude.exe`. На машине открыты рабочие сессии пользователя. Все ручные проверки идут с `$env:CC_RESTORE_HOME`, указывающим на временную папку.
- Коммиты после каждой задачи, в репозитории `D:\Projects\cc-restore`.

## Review Focus

1. Имя сессии на кириллице проходит путь «вывод `claude` → `state.json` → журнал» без искажений. Тесты: задача 1 (разбор), задача 3 (запись и чтение).
2. Сессия была запущена с запросом в аргументах (`claude "сделай X"`) или с `--resume`: при восстановлении запрос не отправляется повторно. Тесты: задача 2.
3. Один и тот же `sessionId` виден под двумя процессами в пределах окна (закрыл и тут же открыл в другой вкладке перед перезагрузкой): открывается одна вкладка. Тест: задача 4.
4. Папка с пробелами, корень диска (`D:\`) или точка с запятой в пути: аргументы `wt` остаются корректными. Тесты: задача 5.
5. `claude agents --json` упал или вернул мусор (обновление Claude Code, момент выключения): файл состояния и `lastTick` не меняются. Пустой массив при этом законен: `lastTick` сдвигается, записи остаются. Тесты: задача 3.

## Файлы

| Файл | Ответственность |
|---|---|
| `CcRestore.psm1` | вся логика: разбор, фильтр флагов, состояние, отбор, сборка команды `wt`, тонкие функции ввода-вывода |
| `cc-restore.ps1` | разбор режима, цикл наблюдателя, запуск `wt`, задача планировщика |
| `tests/CcRestore.Tests.ps1` | тесты Pester на функции модуля |
| `README.md` | установка, режимы, где лежат данные, как удалить |

Запуск тестов везде одинаковый:
`powershell -NoProfile -Command "Invoke-Pester -Path tests -EnableExit"`

---

### Task 1: Каркас и разбор списка сессий

**Files:**
- Create: `CcRestore.psm1`, `tests/CcRestore.Tests.ps1`, `.gitignore`

**Interfaces:**
- Produces: `ConvertFrom-AgentsJson -Json <string>` → `[object[]]`; элемент: `pid [int]`, `startedAt [long]`, `sessionId`, `cwd`, `name`, `status`.

- [ ] **Step 1: `git init` в `D:\Projects\cc-restore`, `.gitignore` с одной строкой `*.log`.**

- [ ] **Step 2: Написать падающие тесты**

```powershell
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
```

- [ ] **Step 3: Запустить тесты, убедиться, что падают** (функция не определена).

- [ ] **Step 4: Реализовать `ConvertFrom-AgentsJson` в `CcRestore.psm1`.** Проверку «это массив» делать по первому непробельному символу строки (`[`): `ConvertFrom-Json` в 5.1 разворачивает одноэлементный массив, по результату этого не понять.

- [ ] **Step 5: Тесты проходят.**

- [ ] **Step 6: Commit** — `git add -A; git commit -m "Parse claude agents --json output"` (в коммит попадают и спецификация с планом).

---

### Task 2: Фильтр флагов запуска

**Files:**
- Modify: `CcRestore.psm1`, `tests/CcRestore.Tests.ps1`

**Interfaces:**
- Produces: `Get-SafeFlags -CommandLine <string>` → `[string[]]`, плоский список токенов в исходном порядке.

- [ ] **Step 1: Падающие тесты**

```powershell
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
```

- [ ] **Step 2: Тесты падают.**

- [ ] **Step 3: Реализовать `Get-SafeFlags`.** Токены резать регулярным выражением `"[^"]*"|\S+`, первый токен (путь к программе) отбросить. Токен считается флагом только если он был без кавычек и точно равен имени из белого списка либо начинается с `<имя>=`. Значения `--add-dir` — все следующие токены до первого, начинающегося с `-`.

- [ ] **Step 4: Тесты проходят.**

- [ ] **Step 5: Commit** — `"Filter launch flags through a whitelist"`.

---

### Task 3: Состояние и один шаг наблюдателя

**Files:**
- Modify: `CcRestore.psm1`, `tests/CcRestore.Tests.ps1`

**Interfaces:**
- Consumes: элементы из `ConvertFrom-AgentsJson`.
- Produces:
  - Состояние: `{ lastTick [long]; sessions [object[]] }`; запись: `key` (`"<pid>:<startedAt>"`), `pid`, `startedAt`, `sessionId`, `cwd`, `name`, `status`, `flags [string[]]`, `lastSeen [long]`.
  - `Update-State -State <object|$null> -Live <object[]> -NowMs <long> -GetFlags <scriptblock>` → состояние. `GetFlags` получает pid, возвращает `[string[]]`.
  - `Read-State -Path <string>` → состояние; `$null`, если файла нет; исключение, если файл повреждён.
  - `Write-State -Path <string> -State <object>`.
  - `Invoke-WatchTick -StatePath <string> -GetLive <scriptblock> -GetFlags <scriptblock> -NowMs <long>` → `[bool]`.

- [ ] **Step 1: Падающие тесты**

```powershell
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
```

- [ ] **Step 2: Тесты падают.**

- [ ] **Step 3: Реализовать четыре функции.** `Write-State`: `ConvertTo-Json -InputObject $State -Depth 6`, запись во временный файл рядом и замена через `Move-Item -Force`. `sessions` и `flags` перед сериализацией и после чтения всегда оборачивать в `@()`, иначе 5.1 превратит один элемент в скаляр, а пустой массив в `$null`. `Invoke-WatchTick` создаёт папку файла состояния, если её нет.

- [ ] **Step 4: Тесты проходят.**

- [ ] **Step 5: Commit** — `"State file and a single watcher tick"`.

---

### Task 4: Отбор сессий и план восстановления

**Files:**
- Modify: `CcRestore.psm1`, `tests/CcRestore.Tests.ps1`

**Interfaces:**
- Consumes: состояние из задачи 3.
- Produces:
  - `Select-RestoreSet -State <object|$null> -LiveSessionIds <string[]> [-WindowMs <long> = 90000]` → записи по возрастанию `startedAt`.
  - `New-RestorePlan -Entries <object[]> -TestCwd <scriptblock> -TestTranscript <scriptblock>` → `[object[]]` из `{ action; reason; entry }`; `action`: `resume`, `fresh`, `skip`; `reason` заполнен только для `skip` и равен `cwd-missing`. `TestCwd` получает путь, `TestTranscript` получает `sessionId`.

- [ ] **Step 1: Падающие тесты**

```powershell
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
```

- [ ] **Step 2: Тесты падают.**

- [ ] **Step 3: Реализовать обе функции.** При одинаковом `sessionId` остаётся запись с наибольшим `lastSeen`.

- [ ] **Step 4: Тесты проходят.**

- [ ] **Step 5: Commit** — `"Select the restore set and plan per-session actions"`.

---

### Task 5: Сборка аргументов Windows Terminal

**Files:**
- Modify: `CcRestore.psm1`, `tests/CcRestore.Tests.ps1`

**Interfaces:**
- Consumes: план из задачи 4.
- Produces: `Build-WtArguments -Plan <object[]>` → `[string]` аргументов для `wt.exe`; `$null`, если в плане нет ни одного `resume` или `fresh`.

Формат результата: `-w new ` и далее по одному блоку на вкладку через ` ; `:
`new-tab -d "<cwd>" powershell.exe -NoExit -EncodedCommand <base64 от UTF-16LE>`.
Внутри закодировано `claude --resume '<id>' '<флаг>' ...` для `resume` и `claude '<флаг>' ...` для `fresh`.

- [ ] **Step 1: Падающие тесты**

```powershell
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
```

- [ ] **Step 2: Тесты падают.**

- [ ] **Step 3: Реализовать `Build-WtArguments`.**

- [ ] **Step 4: Тесты проходят.**

- [ ] **Step 5: Commit** — `"Build the Windows Terminal command line"`.

---

### Task 6: Скрипт: режимы `watch`, `restore`, `list`, `logon`

**Files:**
- Create: `cc-restore.ps1`
- Modify: `CcRestore.psm1`

**Interfaces:**
- Consumes: все функции задач 1–5.
- Produces:
  - В модуле (ввод-вывод, без юнит-тестов): `Get-DataDir` → путь; `Get-LiveSessions` → `[object[]]`; `Get-ProcessCommandLine -ProcessId <int>` → `[string]`; `Test-Transcript -SessionId <string>` → `[bool]`; `Write-Log -Message <string>`.
  - Скрипт: `cc-restore.ps1 <logon|watch|restore|list|install|uninstall> [-DryRun]`.

- [ ] **Step 1: Функции ввода-вывода в модуле.**
  - `Get-LiveSessions`: перед вызовом `[Console]::OutputEncoding = [Text.Encoding]::UTF8`; выполнить `claude agents --json`, при ненулевом коде возврата бросить исключение, иначе вернуть `ConvertFrom-AgentsJson`.
  - `Get-ProcessCommandLine`: `Get-CimInstance Win32_Process -Filter "ProcessId=$ProcessId"`, поле `CommandLine`.
  - `Test-Transcript`: есть ли файл `projects\*\<SessionId>.jsonl` под `$env:CLAUDE_CONFIG_DIR`, а если переменная не задана, под `$env:USERPROFILE\.claude`.
  - `Write-Log`: строка `yyyy-MM-dd HH:mm:ss <сообщение>` в `cc-restore.log`, UTF-8; при размере больше 1 МБ переименовать в `cc-restore.log.1`.

- [ ] **Step 2: Режим `watch`.** Именованный мьютекс `Local\cc-restore-watch`; если занят, записать в журнал и выйти с кодом 0. Цикл: `Invoke-WatchTick` с `Get-LiveSessions` и `{ param($p) Get-SafeFlags -CommandLine (Get-ProcessCommandLine -ProcessId $p) }`, при `$false` запись в журнал, затем `Start-Sleep 10`.

- [ ] **Step 3: Режим `restore [-DryRun]`.** Читает `pending.json` (тот же формат, что у состояния, в `sessions` уже отобранный набор). Убирает записи, чей `sessionId` есть в `Get-LiveSessions`. Строит `New-RestorePlan` (`Test-Path` и `Test-Transcript`) и `Build-WtArguments`. С `-DryRun` печатает таблицу «действие, папка, имя, статус на момент выключения» и строку аргументов. Без него запускает `Start-Process wt.exe -ArgumentList <строка>` и пишет в журнал каждую сессию: открыта, пропущена с причиной, была `busy`. Нет `pending.json` или нечего открывать: сообщение и код 0.

- [ ] **Step 4: Режим `logon`.** `Start-Sleep 20`; `Read-State`; `Select-RestoreSet` с `-LiveSessionIds` из `Get-LiveSessions` (при ошибке списка считать его пустым); записать результат в `pending.json` через `Write-State`; выполнить то же, что `restore`; перейти в `watch`. Повреждённый `state.json`: запись в журнал, пустой набор, продолжить в `watch`.

- [ ] **Step 5: Режим `list`.** Печатает живые сессии из `Get-LiveSessions` и набор из `pending.json` с действием для каждой записи.

- [ ] **Step 6: Юнит-тесты по-прежнему проходят.**

- [ ] **Step 7: Ручная проверка, не затрагивающая сессии пользователя.**

```powershell
$env:CC_RESTORE_HOME = Join-Path $env:TEMP 'cc-restore-check'
$p = Start-Process powershell -ArgumentList '-NoProfile','-File','.\cc-restore.ps1','watch' -PassThru -WindowStyle Hidden
Start-Sleep 25; Stop-Process -Id $p.Id
claude agents --json                       # reference list
Get-Content "$env:CC_RESTORE_HOME\state.json" -Encoding UTF8
Copy-Item "$env:CC_RESTORE_HOME\state.json" "$env:CC_RESTORE_HOME\pending.json"
.\cc-restore.ps1 restore -DryRun
```

Ожидается: в `state.json` те же `sessionId`, что в эталонном списке; кириллические имена читаются; у сессий, запущенных без флагов, `flags` пустой; `restore -DryRun` сообщает, что открывать нечего, потому что все сессии уже запущены. Затем в `pending.json` заменить один `sessionId` на id любой завершённой сессии (имя файла из `%USERPROFILE%\.claude\projects\*\*.jsonl`, которого нет в эталонном списке) и снова выполнить `restore -DryRun`: в выводе одна вкладка с действием `resume` и строка аргументов `wt`. Без `-DryRun` на этом шаге не запускать.

- [ ] **Step 8: Commit** — `"Entry script: watch, restore, list, logon"`.

---

### Task 7: Установка, документация и проверка пользователем

**Files:**
- Modify: `cc-restore.ps1`
- Create: `README.md`

**Interfaces:**
- Consumes: режим `logon` из задачи 6.

- [ ] **Step 1: Режим `install`.** `Register-ScheduledTask` с именем `cc-restore`:
  - действие: `conhost.exe`, аргументы `--headless powershell.exe -NoProfile -ExecutionPolicy Bypass -File "<полный путь к cc-restore.ps1>" logon`;
  - триггер: при входе текущего пользователя;
  - участник: текущий пользователь, тип входа `Interactive`, обычные права;
  - настройки: `-ExecutionTimeLimit ([TimeSpan]::Zero)`, `-AllowStartIfOnBatteries`, `-DontStopIfGoingOnBatteries`, `-MultipleInstances IgnoreNew`.

  Если регистрация отказала из-за прав, создать ярлык `cc-restore.lnk` с той же командой в `[Environment]::GetFolderPath('Startup')` и сообщить, какой способ использован. Уже существующая задача перезаписывается. После регистрации запустить наблюдатель сразу (`Start-ScheduledTask`, либо та же команда с режимом `watch` для варианта с ярлыком).

- [ ] **Step 2: Режим `uninstall`.** Остановить и удалить задачу `cc-restore`, удалить ярлык, если он есть. Папку данных не трогать, напечатать её путь.

- [ ] **Step 3: `README.md`.** Что делает утилита; установка и удаление; таблица режимов; где лежат состояние и журнал; ограничения из раздела «Не цели» спецификации; что прерванная на середине работы сессия возвращается в ожидании.

- [ ] **Step 4: Проверка `install` в тестовой папке.** С `$env:CC_RESTORE_HOME` из задачи 6 выполнить `install`, убедиться через `Get-ScheduledTask cc-restore`, что тип входа интерактивный и предел времени отключён, затем `uninstall` и убедиться, что задачи нет.

- [ ] **Step 5: Commit** — `"Install as a logon task; README"`.

- [ ] **Step 6: Передать пользователю.** Исполнитель останавливается и просит пользователя самому выполнить:
  1. `.\cc-restore.ps1 install` без `CC_RESTORE_HOME`;
  2. через минуту `.\cc-restore.ps1 list` показывает все открытые сессии;
  3. выйти из учётной записи и войти снова (или перезагрузиться) в удобный момент;
  4. примерно через 20 секунд после входа открывается окно терминала с вкладками всех сессий, имена и история на месте; ранее закрытые сессии не вернулись;
  5. в `%LOCALAPPDATA%\cc-restore\cc-restore.log` перечислено, что открыто и что пропущено.
