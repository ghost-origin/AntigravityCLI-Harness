$ErrorActionPreference = 'Stop'

$repoRoot       = Split-Path $PSScriptRoot -Parent
$watchdogScript = Join-Path $repoRoot 'scripts\watchdog\agy-watchdog.ps1'

$testDir = Join-Path ([System.IO.Path]::GetTempPath()) ('agy_quota_e2e_' + $PID + '_' + (Get-Random -Minimum 1000 -Maximum 9999))
New-Item -ItemType Directory -Path $testDir -Force | Out-Null

$pass = 0
$fail = 0
$spawnedPids = @()

function Assert-True([bool]$cond, [string]$msg) {
    if ($cond) { $script:pass++; Write-Output ('[PASS] ' + $msg) }
    else       { $script:fail++; Write-Output ('[FAIL] ' + $msg) }
}

# Mock CLI that responds to /usage or /context by printing pure text to CONOUT$ (no screenshots/OCR)
$mockQuotaCli = Join-Path $testDir 'mock_quota_cli.ps1'
@'
param(
    [string]$Mode,
    [string]$ConvId,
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

public class MockQuotaConsole {
    [DllImport("kernel32.dll", SetLastError=true)] public static extern IntPtr GetStdHandle(int n);
    [DllImport("kernel32.dll", SetLastError=true, CharSet=CharSet.Unicode)]
    public static extern bool ReadConsoleInputW(IntPtr h, [Out] INPUT_RECORD[] buf, uint len, out uint read);
    [StructLayout(LayoutKind.Explicit, CharSet=CharSet.Unicode)]
    public struct INPUT_RECORD { [FieldOffset(0)] public ushort EventType; [FieldOffset(4)] public KEY_EVENT_RECORD KeyEvent; }
    [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)]
    public struct KEY_EVENT_RECORD {
        public int bKeyDown; public ushort wRepeatCount; public ushort wVirtualKeyCode;
        public ushort wVirtualScanCode; public char UnicodeChar; public uint dwControlKeyState;
    }
    static void Append(string p, string line) {
        if (string.IsNullOrEmpty(p)) return;
        using (var fs = new FileStream(p, FileMode.Append, FileAccess.Write, FileShare.ReadWrite))
        using (var sw = new StreamWriter(fs, new UTF8Encoding(false))) { sw.WriteLine(line); }
    }
    public static void Loop(string mode, string convId, string cliLog, string evLog) {
        Console.Clear();
        IntPtr h = GetStdHandle(-10);
        INPUT_RECORD[] buf = new INPUT_RECORD[32];
        StringBuilder cur = new StringBuilder();
        DateTime deadline = DateTime.UtcNow.AddSeconds(35);
        while (DateTime.UtcNow < deadline) {
            uint n = 0;
            if (!ReadConsoleInputW(h, buf, 32, out n)) break;
            for (int i = 0; i < n; i++) {
                if (buf[i].EventType != 1) continue;
                var k = buf[i].KeyEvent;
                if (k.bKeyDown == 0) continue;
                if (k.wVirtualKeyCode == 0x1B || k.UnicodeChar == '\x1b') {
                    Append(evLog, "ESC");
                    continue;
                }
                if (k.UnicodeChar == '\r' || k.wVirtualKeyCode == 0x0D) {
                    string line = cur.ToString();
                    cur.Clear();
                    Append(evLog, "LINE:" + line);
                    Append(cliLog, "I0101 00:00:05 input_loop.go:104] HandleUserInput called with text: \"" + line + "\"");
                    if (line == "/usage") {
                        if (mode == "usage_2s") {
                            Console.WriteLine("Antigravity Usage");
                            Console.WriteLine("Gemini 5-hour quota: 0% remaining (resets in 2s)");
                        } else if (mode == "context_fallback") {
                            Console.WriteLine("Antigravity Usage: summary unavailable");
                        }
                    } else if (line == "/context") {
                        if (mode == "context_fallback") {
                            string iso = DateTimeOffset.UtcNow.AddSeconds(90).ToString("o");
                            Console.WriteLine("Context Window: 45% | Quota reset_time: " + iso);
                        }
                    } else if (line == "continue the current work") {
                        Append(cliLog, "I0101 00:00:10 conversation_manager.go:1080] Forwarding user message to conversation " + convId + " (items=1, media=0)");
                    }
                } else if (k.UnicodeChar >= ' ') {
                    cur.Append(k.UnicodeChar);
                }
            }
        }
    }
}
"@
[MockQuotaConsole]::Loop($Mode, $ConvId, $CliLogPath, $EventsLogPath)
'@ | Set-Content -Path $mockQuotaCli -Encoding UTF8

