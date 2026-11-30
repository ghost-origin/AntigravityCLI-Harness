$ErrorActionPreference = 'Stop'

$repoRoot       = Split-Path $PSScriptRoot -Parent
$injectorScript = Join-Path $repoRoot 'scripts\injector\send-console-input.ps1'
$workerScript   = Join-Path $repoRoot 'scripts\compact\auto-compact-worker.ps1'

$testDir = Join-Path ([System.IO.Path]::GetTempPath()) ('agy_altm_test_' + $PID + '_' + (Get-Random -Minimum 1000 -Maximum 9999))
New-Item -ItemType Directory -Path $testDir -Force | Out-Null

$pass = 0
$fail = 0
$spawnedPids = @()

function Assert-True([bool]$cond, [string]$msg) {
    if ($cond) { $script:pass++; Write-Output ('[PASS] ' + $msg) }
    else       { $script:fail++; Write-Output ('[FAIL] ' + $msg) }
}

$mockCliScript = Join-Path $testDir 'mock_cli.ps1'
@'
param(
    [string]$Mode,
    [string]$ConvId,
    [string]$TranscriptPath,
    [string]$CliLogPath,
    [string]$EventsLogPath,
    [string]$PidFile
)
Set-Content -Path $PidFile -Value $PID -Encoding UTF8
Add-Type @"
using System;
using System.IO;
using System.Text;
using System.Runtime.InteropServices;

public class MockCliConsole {
    [DllImport("kernel32.dll", SetLastError=true)] public static extern IntPtr GetStdHandle(int n);
    [DllImport("kernel32.dll", SetLastError=true)] public static extern bool SetConsoleMode(IntPtr h, uint m);
    [DllImport("kernel32.dll", SetLastError=true, CharSet=CharSet.Unicode)]
    public static extern bool ReadConsoleInputW(IntPtr h, [Out] INPUT_RECORD[] buf, uint len, out uint read);
    [DllImport("kernel32.dll", SetLastError=true)]
    public static extern bool ReadFile(IntPtr h, byte[] buf, uint len, out uint read, IntPtr ov);

