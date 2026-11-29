$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path $PSScriptRoot -Parent
$watchdogScript = Join-Path $repoRoot 'scripts\watchdog\agy-watchdog.ps1'
$workerScript   = Join-Path $repoRoot 'scripts\compact\auto-compact-worker.ps1'
$requestScript  = Join-Path $repoRoot 'scripts\compact\request-compact.ps1'

$testDir = Join-Path ([System.IO.Path]::GetTempPath()) ('agy_multitab_test_' + $PID + '_' + (Get-Random -Minimum 1000 -Maximum 9999))
New-Item -ItemType Directory -Path $testDir -Force | Out-Null

$pass = 0
$fail = 0
$spawnedPids = @()

function Assert-True([bool]$cond, [string]$msg) {
    if ($cond) { $script:pass++; Write-Output ('[PASS] ' + $msg) }
    else       { $script:fail++; Write-Output ('[FAIL] ' + $msg) }
}

$tabHelper = Join-Path $testDir 'tab_helper.ps1'
@'
param([string]$PidFile)
$c = Start-Process -FilePath 'cmd.exe' -ArgumentList '/k' -WindowStyle Hidden -PassThru
Set-Content -Path $PidFile -Value $c.Id -Encoding UTF8
Wait-Process -Id $c.Id -ErrorAction SilentlyContinue
'@ | Set-Content -Path $tabHelper -Encoding UTF8

function Start-TabPair([string]$markerFile) {
    # Simulates a terminal tab shell (powershell.exe) whose direct child is the interactive target console (cmd.exe)
    $childPidFile = $markerFile + '.pid'
    $parent = Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $tabHelper, '-PidFile', $childPidFile) -WindowStyle Hidden -PassThru
    $script:spawnedPids += $parent.Id
    $childPid = 0
    for ($i = 0; $i -lt 50; $i++) {
        if (Test-Path $childPidFile) {
            $raw = (Get-Content -Path $childPidFile -Raw -ErrorAction SilentlyContinue).Trim()
            if ($raw -match '^\d+$') { $childPid = [int]$raw; break }
        }
        Start-Sleep -Milliseconds 150
    }
    if ($childPid -gt 0) { $script:spawnedPids += $childPid }
    return @{ Parent = $parent; ChildPid = $childPid }
}