function Start-MockQuotaCli([string]$mode, [string]$convId, [string]$cliLog, [string]$evLog) {
    $pf = $evLog + '.pid'
    $p = Start-Process -FilePath 'powershell.exe' -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $mockQuotaCli,
        '-Mode', $mode, '-ConvId', $convId, '-CliLogPath', $cliLog, '-EventsLogPath', $evLog, '-PidFile', $pf
    ) -WindowStyle Hidden -PassThru
    $script:spawnedPids += $p.Id
    for ($i = 0; $i -lt 40; $i++) { if (Test-Path $pf) { break }; Start-Sleep -Milliseconds 150 }
    Start-Sleep -Milliseconds 500
    return $p
}

try {
    $regDir   = Join-Path $testDir 'watchdogs'
    $timerDir = Join-Path $testDir 'quota_timers'
    $logsDir  = Join-Path $testDir 'cli_logs'
    New-Item -ItemType Directory -Path $regDir, $timerDir, $logsDir -Force | Out-Null

    Write-Output '=== TEST 1: CLI quota exhaustion -> /usage CONOUT$ text probe -> reset+buffer timer -> fires "continue the current work" ==='
    $conv1  = '77777771-1111-4111-8111-111111111111'
    $log1   = Join-Path $logsDir 'cli-20990101_000101.log'
    $ev1    = Join-Path $testDir 'ev1.log'
    $wdLog1 = Join-Path $testDir 'wd1.log'
    Set-Content -Path $log1 -Value ('I0101 00:00:01 common.go:496] Resuming conversation ' + $conv1) -Encoding UTF8
    $cli1 = Start-MockQuotaCli 'usage_2s' $conv1 $log1 $ev1

    $wd1 = Start-Process -FilePath 'powershell.exe' -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $watchdogScript,
        '-LogDir', $logsDir, '-WatchedLogPath', $log1, '-RegistryDir', $regDir,
        '-QuotaTimerDir', $timerDir, '-QuotaStatusDir', $regDir,
        '-QuotaBufferSeconds', '2', '-QuotaProbeWaitMs', '700',
        '-OutLog', $wdLog1, '-PidFile', (Join-Path $testDir 'wd1.pid'),
        '-TargetProcessId', $cli1.Id, '-TargetProcessName', 'powershell'
    ) -WindowStyle Hidden -PassThru
    $spawnedPids += $wd1.Id
    Start-Sleep -Milliseconds 1200

    # Emit quota exhaustion WITHOUT reset timestamp -> watchdog must probe /usage via CONOUT$ text buffer
    Add-Content -Path $log1 -Value 'E1129 23:30:00.000000 1805 cascade.go:412] RESOURCE_EXHAUSTED: 5-hour quota limit reached' -Encoding UTF8
    for ($i = 0; $i -lt 50; $i++) {
        $hasEv = (Test-Path $ev1) -and ((Get-Content $ev1 -Raw) -match 'LINE:continue the current work')
        $hasWd = (Test-Path $wdLog1) -and ((Get-Content $wdLog1 -Raw) -match 'quota resume timer fired:')
        if ($hasEv -and $hasWd) { break }
        Start-Sleep -Milliseconds 300
    }
    $ev1Text = if (Test-Path $ev1) { Get-Content $ev1 -Raw } else { '' }
    $wd1Text = if (Test-Path $wdLog1) { Get-Content $wdLog1 -Raw } else { '' }
    if ($ev1Text -notmatch 'LINE:continue the current work') {
        Write-Output ('  [DIAG T1] wd1=' + $wd1Text.Trim() + ' | ev1=' + $ev1Text.Trim())
    }
    Assert-True (($ev1Text -match 'LINE:/usage') -and ($ev1Text -match 'ESC')) 'T1a: watchdog probed /usage via CONIN$/CONOUT$ text buffer and dismissed overlay with Esc'
    Assert-True ($wd1Text -match 'scheduled quota resume timer:.*buffer=2s.*source=console_probe\(/usage:relative\)') 'T1b: watchdog parsed CONOUT$ reset time and scheduled fire_at = reset_at + buffer'
    Assert-True (($ev1Text -match 'LINE:continue the current work') -and ($wd1Text -match 'quota resume timer fired: sent prompt="continue the current work"')) 'T1c: timer fired "continue the current work" cleanly into target tab after reset+buffer'
    Assert-True (-not (Test-Path (Join-Path $timerDir ($conv1 + '.json')))) 'T1d: timer file cleaned up after firing'

    Write-Output '=== TEST 2: Stop-hook pending_probe -> /usage misses -> /context fallback schedules +120s -> manual input cancels timer ==='
    $conv2  = '77777772-2222-4222-8222-222222222222'
    $log2   = Join-Path $logsDir 'cli-20990101_000102.log'
    $ev2    = Join-Path $testDir 'ev2.log'
    $wdLog2 = Join-Path $testDir 'wd2.log'
    Set-Content -Path $log2 -Value ('I0101 00:00:02 common.go:496] Resuming conversation ' + $conv2) -Encoding UTF8
    $cli2 = Start-MockQuotaCli 'context_fallback' $conv2 $log2 $ev2

    $wd2 = Start-Process -FilePath 'powershell.exe' -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $watchdogScript,
        '-LogDir', $logsDir, '-WatchedLogPath', $log2, '-RegistryDir', $regDir,
        '-QuotaTimerDir', $timerDir, '-QuotaStatusDir', $regDir,
        '-QuotaBufferSeconds', '120', '-QuotaProbeWaitMs', '700',
        '-OutLog', $wdLog2, '-PidFile', (Join-Path $testDir 'wd2.pid'),
        '-TargetProcessId', $cli2.Id, '-TargetProcessName', 'powershell'
    ) -WindowStyle Hidden -PassThru
    $spawnedPids += $wd2.Id
    Start-Sleep -Milliseconds 1200

    # Simulate Stop hook writing pending_probe for conv2
    $t2File = Join-Path $timerDir ($conv2 + '.json')
    @{
        timer_id = 'quota-hook-02'; conversation_id = $conv2; target_pid = $cli2.Id;
        buffer_seconds = 120; resume_prompt = 'continue the current work';
        status = 'pending_probe'; error_excerpt = 'RESOURCE_EXHAUSTED: 5-hour quota limit'
    } | ConvertTo-Json | Set-Content -Path $t2File -Encoding UTF8

    $scheduled2 = $null
    for ($i = 0; $i -lt 30; $i++) {
        if (Test-Path $t2File) {
            try {
                $cand = Get-Content $t2File -Raw | ConvertFrom-Json
                if ($cand.status -eq 'scheduled') { $scheduled2 = $cand; break }
            } catch {}
        }
        Start-Sleep -Milliseconds 300
    }
    $delta2 = if ($scheduled2 -and $scheduled2.fire_at -and $scheduled2.reset_at) {
        [int][Math]::Round(([DateTimeOffset]::Parse($scheduled2.fire_at) - [DateTimeOffset]::Parse($scheduled2.reset_at)).TotalSeconds)
    } else { -1 }
    if (-not $scheduled2) {
        $wd2Diag = if (Test-Path $wdLog2) { Get-Content $wdLog2 -Raw } else { '' }
        $ev2Diag = if (Test-Path $ev2) { Get-Content $ev2 -Raw } else { '' }
        Write-Output ('  [DIAG T2] wd2=' + $wd2Diag.Trim() + ' | ev2=' + $ev2Diag.Trim())
    }
    Assert-True ($scheduled2 -and $delta2 -eq 120 -and ($scheduled2.source -match '/context:iso')) 'T2a: watchdog fell back to /context CONOUT$ text and scheduled fire_at = reset_at + 120s (+2min)'

    # Manual user input MUST cancel the scheduled timer
    Add-Content -Path $log2 -Value 'I0101 00:00:20 input_loop.go:104] HandleUserInput called with text: "stop waiting, I will do something else"' -Encoding UTF8
    for ($i = 0; $i -lt 15; $i++) { if (-not (Test-Path $t2File)) { break }; Start-Sleep -Milliseconds 250 }
    $wd2Text = if (Test-Path $wdLog2) { Get-Content $wdLog2 -Raw } else { '' }
    Assert-True ((-not (Test-Path $t2File)) -and ($wd2Text -match 'cancelled quota resume timer.*manual_user_input')) 'T2b: manual user input cleanly cancelled the active quota timer'

    Write-Output ('=== QUOTA RESUME E2E TESTS SUMMARY: PASS=' + $pass + ' FAIL=' + $fail + ' ===')
    if ($fail -gt 0) { exit 1 }
}
finally {
    foreach ($p in ($spawnedPids | Select-Object -Unique)) {
        Stop-Process -Id $p -Force -ErrorAction SilentlyContinue
    }
    Start-Sleep -Milliseconds 300
    Remove-Item -Path $testDir -Recurse -Force -ErrorAction SilentlyContinue
}