    [StructLayout(LayoutKind.Explicit, CharSet=CharSet.Unicode)]
    public struct INPUT_RECORD { [FieldOffset(0)] public ushort EventType; [FieldOffset(4)] public KEY_EVENT_RECORD KeyEvent; }
    [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)]
    public struct KEY_EVENT_RECORD {
        public int bKeyDown; public ushort wRepeatCount; public ushort wVirtualKeyCode;
        public ushort wVirtualScanCode; public char UnicodeChar; public uint dwControlKeyState;
    }

    public static string RunAltMProbe() {
        IntPtr h = GetStdHandle(-10);
        StringBuilder sb = new StringBuilder();
        INPUT_RECORD[] buf = new INPUT_RECORD[16];
        int got = 0;
        while (got < 4) {
            uint n = 0;
            if (!ReadConsoleInputW(h, buf, 16, out n)) break;
            for (int i = 0; i < n; i++) {
                if (buf[i].EventType == 1) {
                    var k = buf[i].KeyEvent;
                    sb.AppendLine(string.Format("KEY down={0} vk=0x{1:X2} ch=0x{2:X4} ctrl=0x{3:X4}",
                        k.bKeyDown, k.wVirtualKeyCode, (int)k.UnicodeChar, k.dwControlKeyState));
                    got++;
                }
            }
        }
        SetConsoleMode(h, 0x0200);
        byte[] b = new byte[16];
        uint bn = 0;
        bool rok = ReadFile(h, b, 16, out bn, IntPtr.Zero);
        sb.Append("VT ok=" + rok + " len=" + bn + " bytes=");
        for (int i = 0; i < bn; i++) sb.Append(string.Format("0x{0:X2} ", b[i]));
        sb.AppendLine();
        return sb.ToString();
    }

    static void AppendLine(string path, string line) {
        if (string.IsNullOrEmpty(path)) return;
        using (var fs = new FileStream(path, FileMode.Append, FileAccess.Write, FileShare.ReadWrite))
        using (var sw = new StreamWriter(fs, new UTF8Encoding(false))) {
            sw.WriteLine(line);
        }
    }

    public static void RunMockLoop(string mode, string convId, string transcriptPath, string cliLogPath, string eventsLogPath) {
        IntPtr h = GetStdHandle(-10);
        INPUT_RECORD[] buf = new INPUT_RECORD[32];
        StringBuilder curLine = new StringBuilder();
        string queuedMsg = null;
        bool overlayOpen = (mode == "usage_overlay");
        DateTime deadline = DateTime.UtcNow.AddSeconds(25);

        while (DateTime.UtcNow < deadline) {
            uint n = 0;
            if (!ReadConsoleInputW(h, buf, 32, out n)) break;
            for (int i = 0; i < n; i++) {
                if (buf[i].EventType != 1) continue;
                var k = buf[i].KeyEvent;
                if (k.bKeyDown == 0) continue;

                if (k.wVirtualKeyCode == 0x1B || k.UnicodeChar == '\x1b') {
                    AppendLine(eventsLogPath, "ESC");
                    if (overlayOpen) {
                        overlayOpen = false;
                        curLine.Clear();
                        AppendLine(eventsLogPath, "OVERLAY_DISMISSED_ESC");
                    }
                    continue;
                }
                if (overlayOpen) {
                    continue;
                }

                bool altPressed = (k.dwControlKeyState & 0x0003) != 0;
                if (altPressed && (k.wVirtualKeyCode == 0x4D || char.ToLowerInvariant(k.UnicodeChar) == 'm')) {
                    AppendLine(eventsLogPath, "ALT_M");
                    if (queuedMsg != null) {
                        AppendLine(cliLogPath, "I0101 00:00:05 conversation_manager.go:1080] Forwarding user message to conversation " + convId + " (items=1, media=0)");
                        AppendLine(transcriptPath, "{\"type\":\"USER_INPUT\",\"content\":\"flushed\"}");
                        queuedMsg = null;
                    }
                    continue;
                }

                if (k.UnicodeChar == '\r' || k.wVirtualKeyCode == 0x0D) {
                    string line = curLine.ToString();
                    curLine.Clear();
                    AppendLine(eventsLogPath, "LINE:" + line);
                    if (line == "/compact") {
                        AppendLine(cliLogPath, "I0101 00:00:01 input_loop.go:104] HandleUserInput called with text: \"/compact\"");
                        AppendLine(cliLogPath, "I0101 00:00:01 conversation_manager.go:1080] Forwarding user message to conversation " + convId + " (items=2, media=0)");
                        AppendLine(transcriptPath, "{\"type\":\"CHECKPOINT\",\"content\":\"compacted\"}");
                        if (mode == "already_active") {
                            AppendLine(transcriptPath, "{\"type\":\"SYSTEM_MESSAGE\",\"content\":\"[EOF RECOVERY - STEP 2] done\"}");
                            AppendLine(transcriptPath, "{\"type\":\"PLANNER_RESPONSE\",\"content\":\"already resumed\"}");
                        }
                    }
                    else if (!string.IsNullOrEmpty(line)) {
                        AppendLine(cliLogPath, "I0101 00:00:03 input_loop.go:104] HandleUserInput called with text: \"" + line + "\"");
                        if (mode == "immediate") {
                            AppendLine(cliLogPath, "I0101 00:00:03 conversation_manager.go:1080] Forwarding user message to conversation " + convId + " (items=1, media=0)");
                            AppendLine(transcriptPath, "{\"type\":\"USER_INPUT\",\"content\":\"immediate\"}");
                        }
                        else if (mode == "queued") {
                            queuedMsg = line;
                        }
                    }
                }
                else if (k.UnicodeChar >= ' ') {
                    curLine.Append(k.UnicodeChar);
                }
            }
        }
    }
}
"@

if ($Mode -eq 'probe_altm') {
    $out = [MockCliConsole]::RunAltMProbe()
    Set-Content -Path $EventsLogPath -Value $out -Encoding UTF8
}
else {
    [MockCliConsole]::RunMockLoop($Mode, $ConvId, $TranscriptPath, $CliLogPath, $EventsLogPath)
}
'@ | Set-Content -Path $mockCliScript -Encoding UTF8

function Start-MockCli([string]$mode, [string]$convId, [string]$trPath, [string]$cliLog, [string]$evLog) {
    $pf = $evLog + '.pid'
    $al = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $mockCliScript, '-Mode', $mode, '-EventsLogPath', $evLog, '-PidFile', $pf)
    if ($convId) { $al += @('-ConvId', $convId) }
    if ($trPath) { $al += @('-TranscriptPath', $trPath) }
    if ($cliLog) { $al += @('-CliLogPath', $cliLog) }
    $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $al -WindowStyle Hidden -PassThru
    $script:spawnedPids += $p.Id
    for ($i = 0; $i -lt 40; $i++) {
        if (Test-Path $pf) { break }
        Start-Sleep -Milliseconds 150
    }
    Start-Sleep -Milliseconds 600
    return $p
}