try {
    $logsDir = Join-Path $testDir 'cli_logs'
    $regDir  = Join-Path $testDir 'watchdogs'
    $reqDir  = Join-Path $testDir 'compact_requests'
    $eofDir  = Join-Path $testDir 'eof_signals'
    foreach ($d in @($logsDir, $regDir, $reqDir, $eofDir)) {
        New-Item -ItemType Directory -Path $d -Force | Out-Null
    }

    $convA = '11111111-1111-4111-8111-111111111111'
    $convB = '22222222-2222-4222-8222-222222222222'
    $logA  = Join-Path $logsDir 'cli-20990101_000001.log'
    $logB  = Join-Path $logsDir 'cli-20990101_000002.log'
    Set-Content -Path $logA -Value ('I0101 00:00:01 common.go:496] Resuming conversation ' + $convA) -Encoding UTF8
    Set-Content -Path $logB -Value ('I0101 00:00:02 common.go:496] Resuming conversation ' + $convB) -Encoding UTF8

    $legacyReq = Join-Path $testDir 'compact_request.json'
    $stateFile = Join-Path $testDir 'auto_compact_state.json'
    $cmpLog    = Join-Path $testDir 'auto_compact.log'
    $wdLogA    = Join-Path $testDir 'wd_a.log'
    $wdLogB    = Join-Path $testDir 'wd_b.log'
    $pidFile   = Join-Path $testDir 'watchdog.pid'

    Write-Output '=== TEST 1: Two concurrent tabs, real CONIN$ routing to OLDER tab while NEWER tab stays untouched ==='
    $markerA = Join-Path $testDir 'tabA_injected.txt'
    $markerB = Join-Path $testDir 'tabB_injected.txt'
    $tabA = Start-TabPair $markerA
    Start-Sleep -Milliseconds 900
    $tabB = Start-TabPair $markerB
    Assert-True ($tabA.ChildPid -gt 0 -and $tabB.ChildPid -gt 0 -and $tabA.ChildPid -ne $tabB.ChildPid) ('spawned two distinct tab console trees (TabA=' + $tabA.ChildPid + ' TabB=' + $tabB.ChildPid + ')')

    $commonArgs = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $watchdogScript,
        '-LogDir', $logsDir, '-RegistryDir', $regDir, '-CompactRequestDir', $reqDir,
        '-CompactRequestFile', $legacyReq, '-EofSignalDir', $eofDir,
        '-CompactStateFile', $stateFile, '-CompactOutLog', $cmpLog, '-PidFile', $pidFile,
        '-CompactCooldownSeconds', '120', '-TargetProcessName', 'cmd'
    )
    $wdA = Start-Process -FilePath 'powershell.exe' -ArgumentList ($commonArgs + @('-ParentPid', $tabA.Parent.Id, '-WatchedLogPath', $logA, '-OutLog', $wdLogA)) -WindowStyle Hidden -PassThru
    $wdB = Start-Process -FilePath 'powershell.exe' -ArgumentList ($commonArgs + @('-ParentPid', $tabB.Parent.Id, '-WatchedLogPath', $logB, '-OutLog', $wdLogB)) -WindowStyle Hidden -PassThru
    $spawnedPids += @($wdA.Id, $wdB.Id)

    # Wait until both watchdogs register their own wd_<pid>.json with auto-discovered child PID and conv_id
    $regAFile = Join-Path $regDir ('wd_' + $wdA.Id + '.json')
    $regBFile = Join-Path $regDir ('wd_' + $wdB.Id + '.json')
    $regA = $null; $regB = $null
    for ($i = 0; $i -lt 30; $i++) {
        if ((Test-Path $regAFile) -and (Test-Path $regBFile)) {
            try {
                $regA = Get-Content $regAFile -Raw | ConvertFrom-Json
                $regB = Get-Content $regBFile -Raw | ConvertFrom-Json
                if ($tabA.ChildPid -gt 0 -and $tabB.ChildPid -gt 0 -and $regA.agy_pid -eq $tabA.ChildPid -and $regB.agy_pid -eq $tabB.ChildPid) { break }
            } catch {}
        }
        Start-Sleep -Milliseconds 250
    }
    Assert-True ($regA -and $tabA.ChildPid -gt 0 -and $regA.agy_pid -eq $tabA.ChildPid -and $regA.conversation_id -eq $convA) ('WD-A auto-discovered TabA child pid=' + $tabA.ChildPid + ' and convA')
    Assert-True ($regB -and $tabB.ChildPid -gt 0 -and $regB.agy_pid -eq $tabB.ChildPid -and $regB.conversation_id -eq $convB) ('WD-B auto-discovered TabB child pid=' + $tabB.ChildPid + ' and convB')

    # T1a: Non-ready pending request for convA MUST NOT be dispatched when TabB emits Stream completed
    $pendingA = Join-Path $reqDir ($convA + '.json')
    @{
        request_id = 'pend-alpha-001'; conversation_id = $convA; command = 'echo SHOULD_NOT_FIRE';
        delay_seconds = 0; enter_count = 1; created_at = [DateTimeOffset]::UtcNow.ToString('o')
    } | ConvertTo-Json | Set-Content -Path $pendingA -Encoding UTF8
    Add-Content -Path $logB -Value ('I0101 00:00:05 conversation_manager.go:1494] Stream completed for ' + $convB + ', clearing ResponsePending') -Encoding UTF8
    Start-Sleep -Seconds 2
    Assert-True (Test-Path $pendingA) 'T1a: TabB Stream completed did NOT touch TabA pending request'
    Remove-Item -Path $pendingA -Force -ErrorAction SilentlyContinue

    # T1b: Legacy compact_request.json for convA (NO target_pid!) MUST inject into OLDER TabA, NOT NEWER TabB
    @{
        request_id = 'legacy-alpha-001'; conversation_id = $convA;
        command = ('echo TAB_A_OK > "' + $markerA + '" && exit');
        delay_seconds = 0; enter_count = 1; dispatch_ready = $true;
        created_at = [DateTimeOffset]::UtcNow.ToString('o'); stopped_at = [DateTimeOffset]::UtcNow.ToString('o')
    } | ConvertTo-Json | Set-Content -Path $legacyReq -Encoding UTF8
    for ($i = 0; $i -lt 30; $i++) {
        if ((Test-Path $markerA) -and (-not (Get-Process -Id $tabA.ChildPid -ErrorAction SilentlyContinue))) { break }
        Start-Sleep -Milliseconds 300
    }
    $tabBStillAlive = [bool](Get-Process -Id $tabB.ChildPid -ErrorAction SilentlyContinue)
    $markerAOk = (Test-Path $markerA) -and ((Get-Content $markerA -Raw) -match 'TAB_A_OK')
    $wdBText = if (Test-Path $wdLogB) { Get-Content $wdLogB -Raw } else { '' }
    Assert-True ($markerAOk -and (-not (Get-Process -Id $tabA.ChildPid -ErrorAction SilentlyContinue))) 'T1b: legacy request for convA injected into OLDER TabA and exited TabA cleanly'
    Assert-True ($tabBStillAlive -and (-not (Test-Path $markerB)) -and ($wdBText -notmatch 'legacy-alpha-001')) 'T1b: NEWER TabB stayed alive, untouched, and WD-B ignored convA request'

    # T1c: Immediately dispatch per-conv request for convB (within convA 120s cooldown!) -> must succeed for TabB
    $reqB = Join-Path $reqDir ($convB + '.json')
    @{
        request_id = 'perconv-beta-001'; conversation_id = $convB;
        command = ('echo TAB_B_OK > "' + $markerB + '" && exit');
        delay_seconds = 0; enter_count = 1; dispatch_ready = $true;
        created_at = [DateTimeOffset]::UtcNow.ToString('o'); stopped_at = [DateTimeOffset]::UtcNow.ToString('o')
    } | ConvertTo-Json | Set-Content -Path $reqB -Encoding UTF8
    for ($i = 0; $i -lt 30; $i++) {
        if ((Test-Path $markerB) -and (-not (Get-Process -Id $tabB.ChildPid -ErrorAction SilentlyContinue))) { break }
        Start-Sleep -Milliseconds 300
    }
    $markerBOk = (Test-Path $markerB) -and ((Get-Content $markerB -Raw) -match 'TAB_B_OK')
    Assert-True ($markerBOk -and (-not (Get-Process -Id $tabB.ChildPid -ErrorAction SilentlyContinue))) 'T1c: convB NOT blocked by convA cooldown and injected cleanly into TabB'

    Write-Output '=== TEST 2: Worker fail-closed ambiguity guard across 2 unmapped processes ==='
    $c1 = Start-Process -FilePath 'cmd.exe' -ArgumentList '/k' -WindowStyle Hidden -PassThru
    $c2 = Start-Process -FilePath 'cmd.exe' -ArgumentList '/k' -WindowStyle Hidden -PassThru
    $spawnedPids += @($c1.Id, $c2.Id)
    Start-Sleep -Milliseconds 500
    $ambReq = Join-Path $testDir 'ambiguous.json'
    $ambLog = Join-Path $testDir 'ambiguous_worker.log'
    @{
        request_id = 'amb-001'; conversation_id = '33333333-3333-4333-8333-333333333333';
        command = '/compact'; delay_seconds = 0; enter_count = 1; created_at = [DateTimeOffset]::UtcNow.ToString('o')
    } | ConvertTo-Json | Set-Content -Path $ambReq -Encoding UTF8
    $wp = Start-Process -FilePath 'powershell.exe' -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $workerScript,
        '-RequestFile', $ambReq, '-OutLog', $ambLog, '-StateFile', (Join-Path $testDir 'amb_state.json'),
        '-RegistryDir', (Join-Path $testDir 'empty_reg'), '-TargetProcessName', 'cmd', '-AlreadyIdle', '-DryRun'
    ) -WindowStyle Hidden -Wait -PassThru
    $ambText = if (Test-Path $ambLog) { Get-Content $ambLog -Raw } else { '' }
    Assert-True ($wp.ExitCode -ne 0 -and ($ambText -match 'reason=ambiguous_target_process')) 'T2: worker refused blind guess and aborted with reason=ambiguous_target_process'

    Write-Output '=== TEST 3: Claim-aware log binding avoids stealing another live watchdog log ==='
    $logsDir3 = Join-Path $testDir 'cli_logs_3'
    $regDir3  = Join-Path $testDir 'watchdogs_3'
    New-Item -ItemType Directory -Path $logsDir3, $regDir3 -Force | Out-Null
    $claimedLog   = Join-Path $logsDir3 'cli-20990101_000010.log'
    $unclaimedLog = Join-Path $logsDir3 'cli-20990101_000009.log'
    Set-Content -Path $unclaimedLog -Value 'I0101 00:00:09 start' -Encoding UTF8
    Start-Sleep -Milliseconds 100
    Set-Content -Path $claimedLog -Value 'I0101 00:00:10 start' -Encoding UTF8
    # Simulate another live watchdog claiming the newer log
    @{ pid = $PID; watched_log = $claimedLog; heartbeat_at = [DateTimeOffset]::UtcNow.ToString('o') } |
        ConvertTo-Json | Set-Content -Path (Join-Path $regDir3 ('wd_' + $PID + '.json')) -Encoding UTF8
    $wdLog3 = Join-Path $testDir 'wd3.log'
    $wd3 = Start-Process -FilePath 'powershell.exe' -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $watchdogScript,
        '-LogDir', $logsDir3, '-RegistryDir', $regDir3, '-OutLog', $wdLog3,
        '-PidFile', (Join-Path $testDir 'wd3.pid'), '-DryRun'
    ) -WindowStyle Hidden -PassThru
    $spawnedPids += $wd3.Id
    Start-Sleep -Seconds 2
    $wd3Text = if (Test-Path $wdLog3) { Get-Content $wdLog3 -Raw } else { '' }
    Assert-True ($wd3Text -match [regex]::Escape($unclaimedLog)) 'T3: new watchdog skipped already-claimed log and bound to unclaimed log'

    Write-Output '=== TEST 4: request-compact.ps1 per-conversation file & registry target_pid resolution ==='
    $reqDir4 = Join-Path $testDir 'req_4'
    $regDir4 = Join-Path $testDir 'reg_4'
    New-Item -ItemType Directory -Path $reqDir4, $regDir4 -Force | Out-Null
    $conv4A = '44444444-4444-4444-8444-444444444441'
    $conv4B = '44444444-4444-4444-8444-444444444442'
    $log4A  = Join-Path $logsDir3 'cli-20990101_000011.log'
    Set-Content -Path $log4A -Value 'I0101 00:00:11 start conv4A' -Encoding UTF8
    @{ pid = $PID; agy_pid = $c1.Id; conversation_id = $conv4A; watched_log = $log4A; heartbeat_at = [DateTimeOffset]::UtcNow.ToString('o') } |
        ConvertTo-Json | Set-Content -Path (Join-Path $regDir4 ('wd_' + $PID + '.json')) -Encoding UTF8
    @{ pid = 999998; agy_pid = $c2.Id; conversation_id = $conv4B; watched_log = $claimedLog; heartbeat_at = [DateTimeOffset]::UtcNow.ToString('o') } |
        ConvertTo-Json | Set-Content -Path (Join-Path $regDir4 'wd_999998.json') -Encoding UTF8
    $rcOut = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $requestScript `
        -ConversationId $conv4A -RequestDir $reqDir4 -RegistryDir $regDir4 `
        -LogDir $logsDir3 -Mode queue -DelaySeconds 0 2>&1
    $perConv4File = Join-Path $reqDir4 ($conv4A + '.json')
    $req4Obj = if (Test-Path $perConv4File) { Get-Content $perConv4File -Raw | ConvertFrom-Json } else { $null }
    Assert-True ($req4Obj -and [int]$req4Obj.target_pid -eq $c1.Id -and $req4Obj.log_file -eq $log4A) ('T4: request-compact wrote per-conv file with owning target_pid=' + $c1.Id + ' & log_file=log4A')

    Write-Output '=== TEST 5: Watchdog ignores monitor/user/info prose noise but still catches real terminal failures ==='
    $logsDir5 = Join-Path $testDir 'cli_logs_5'
    $regDir5  = Join-Path $testDir 'watchdogs_5'
    New-Item -ItemType Directory -Path $logsDir5, $regDir5 -Force | Out-Null
    $conv5 = '55555555-5555-4555-8555-555555555555'
    $log5  = Join-Path $logsDir5 'cli-20990101_000050.log'
    $wdLog5 = Join-Path $testDir 'wd5.log'
    Set-Content -Path $log5 -Value ('I0101 00:00:50 common.go:496] Resuming conversation ' + $conv5) -Encoding UTF8
    $wd5 = Start-Process -FilePath 'powershell.exe' -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $watchdogScript,
        '-LogDir', $logsDir5, '-WatchedLogPath', $log5, '-RegistryDir', $regDir5,
        '-OutLog', $wdLog5, '-PidFile', (Join-Path $testDir 'wd5.pid'),
        '-TargetProcessId', $c1.Id, '-TargetProcessName', 'cmd', '-CooldownSeconds', '1', '-DryRun'
    ) -WindowStyle Hidden -PassThru
    $spawnedPids += $wd5.Id
    Start-Sleep -Milliseconds 1200

    # Feed noisy non-failure lines that previously caused false-positive terminal failure triggers
    @(
        'I1129 21:02:24.929759 41934 runner.go:961] Monitor sir_flash_lite FINISHED: triggered=false, reason="The agent is editing a script to adjust parameters for cooldown, timeout, and retry limits.", duration=2.6s',
        'I1129 21:02:25.100000 1200 input_loop.go:104] HandleUserInput called with text: "why did retry limit exceeded and stream reading error unexpected EOF and TASK_DONE happen?"',
        'I1129 21:02:25.200000 1201 notes.go:42] summary mentions retry limit exceeded and giving up',
        'I1129 21:02:25.300000 1 cli_setting_manager.go:98] CLI settings initialized: Resuming conversation 99999999-9999-4999-8999-999999999999 agent executor error'
    ) | Add-Content -Path $log5 -Encoding UTF8
    Start-Sleep -Milliseconds 1500
    $wd5Before = if (Test-Path $wdLog5) { Get-Content $wdLog5 -Raw } else { '' }
    Assert-True (($wd5Before -notmatch 'terminal failure:') -and ($wd5Before -notmatch 'stream EOF detected') -and ($wd5Before -notmatch 'would send prompt') -and ($wd5Before -notmatch '99999999-9999')) 'T5a: monitor prose, user input keywords, info logs, and settings dumps caused ZERO false triggers'

    # Now emit a genuine error-level terminal failure -> must trigger cleanly
    Add-Content -Path $log5 -Value 'E1129 21:02:30.000000 1805 cascade.go:412] agent executor error: retry limit exceeded' -Encoding UTF8
    Start-Sleep -Milliseconds 1500
    $wd5After = if (Test-Path $wdLog5) { Get-Content $wdLog5 -Raw } else { '' }
    Assert-True (($wd5After -match 'terminal failure:.*agent executor error') -and ($wd5After -match ('dry-run: would send prompt to pid ' + $c1.Id))) 'T5b: genuine E-level agent executor error still triggered terminal failure recovery cleanly'

    Write-Output ('=== MULTITAB WATCHDOG TESTS SUMMARY: PASS=' + $pass + ' FAIL=' + $fail + ' ===')
    if ($fail -gt 0) { exit 1 }
}
finally {
    foreach ($p in ($spawnedPids | Select-Object -Unique)) {
        Stop-Process -Id $p -Force -ErrorAction SilentlyContinue
    }
    Start-Sleep -Milliseconds 300
    Remove-Item -Path $testDir -Recurse -Force -ErrorAction SilentlyContinue
}