try {
    Write-Output '=== TEST 1: send-console-input.ps1 -AltKey m delivers Win32 Alt+M and VT 0x1B 0x6D ==='
    $probeEv = Join-Path $testDir 'probe_altm.txt'
    $probeInjLog = Join-Path $testDir 'probe_inj.log'
    $p1 = Start-MockCli 'probe_altm' '' '' '' $probeEv
    $s1a = Start-Process -FilePath 'powershell.exe' -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $injectorScript,
        '-ProcessId', $p1.Id, '-EnterCount', '0', '-AltKey', 'm', '-LogFile', $probeInjLog
    ) -WindowStyle Hidden -Wait -PassThru
    Start-Sleep -Milliseconds 350
    $s1b = Start-Process -FilePath 'powershell.exe' -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $injectorScript,
        '-ProcessId', $p1.Id, '-EnterCount', '0', '-AltKey', 'm', '-LogFile', $probeInjLog
    ) -WindowStyle Hidden -Wait -PassThru
    for ($i = 0; $i -lt 25; $i++) { if (Test-Path $probeEv) { break }; Start-Sleep -Milliseconds 150 }
    $probeText = if (Test-Path $probeEv) { Get-Content $probeEv -Raw } else { '' }
    Assert-True ($s1a.ExitCode -eq 0 -and $s1b.ExitCode -eq 0) 'T1a: send-console-input.ps1 -AltKey m exited 0'
    Assert-True ($probeText -match 'KEY down=1 vk=0x4D ch=0x006D ctrl=0x0002') 'T1b: ReadConsoleInputW received VK_M + LEFT_ALT_PRESSED'
    Assert-True ($probeText -match 'VT ok=True len=2 bytes=0x1B 0x6D') 'T1c: VT input mode translated Alt+M to 0x1B 0x6D (ESC m)'

    Write-Output '=== TEST 2: Worker skips redundant EOF resume when session already resumed after CHECKPOINT ==='
    $conv2 = 'aaaaaaa1-1111-4111-8111-111111111111'
    $tr2   = Join-Path $testDir 'tr2.jsonl'
    $cli2  = Join-Path $testDir 'cli2.log'
    $ev2   = Join-Path $testDir 'ev2.log'
    $req2  = Join-Path $testDir 'req2.json'
    $wlog2 = Join-Path $testDir 'wlog2.log'
    Set-Content -Path $tr2 -Value '{"type":"USER_INPUT","content":"before"}' -Encoding UTF8
    Set-Content -Path $cli2 -Value '' -Encoding UTF8
    $p2 = Start-MockCli 'already_active' $conv2 $tr2 $cli2 $ev2
    @{
        request_id = 'eofcmp-test-active-01'; conversation_id = $conv2; transcript_path = $tr2;
        log_file = $cli2; command = '/compact';
        resume_prompt = 'EOF recovery: context has been compacted. Now break down the remaining task.';
        delay_seconds = 0; enter_count = 1; created_at = [DateTimeOffset]::UtcNow.ToString('o')
    } | ConvertTo-Json | Set-Content -Path $req2 -Encoding UTF8
    $w2 = Start-Process -FilePath 'powershell.exe' -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $workerScript,
        '-RequestFile', $req2, '-OutLog', $wlog2, '-StateFile', (Join-Path $testDir 'st2.json'),
        '-TargetProcessId', $p2.Id, '-TargetProcessName', 'powershell', '-AlreadyIdle', '-Force',
        '-ResumeWaitTimeoutSeconds', '10', '-ResumeSettleMs', '700', '-ResumeVerifyTimeoutMs', '1800'
    ) -WindowStyle Hidden -Wait -PassThru
    $w2Text  = if (Test-Path $wlog2) { Get-Content $wlog2 -Raw } else { '' }
    $ev2Text = if (Test-Path $ev2)   { Get-Content $ev2 -Raw }   else { '' }
    if ($w2Text -notmatch 'auto-resume skipped: conversation already active after CHECKPOINT') {
        Write-Output ('  [DIAG T2] exit=' + $w2.ExitCode + ' wlog=' + $w2Text.Trim() + ' | ev=' + $ev2Text.Trim() + ' | tr=' + (Get-Content $tr2 -Raw).Trim())
    }
    Assert-True ($w2.ExitCode -eq 0 -and ($w2Text -match 'auto-resume skipped: conversation already active after CHECKPOINT')) 'T2a: worker detected post-CHECKPOINT activity and skipped stale EOF resume'
    Assert-True (($ev2Text -match 'LINE:/compact') -and ($ev2Text -notmatch 'EOF recovery:') -and ($ev2Text -notmatch 'ALT_M')) 'T2b: mock CLI received /compact only, zero stale prompt and zero Alt+M'

    Write-Output '=== TEST 3: Worker confirms immediate resume delivery without spurious Alt+M ==='
    $conv3 = 'aaaaaaa2-2222-4222-8222-222222222222'
    $tr3   = Join-Path $testDir 'tr3.jsonl'
    $cli3  = Join-Path $testDir 'cli3.log'
    $ev3   = Join-Path $testDir 'ev3.log'
    $req3  = Join-Path $testDir 'req3.json'
    $wlog3 = Join-Path $testDir 'wlog3.log'
    Set-Content -Path $tr3 -Value '{"type":"USER_INPUT","content":"before"}' -Encoding UTF8
    Set-Content -Path $cli3 -Value '' -Encoding UTF8
    $p3 = Start-MockCli 'immediate' $conv3 $tr3 $cli3 $ev3
    @{
        request_id = 'eofcmp-test-imm-02'; conversation_id = $conv3; transcript_path = $tr3;
        log_file = $cli3; command = '/compact';
        resume_prompt = 'EOF recovery: context has been compacted. Continue now.';
        delay_seconds = 0; enter_count = 1; created_at = [DateTimeOffset]::UtcNow.ToString('o')
    } | ConvertTo-Json | Set-Content -Path $req3 -Encoding UTF8
    $w3 = Start-Process -FilePath 'powershell.exe' -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $workerScript,
        '-RequestFile', $req3, '-OutLog', $wlog3, '-StateFile', (Join-Path $testDir 'st3.json'),
        '-TargetProcessId', $p3.Id, '-TargetProcessName', 'powershell', '-AlreadyIdle', '-Force',
        '-ResumeWaitTimeoutSeconds', '10', '-ResumeSettleMs', '700', '-ResumeVerifyTimeoutMs', '1800'
    ) -WindowStyle Hidden -Wait -PassThru
    $w3Text  = if (Test-Path $wlog3) { Get-Content $wlog3 -Raw } else { '' }
    $ev3Text = if (Test-Path $ev3)   { Get-Content $ev3 -Raw }   else { '' }
    if ($w3Text -notmatch 'auto-resume delivery confirmed \(immediate\)') {
        Write-Output ('  [DIAG T3] exit=' + $w3.ExitCode + ' wlog=' + $w3Text.Trim() + ' | ev=' + $ev3Text.Trim() + ' | cli=' + (Get-Content $cli3 -Raw).Trim())
    }
    Assert-True ($w3.ExitCode -eq 0 -and ($w3Text -match 'auto-resume delivery confirmed \(immediate\)')) 'T3a: worker confirmed immediate forwarding from cli log'
    Assert-True (($ev3Text -match 'LINE:EOF recovery:') -and ($ev3Text -notmatch 'ALT_M')) 'T3b: mock CLI received resume prompt and ZERO spurious Alt+M'

    Write-Output '=== TEST 4: Worker detects queued prompt and flushes immediately via real Alt+M ==='
    $conv4 = 'aaaaaaa3-3333-4333-8333-333333333333'
    $tr4   = Join-Path $testDir 'tr4.jsonl'
    $cli4  = Join-Path $testDir 'cli4.log'
    $ev4   = Join-Path $testDir 'ev4.log'
    $req4  = Join-Path $testDir 'req4.json'
    $wlog4 = Join-Path $testDir 'wlog4.log'
    Set-Content -Path $tr4 -Value '{"type":"USER_INPUT","content":"before"}' -Encoding UTF8
    Set-Content -Path $cli4 -Value '' -Encoding UTF8
    $p4 = Start-MockCli 'queued' $conv4 $tr4 $cli4 $ev4
    @{
        request_id = 'eofcmp-test-queued-03'; conversation_id = $conv4; transcript_path = $tr4;
        log_file = $cli4; command = '/compact';
        resume_prompt = 'EOF recovery: context has been compacted. Flush me via Alt+M.';
        delay_seconds = 0; enter_count = 1; created_at = [DateTimeOffset]::UtcNow.ToString('o')
    } | ConvertTo-Json | Set-Content -Path $req4 -Encoding UTF8
    $w4 = Start-Process -FilePath 'powershell.exe' -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $workerScript,
        '-RequestFile', $req4, '-OutLog', $wlog4, '-StateFile', (Join-Path $testDir 'st4.json'),
        '-TargetProcessId', $p4.Id, '-TargetProcessName', 'powershell', '-AlreadyIdle', '-Force',
        '-ResumeWaitTimeoutSeconds', '10', '-ResumeSettleMs', '700', '-ResumeVerifyTimeoutMs', '1800'
    ) -WindowStyle Hidden -Wait -PassThru
    $w4Text   = if (Test-Path $wlog4) { Get-Content $wlog4 -Raw } else { '' }
    $ev4Text  = if (Test-Path $ev4)   { Get-Content $ev4 -Raw }   else { '' }
    $cli4Text = if (Test-Path $cli4)  { Get-Content $cli4 -Raw }  else { '' }
    if ($w4Text -notmatch 'auto-resume flushed immediately via Alt\+M attempt=1') {
        Write-Output ('  [DIAG T4] exit=' + $w4.ExitCode + ' wlog=' + $w4Text.Trim() + ' | ev=' + $ev4Text.Trim() + ' | cli=' + $cli4Text.Trim())
    }
    Assert-True ($w4.ExitCode -eq 0 -and ($w4Text -match 'auto-resume queued \(queued_in_cli_log\); sent Alt\+M immediate-flush attempt=1')) 'T4a: worker detected queued state and sent Alt+M immediate-flush'
    Assert-True (($ev4Text -match 'ALT_M') -and ($cli4Text -match 'Forwarding user message to conversation ' + [regex]::Escape($conv4)) -and ($w4Text -match 'auto-resume flushed immediately via Alt\+M attempt=1')) 'T4b: mock CLI received real Alt+M, flushed queued prompt, and worker confirmed delivery'

    Write-Output '=== TEST 5: Open /usage overlay swallows /compact -> worker sends Esc and retries cleanly ==='
    $conv5 = 'aaaaaaa4-4444-4444-8444-444444444444'
    $tr5   = Join-Path $testDir 'tr5.jsonl'
    $cli5  = Join-Path $testDir 'cli5.log'
    $ev5   = Join-Path $testDir 'ev5.log'
    $req5  = Join-Path $testDir 'req5.json'
    $wlog5 = Join-Path $testDir 'wlog5.log'
    Set-Content -Path $tr5 -Value '{"type":"USER_INPUT","content":"before"}' -Encoding UTF8
    Set-Content -Path $cli5 -Value '' -Encoding UTF8
    $p5 = Start-MockCli 'usage_overlay' $conv5 $tr5 $cli5 $ev5
    @{
        request_id = 'eofcmp-test-overlay-05'; conversation_id = $conv5; transcript_path = $tr5;
        log_file = $cli5; command = '/compact'; resume_prompt = '';
        delay_seconds = 0; enter_count = 1; created_at = [DateTimeOffset]::UtcNow.ToString('o')
    } | ConvertTo-Json | Set-Content -Path $req5 -Encoding UTF8
    $w5 = Start-Process -FilePath 'powershell.exe' -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $workerScript,
        '-RequestFile', $req5, '-OutLog', $wlog5, '-StateFile', (Join-Path $testDir 'st5.json'),
        '-TargetProcessId', $p5.Id, '-TargetProcessName', 'powershell', '-AlreadyIdle', '-Force'
    ) -WindowStyle Hidden -Wait -PassThru
    $w5Text  = if (Test-Path $wlog5) { Get-Content $wlog5 -Raw } else { '' }
    $ev5Text = if (Test-Path $ev5)   { Get-Content $ev5 -Raw }   else { '' }
    $tr5Text = if (Test-Path $tr5)   { Get-Content $tr5 -Raw }   else { '' }
    Assert-True ($w5.ExitCode -eq 0 -and ($w5Text -match 'sending Esc and retrying attempt=1/2') -and ($w5Text -match 'accepted after Esc overlay dismissal attempt=1')) 'T5a: worker detected swallowed /compact, sent Esc to dismiss /usage overlay, and retried cleanly'
    Assert-True (($ev5Text -match 'OVERLAY_DISMISSED_ESC') -and ($ev5Text -match 'LINE:/compact') -and ($tr5Text -match '"type":"CHECKPOINT"')) 'T5b: mock CLI dismissed overlay on Esc, accepted retried /compact, and wrote CHECKPOINT'

    Write-Output ('=== RESUME & ALT+M TESTS SUMMARY: PASS=' + $pass + ' FAIL=' + $fail + ' ===')
    if ($fail -gt 0) { exit 1 }
}
finally {
    foreach ($p in ($spawnedPids | Select-Object -Unique)) {
        Stop-Process -Id $p -Force -ErrorAction SilentlyContinue
    }
    Start-Sleep -Milliseconds 300
    Remove-Item -Path $testDir -Recurse -Force -ErrorAction SilentlyContinue
}
