param(
    [int]$Threshold = 9,
    [switch]$WaitForNew,
    [string]$Prompt = 'continue current work',
    [int]$MaxContinues = 10,
    [int]$CooldownSeconds = 30,
    [string]$LogDir = '',
    [string]$WatchedLogPath = '',
    [string]$OutLog = '',
    [string]$CompactRequestFile = '',
    [string]$CompactRequestDir = '',
    [string]$CompactStateFile = '',
    [string]$CompactOutLog = '',
    [string]$PidFile = '',
    [string]$RegistryDir = '',
    [string]$EofSignalFile = '',
    [string]$EofSignalDir = '',
    [string]$PythonExe = '',
    [string]$ConversationId = '',
    [int]$EofCompactTokens = 150000,
    [int]$CompactCooldownSeconds = 120,
    [int]$ParentPid = 0,
    [int]$TargetProcessId = 0,
    [string]$TargetProcessName = 'agy',
    [int]$RequestTtlSeconds = 600,
    [string]$QuotaTimerDir = '',
    [string]$QuotaStatusDir = '',
    [int]$QuotaBufferSeconds = -1,
    [int]$QuotaMaxWaitMinutes = -1,
    [string]$QuotaProbeCommands = '',
    [string]$QuotaResumePrompt = '',
    [int]$QuotaProbeWaitMs = 2200,
    [string]$SidebarRequestDir = '',
    [switch]$DryRun
)

$ErrorActionPreference = 'Continue'
$scriptsRoot = Split-Path $PSScriptRoot -Parent
$repoRoot = Split-Path $scriptsRoot -Parent
# Release any inherited workspace CWD at both PowerShell and Win32 kernel level so user folders are never locked
try {
    Set-Location -LiteralPath $repoRoot
    [System.IO.Directory]::SetCurrentDirectory($repoRoot)
} catch {}
$cfgLoader = Join-Path $repoRoot 'Config\load-config.ps1'
$harnessCfg = @{}
if (Test-Path $cfgLoader) {
    . $cfgLoader
    $harnessCfg = Get-HarnessConfig -RepoRoot $repoRoot
}
function CfgVal([string]$sec, [string]$key, [string]$def) {
    if (Get-Command Get-HarnessConfigValue -ErrorAction SilentlyContinue) {
        return Get-HarnessConfigValue -Config $harnessCfg -Section $sec -Key $key -Default $def
    }
    return $def
}

if (-not $LogDir) {
    $LogDir = CfgVal 'antigravity' 'cli_log_dir' (Join-Path $env:USERPROFILE '.gemini\antigravity-cli\log')
}
if (-not $OutLog) {
    $OutLog = CfgVal 'watchdog' 'out_log' (Join-Path $repoRoot 'logs\agy_watchdog.log')
}
if (-not $CompactRequestFile) {
    $CompactRequestFile = CfgVal 'compact' 'request_file' (Join-Path $repoRoot 'tmp\compact_request.json')
}
if (-not $CompactRequestDir) {
    $CompactRequestDir = CfgVal 'compact' 'request_dir' (Join-Path $repoRoot 'tmp\compact_requests')
}
if (-not $CompactStateFile) {
    $CompactStateFile = CfgVal 'compact' 'state_file' (Join-Path $repoRoot 'logs\auto_compact_state.json')
}
if (-not $CompactOutLog) {
    $CompactOutLog = CfgVal 'compact' 'out_log' (Join-Path $repoRoot 'logs\auto_compact.log')
}
if (-not $EofSignalFile) {
    $EofSignalFile = CfgVal 'watchdog' 'eof_signal_file' (Join-Path $repoRoot 'tmp\eof_signal.json')
}
if (-not $EofSignalDir) {
    $EofSignalDir = CfgVal 'watchdog' 'eof_signal_dir' (Join-Path $repoRoot 'tmp\eof_signals')
}
if (-not $PidFile) {
    $PidFile = CfgVal 'watchdog' 'pid_file' (Join-Path $repoRoot 'logs\watchdog.pid')
}
if (-not $RegistryDir) {
    $RegistryDir = CfgVal 'watchdog' 'registry_dir' (Join-Path $repoRoot 'logs\watchdogs')
}
$script:quotaEnabled = ((CfgVal 'quota' 'enabled' 'true').ToLowerInvariant() -notin @('0', 'false', 'no', 'off'))
if (-not $QuotaTimerDir) {
    $QuotaTimerDir = CfgVal 'quota' 'timer_dir' (Join-Path $repoRoot 'tmp\quota_timers')
}
if (-not $QuotaStatusDir) {
    $QuotaStatusDir = CfgVal 'quota' 'status_dir' $RegistryDir
}
if (-not $SidebarRequestDir) {
    $SidebarRequestDir = CfgVal 'sidebar' 'request_dir' (Join-Path $repoRoot 'tmp\sidebar_requests')
}
if ($QuotaBufferSeconds -lt 0) {
    try { $QuotaBufferSeconds = [int](CfgVal 'quota' 'buffer_seconds' '120') } catch { $QuotaBufferSeconds = 120 }
}
if ($QuotaMaxWaitMinutes -le 0) {
    try { $QuotaMaxWaitMinutes = [int](CfgVal 'quota' 'max_wait_minutes' '360') } catch { $QuotaMaxWaitMinutes = 360 }
}
if (-not $QuotaProbeCommands) {
    $QuotaProbeCommands = CfgVal 'quota' 'probe_commands' 'usage,context'
}
if (-not $QuotaResumePrompt) {
    $QuotaResumePrompt = CfgVal 'quota' 'resume_prompt' 'continue the current work'
}
$script:quotaProbeCmdList = @(
    $QuotaProbeCommands -split ',' |
    ForEach-Object {
        $c = $_.Trim()
        if ($c) {
            $c = $c -replace '^\\+', '/'
            if (-not $c.StartsWith('/')) { $c = '/' + $c }
            $c
        }
    } | Where-Object { $_ }
)
$quotaHelperPath = Join-Path $PSScriptRoot 'quota-resume-helpers.ps1'
if (Test-Path $quotaHelperPath) {
    . $quotaHelperPath
}
if (-not $WatchedLogPath -and -not (Test-Path $LogDir)) {
    Write-Output ((Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + ' log dir not found: ' + $LogDir)
    exit 1
}

$procHelperCode = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

public static class AgyProcHelper {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct PROCESSENTRY32W {
        public uint dwSize;
        public uint cntUsage;
        public uint th32ProcessID;
        public IntPtr th32DefaultHeapID;
        public uint th32ModuleID;
        public uint cntThreads;
        public uint th32ParentProcessID;
        public int pcPriClassBase;
        public uint dwFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)]
        public string szExeFile;
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr CreateToolhelp32Snapshot(uint dwFlags, uint th32ProcessID);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool Process32FirstW(IntPtr hSnapshot, ref PROCESSENTRY32W lppe);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool Process32NextW(IntPtr hSnapshot, ref PROCESSENTRY32W lppe);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool CloseHandle(IntPtr hObject);

    public static int FindDescendantByName(int ancestorPid, string targetExeName) {
        if (ancestorPid <= 0 || string.IsNullOrEmpty(targetExeName)) return 0;
        var children = new Dictionary<int, List<int>>();
        var names = new Dictionary<int, string>();
        IntPtr snap = CreateToolhelp32Snapshot(2, 0);
        if (snap == IntPtr.Zero || snap == (IntPtr)(-1)) return 0;
        try {
            PROCESSENTRY32W pe = new PROCESSENTRY32W();
            pe.dwSize = (uint)Marshal.SizeOf(typeof(PROCESSENTRY32W));
            if (Process32FirstW(snap, ref pe)) {
                do {
                    int pid = (int)pe.th32ProcessID;
                    int ppid = (int)pe.th32ParentProcessID;
                    names[pid] = pe.szExeFile ?? "";
                    if (!children.ContainsKey(ppid)) children[ppid] = new List<int>();
                    children[ppid].Add(pid);
                } while (Process32NextW(snap, ref pe));
            }
        } finally {
            CloseHandle(snap);
        }

        var q = new Queue<int>();
        var visited = new HashSet<int>();
        q.Enqueue(ancestorPid);
        visited.Add(ancestorPid);
        while (q.Count > 0) {
            int cur = q.Dequeue();
            List<int> kids;
            if (!children.TryGetValue(cur, out kids)) continue;
            foreach (int k in kids) {
                if (visited.Contains(k)) continue;
                visited.Add(k);
                string nm;
                if (names.TryGetValue(k, out nm) && nm.Equals(targetExeName, StringComparison.OrdinalIgnoreCase)) {
                    return k;
                }
                q.Enqueue(k);
            }
        }
        return 0;
    }
}
'@
if (-not ('AgyProcHelper' -as [type])) {
    try { Add-Type -TypeDefinition $procHelperCode -ErrorAction SilentlyContinue } catch {}
}

function Sanitize-ConvId([string]$cid) {
    if (-not $cid) { return '' }
    return ($cid.Trim() -replace '[^0-9A-Za-z._-]+', '_')
}

$script:myAgyPid = $TargetProcessId
$script:myConvId = $ConversationId
$script:targetExeName = if ($TargetProcessName -match '\.exe$') { $TargetProcessName } else { $TargetProcessName + '.exe' }
$script:targetProcShort = $TargetProcessName -replace '\.exe$', ''

$eofBreakdownPrompt = 'EOF recovery: break down the remaining task into smaller pieces, run a brief planning pass, and write a concise Markdown plan file (e.g. scratch/BREAKDOWN_PLAN.md) before continuing.'
$eofCompactResumePrompt = 'EOF recovery: context has been compacted. Now break down the remaining task into smaller pieces, run a brief planning pass, and write a concise Markdown plan file (e.g. scratch/BREAKDOWN_PLAN.md) before continuing.'

function Resolve-PythonExe {
    if ($PythonExe -and (Test-Path $PythonExe)) { return $PythonExe }
    if ($env:AGY_HARNESS_PYTHON -and (Test-Path $env:AGY_HARNESS_PYTHON)) { return $env:AGY_HARNESS_PYTHON }
    foreach ($name in @('python', 'python3')) {
        $cmd = Get-Command $name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($cmd -and $cmd.Source -and ($cmd.Source -notmatch 'WindowsApps\\python')) {
            return $cmd.Source
        }
    }
    return ''
}

function Get-ContextSnapshot([string]$convId = '') {
    $chk = Join-Path $scriptsRoot 'hooks\check-context.py'
    $pyBin = Resolve-PythonExe
    if (-not (Test-Path $chk) -or -not $pyBin) { return $null }
    try {
        $chkArgs = @($chk, '--harness-root', $repoRoot, '--eof-compact-tokens', $EofCompactTokens)
        if ($convId) { $chkArgs += @('--conversation-id', $convId) }
        $raw = & $pyBin @chkArgs 2>$null
        if ($raw) { return ($raw | ConvertFrom-Json) }
    } catch {}
    return $null
}

function Dispatch-CompactWorker([string]$RequestFilePath, [int]$ExplicitTargetPid = 0, [switch]$IsAlreadyIdle) {
    $worker = Join-Path $scriptsRoot 'compact\auto-compact-worker.ps1'
    if (-not (Test-Path $worker)) {
        Write-WatchLog 'auto-compact-worker.ps1 not found'
        return
    }
    $rf = if ($RequestFilePath) { $RequestFilePath } else { $CompactRequestFile }
    $wArgStr = '-NoProfile -ExecutionPolicy Bypass -File "' + $worker + '"' +
        ' -RequestFile "' + $rf + '"' +
        ' -LogDir "' + $LogDir + '"' +
        ' -OutLog "' + $CompactOutLog + '"' +
        ' -StateFile "' + $CompactStateFile + '"' +
        ' -RegistryDir "' + $RegistryDir + '"' +
        ' -TargetProcessName "' + $script:targetProcShort + '"' +
        ' -CooldownSeconds ' + $CompactCooldownSeconds
    if ($ExplicitTargetPid -gt 0) { $wArgStr += (' -TargetProcessId ' + $ExplicitTargetPid) }
    if ($IsAlreadyIdle) { $wArgStr += ' -AlreadyIdle' }
    if ($DryRun) { $wArgStr += ' -DryRun' }
    Start-Process -FilePath 'powershell.exe' -ArgumentList $wArgStr -WindowStyle Hidden | Out-Null
}

function Write-WatchLog([string]$message) {
    $line = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + ' ' + $message
    Write-Output $line
    $dir = Split-Path $OutLog -Parent
    if (-not (Test-Path $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    Add-Content -Path $OutLog -Value $line -Encoding UTF8
}

function Test-ParentAlive {
    if ($ParentPid -le 0) { return $true }
    return [bool](Get-Process -Id $ParentPid -ErrorAction SilentlyContinue)
}

function Get-OtherLiveWatchdogs {
    $res = @()
    if (-not $RegistryDir -or -not (Test-Path $RegistryDir)) { return $res }
    $nowUtc = [DateTimeOffset]::UtcNow
    foreach ($f in (Get-ChildItem -Path $RegistryDir -Filter 'wd_*.json' -File -ErrorAction SilentlyContinue)) {
        try {
            $info = Get-Content -Path $f.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
            if (-not $info -or -not $info.pid) { continue }
            $wpid = [int]$info.pid
            if ($wpid -eq $PID) { continue }
            if (-not (Get-Process -Id $wpid -ErrorAction SilentlyContinue)) {
                Remove-Item -Path $f.FullName -Force -ErrorAction SilentlyContinue
                continue
            }
            if ($info.heartbeat_at) {
                $hb = [DateTimeOffset]::Parse([string]$info.heartbeat_at)
                if (($nowUtc - $hb.ToUniversalTime()).TotalSeconds -gt 60) { continue }
            }
            $res += $info
        } catch {}
    }
    return $res
}

function Update-MyAgyPid {
    if ($TargetProcessId -gt 0) {
        $script:myAgyPid = $TargetProcessId
        return $false
    }
    if ($ParentPid -le 0) { return $false }
    if ($script:myAgyPid -gt 0 -and (Get-Process -Id $script:myAgyPid -ErrorAction SilentlyContinue)) {
        return $false
    }
    $found = 0
    if ('AgyProcHelper' -as [type]) {
        try { $found = [AgyProcHelper]::FindDescendantByName($ParentPid, $script:targetExeName) } catch { $found = 0 }
    }
    if ($found -gt 0 -and $found -ne $script:myAgyPid) {
        $script:myAgyPid = $found
        Write-WatchLog ('bound to target pid=' + $found + ' (parent=' + $ParentPid + ' proc=' + $script:targetExeName + ')')
        return $true
    }
    return $false
}

function Extract-ConversationIdFromLine([string]$line) {
    if (-not $line) { return '' }
    # Only match main interactive TUI conversation events (exclude subagent stream lines)
    if ($line -match '(?:Resuming conversation|Streaming conversation|Continuing last-used conversation[^:]*:|Forwarding user message to conversation|Sending user message to conversation|Created (?:new )?conversation|Switching to conversation|Full redraw completed .* for conversation)\s+([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})') {
        return $Matches[1]
    }
    return ''
}

function Sync-ConvFromHookBindings {
    # Do not overwrite an already-bound main conversation (avoids subagents hijacking the tab binding)
    if ($script:myConvId) { return $false }
    if ($script:myAgyPid -le 0 -or -not $RegistryDir -or -not (Test-Path $RegistryDir)) { return $false }
    $bestConv = ''
    $bestTs = [DateTimeOffset]::MinValue
    $nowUtc = [DateTimeOffset]::UtcNow
    foreach ($f in (Get-ChildItem -Path $RegistryDir -Filter 'conv_*.json' -File -ErrorAction SilentlyContinue)) {
        try {
            $b = Get-Content -Path $f.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
            if (-not $b -or -not $b.agy_pid -or ([int]$b.agy_pid -ne $script:myAgyPid)) { continue }
            $ts = if ($b.updated_at) { [DateTimeOffset]::Parse([string]$b.updated_at) } else { [DateTimeOffset]::new($f.LastWriteTimeUtc) }
            if (($nowUtc - $ts.ToUniversalTime()).TotalHours -gt 6) { continue }
            if ($ts -gt $bestTs -and $b.conversation_id) {
                $bestTs = $ts
                $bestConv = [string]$b.conversation_id
            }
        } catch {}
    }
    if ($bestConv -and $bestConv -ne $script:myConvId) {
        $script:myConvId = $bestConv
        Write-WatchLog ('synced conversation from hook binding: ' + $bestConv + ' (agy_pid=' + $script:myAgyPid + ')')
        return $true
    }
    return $false
}

Update-MyAgyPid | Out-Null

$latest = $null
if ($WatchedLogPath -and (Test-Path $WatchedLogPath)) {
    $latest = Get-Item -LiteralPath $WatchedLogPath
}
elseif ($WaitForNew) {
    $start = (Get-Date).AddSeconds(-4)
    Write-WatchLog ('waiting for a new log after ' + $start.ToString('yyyy-MM-dd HH:mm:ss'))
    while (-not $latest) {
        if (-not (Test-ParentAlive)) {
            Write-WatchLog ('parent pid ' + $ParentPid + ' exited while waiting for log; stopping watchdog')
            exit 0
        }
        Update-MyAgyPid | Out-Null
        $claimed = @{}
        foreach ($ow in (Get-OtherLiveWatchdogs)) {
            if ($ow.watched_log) { $claimed[([string]$ow.watched_log).ToLowerInvariant()] = $true }
        }
        $cands = @(Get-ChildItem $LogDir -Filter 'cli-*.log' -File -ErrorAction SilentlyContinue |
            Where-Object { ($_.CreationTime -ge $start) -and (-not $claimed.ContainsKey($_.FullName.ToLowerInvariant())) })
        if ($cands.Count -eq 1) {
            $latest = $cands[0]
        }
        elseif ($cands.Count -gt 1) {
            if ($script:myAgyPid -gt 0) {
                try {
                    $agyStart = (Get-Process -Id $script:myAgyPid -ErrorAction Stop).StartTime
                    $latest = $cands | Sort-Object { [Math]::Abs(($_.CreationTime - $agyStart).TotalMilliseconds) } | Select-Object -First 1
                } catch {}
            }
            if (-not $latest) {
                $latest = $cands | Sort-Object CreationTime -Descending | Select-Object -First 1
            }
        }
        if (-not $latest) {
            Start-Sleep -Milliseconds 400
        }
    }
}
else {
    $claimed = @{}
    foreach ($ow in (Get-OtherLiveWatchdogs)) {
        if ($ow.watched_log) { $claimed[([string]$ow.watched_log).ToLowerInvariant()] = $true }
    }
    $cands = @(Get-ChildItem $LogDir -Filter 'cli-*.log' -File -ErrorAction SilentlyContinue |
        Where-Object { -not $claimed.ContainsKey($_.FullName.ToLowerInvariant()) } |
        Sort-Object LastWriteTime -Descending)
    if ($cands.Count -gt 0) { $latest = $cands[0] }
    else {
        $latest = Get-ChildItem $LogDir -Filter 'cli-*.log' -File -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
    }
}

if (-not $latest) {
    Write-WatchLog 'no cli log found'
    exit 1
}

if (-not $PidFile) {
    $PidFile = Join-Path $repoRoot 'logs\watchdog.pid'
}
$script:watchdogStartedAt = [DateTimeOffset]::UtcNow.ToString('o')
$script:lastHeartbeatAt = [DateTimeOffset]::MinValue
$script:wdRegFile = Join-Path $RegistryDir ('wd_' + $PID + '.json')

function Write-PidHeartbeat([string]$watchedLog) {
    $nowUtc = [DateTimeOffset]::UtcNow
    $info = [ordered]@{
        pid                  = $PID
        parent_pid           = $ParentPid
        agy_pid              = $script:myAgyPid
        conversation_id      = $script:myConvId
        started_at           = $script:watchdogStartedAt
        heartbeat_at         = $nowUtc.ToString('o')
        watched_log          = $watchedLog
        compact_request_dir  = $CompactRequestDir
        compact_request_file = $CompactRequestFile
    }
    $jsonText = $info | ConvertTo-Json
    if ($RegistryDir) {
        if (-not (Test-Path $RegistryDir)) { New-Item -ItemType Directory -Path $RegistryDir -Force | Out-Null }
        $tmpReg = $script:wdRegFile + '.tmp.' + $PID
        Set-Content -Path $tmpReg -Value $jsonText -Encoding UTF8
        Move-Item -Path $tmpReg -Destination $script:wdRegFile -Force
    }
    $pdir = Split-Path $PidFile -Parent
    if (-not (Test-Path $pdir)) { New-Item -ItemType Directory -Path $pdir -Force | Out-Null }
    $tmpPid = $PidFile + '.tmp.' + $PID
    Set-Content -Path $tmpPid -Value $jsonText -Encoding UTF8
    Move-Item -Path $tmpPid -Destination $PidFile -Force
    $script:lastHeartbeatAt = $nowUtc
}

function Test-IsNonRuntimeNoiseLine([string]$line) {
    if (-not $line) { return $true }
    if ($line -match '\b(runner|llm_monitor|cli_setting_manager|path_ripgrep|aicode_fallback|quota_manager|cache|file_watcher|monitoring|telemetry|errorreport)\.go:\d+\]') {
        return $true
    }
    if ($line -match '\bMonitor\s+\S+\s+(FINISHED|SKIPPED|STARTED)\b') { return $true }
    if ($line -match 'play\.googleapis\.com/log|oauth2\.googleapis\.com') { return $true }
    return $false
}

function Test-IsTerminalFailureLine([string]$line) {
    if (-not $line -or (Test-IsNonRuntimeNoiseLine $line)) { return $false }
    if ($line -match '\binput_loop\.go:\d+\]|HandleUserInput called with text:') { return $false }
    if ($line -match '^I\d{4}\s' -and ($line -notmatch '\b(run|executor|cascade|conversation_manager|server|agent|stream)\w*\.go:\d+\]')) {
        return $false
    }
    return ($line -match '(?i)\b(agent executor error|network issue connecting|Agent execution terminated|retry limit (reached|exceeded)|exceeded retry limit|too many retries|max retries (reached|exceeded)|giving up after \d+|giving up\b.*\b(retry|retries|attempt|attempts|error|fail|failed))')
}

$currentAttempt = 0
try {
    $fsInit = [System.IO.File]::Open($latest.FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try {
        $srInit = New-Object System.IO.StreamReader($fsInit)
        while (-not $srInit.EndOfStream) {
            $initLine = $srInit.ReadLine()
            if ($initLine -match '\binput_loop\.go:\d+\]|HandleUserInput called with text:') { continue }
            if (Test-IsNonRuntimeNoiseLine $initLine) { continue }
            if ($initLine -match 'Run: attempt (\d+) failed') {
                $currentAttempt = [int]$Matches[1]
            }
            $initConv = Extract-ConversationIdFromLine $initLine
            if ($initConv) { $script:myConvId = $initConv }
        }
    }
    finally { $fsInit.Dispose() }
} catch {}

Sync-ConvFromHookBindings | Out-Null
Write-WatchLog ('watching ' + $latest.FullName + ' conv=' + $script:myConvId + ' agy_pid=' + $script:myAgyPid)
Write-PidHeartbeat $latest.FullName
Write-WatchLog ('current attempt: ' + $currentAttempt + '/' + $Threshold)

$continues = 0
$done = $false
$eofSeenThisTurn = $false
$eofTokensAtDetect = 0
$script:dispatchedReqIds = @{}

function Get-RequestAgeSeconds([object]$reqObj, [string]$filePath) {
    $nowUtc = [DateTimeOffset]::UtcNow
    $tsStr = ''
    if ($reqObj.stopped_at) { $tsStr = [string]$reqObj.stopped_at }
    elseif ($reqObj.created_at) { $tsStr = [string]$reqObj.created_at }
    if ($tsStr) {
        try {
            $dt = [DateTimeOffset]::Parse($tsStr)
            return ($nowUtc - $dt.ToUniversalTime()).TotalSeconds
        } catch {}
    }
    try {
        return ($nowUtc.UtcDateTime - (Get-Item $filePath).LastWriteTimeUtc).TotalSeconds
    } catch { return 0 }
}

function Test-CompactRequestExpired([object]$reqObj, [string]$filePath) {
    return ((Get-RequestAgeSeconds $reqObj $filePath) -gt $RequestTtlSeconds)
}

function Resolve-RequestDispatch([object]$reqObj, [string]$filePath, [switch]$IncludePendingForOwner) {
    $no = @{ dispatch = $false; target_pid = 0; mode = '' }
    $isReady = ($reqObj.dispatch_ready -eq $true)
    if (-not $isReady -and -not $IncludePendingForOwner) { return $no }

    $reqTargetPid = 0
    if ($reqObj.target_pid) { try { $reqTargetPid = [int]$reqObj.target_pid } catch { $reqTargetPid = 0 } }
    $reqConvId = if ($reqObj.conversation_id) { [string]$reqObj.conversation_id } else { '' }
    $others = @(Get-OtherLiveWatchdogs)

    # Case 1: Request carries an explicit target_pid (stamped by hook or watchdog)
    if ($reqTargetPid -gt 0) {
        if ($script:myAgyPid -gt 0) {
            if ($reqTargetPid -eq $script:myAgyPid) {
                return @{ dispatch = $true; target_pid = $script:myAgyPid; mode = 'pid_owner' }
            }
            # Another tab owns this target_pid; only rescue if orphaned (>3s ready) and target is alive
            if ($isReady -and ((Get-RequestAgeSeconds $reqObj $filePath) -ge 3)) {
                $claimedByOther = $false
                foreach ($ow in $others) {
                    if (($ow.agy_pid -and [int]$ow.agy_pid -eq $reqTargetPid) -or ($reqConvId -and [string]$ow.conversation_id -eq $reqConvId)) {
                        $claimedByOther = $true; break
                    }
                }
                if (-not $claimedByOther) {
                    $tp = Get-Process -Id $reqTargetPid -ErrorAction SilentlyContinue
                    if ($tp -and ($DryRun -or $tp.ProcessName -ieq $script:targetProcShort)) {
                        return @{ dispatch = $true; target_pid = $reqTargetPid; mode = 'orphan_rescue' }
                    }
                }
            }
            return $no
        }
        if ($ParentPid -gt 0) { return $no }
        $claimedByOther = $false
        foreach ($ow in $others) {
            if ($ow.agy_pid -and [int]$ow.agy_pid -eq $reqTargetPid) { $claimedByOther = $true; break }
        }
        if (-not $claimedByOther) {
            return @{ dispatch = $true; target_pid = $reqTargetPid; mode = 'standalone_pid' }
        }
        return $no
    }

    # Case 2: Request carries conversation_id without target_pid
    if ($reqConvId) {
        if ($script:myConvId) {
            if ($reqConvId -eq $script:myConvId) {
                return @{ dispatch = $true; target_pid = $script:myAgyPid; mode = 'conv_owner' }
            }
            return $no
        }
        # Standalone legacy test mode (ParentPid == 0 and no conversation bound yet)
        if ($ParentPid -le 0) {
            $claimedByOther = $false
            foreach ($ow in $others) {
                if ([string]$ow.conversation_id -eq $reqConvId) { $claimedByOther = $true; break }
            }
            if (-not $claimedByOther) {
                return @{ dispatch = $true; target_pid = $script:myAgyPid; mode = 'standalone_conv' }
            }
        }
        return $no
    }

    # Case 3: Unaddressed legacy request (no target_pid and no conversation_id): sole watchdog only
    if ($others.Count -eq 0) {
        return @{ dispatch = $true; target_pid = $script:myAgyPid; mode = 'sole_legacy' }
    }
    return $no
}

function Test-AndDispatchReadyCompact([switch]$IncludePendingForOwner) {
    $candidates = @()
    if ($CompactRequestDir -and (Test-Path $CompactRequestDir)) {
        foreach ($f in (Get-ChildItem -Path $CompactRequestDir -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
            if ($f.Name -notmatch '\.processing\.|\.tmp\.') { $candidates += $f.FullName }
        }
    }
    if ($CompactRequestFile -and (Test-Path $CompactRequestFile)) {
        $normLegacy = $CompactRequestFile.ToLowerInvariant()
        $dup = $false
        foreach ($c in $candidates) { if ($c.ToLowerInvariant() -eq $normLegacy) { $dup = $true; break } }
        if (-not $dup) { $candidates += $CompactRequestFile }
    }

    foreach ($reqPath in $candidates) {
        if (-not (Test-Path $reqPath)) { continue }
        try {
            $raw = Get-Content -Path $reqPath -Raw -Encoding UTF8 -ErrorAction Stop
            if (-not $raw) { continue }
            $reqObj = $raw | ConvertFrom-Json
            if (Test-CompactRequestExpired $reqObj $reqPath) {
                $rid = if ($reqObj.request_id) { [string]$reqObj.request_id } else { 'unknown' }
                Remove-Item -Path $reqPath -Force -ErrorAction SilentlyContinue
                Write-WatchLog ('discarded expired request ' + (Split-Path $reqPath -Leaf) + ' (req=' + $rid + ' ttl=' + $RequestTtlSeconds + 's)')
                continue
            }
            $dec = Resolve-RequestDispatch -reqObj $reqObj -filePath $reqPath -IncludePendingForOwner:$IncludePendingForOwner
            if ($dec.dispatch) {
                $rid = if ($reqObj.request_id) { [string]$reqObj.request_id } else { (Split-Path $reqPath -Leaf) }
                if (-not $script:dispatchedReqIds.ContainsKey($rid)) {
                    $script:dispatchedReqIds[$rid] = [DateTimeOffset]::UtcNow
                    Write-WatchLog ('dispatching compact request ' + (Split-Path $reqPath -Leaf) + ' (req=' + $rid + ' mode=' + $dec.mode + ' target_pid=' + $dec.target_pid + ')')
                    Dispatch-CompactWorker -RequestFilePath $reqPath -ExplicitTargetPid ([int]$dec.target_pid) -IsAlreadyIdle
                }
            }
        } catch {}
    }
}

$logOffset = (Get-Item $latest.FullName).Length
$lineCarry = ''

function Resolve-QuotaTargetPid {
    Update-MyAgyPid | Out-Null
    if ($script:myAgyPid -gt 0 -and (Get-Process -Id $script:myAgyPid -ErrorAction SilentlyContinue)) {
        return $script:myAgyPid
    }
    if ($ParentPid -le 0) {
        $allTargets = @(Get-Process -Name $script:targetProcShort -ErrorAction SilentlyContinue)
        if ($allTargets.Count -eq 1) { return [int]$allTargets[0].Id }
    }
    return 0
}

function Get-QuotaInjectorLogOverride {
    $outDir = Split-Path $OutLog -Parent
    $defDir = Split-Path (CfgVal 'watchdog' 'out_log' (Join-Path $repoRoot 'logs\agy_watchdog.log')) -Parent
    if ($outDir -and $defDir -and ($outDir -ine $defDir)) {
        return (Join-Path $outDir 'send_console_input.log')
    }
    return ''
}

function Get-OwnedQuotaTimerPath {
    if (-not $script:quotaEnabled -or -not $QuotaTimerDir -or -not (Test-Path $QuotaTimerDir)) { return '' }
    if ($script:myConvId) {
        $p = Get-QuotaTimerPath -TimerDir $QuotaTimerDir -ConvId $script:myConvId
        if (Test-Path $p) { return $p }
    }
    if ($script:myAgyPid -gt 0) {
        foreach ($f in (Get-ChildItem -Path $QuotaTimerDir -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
            try {
                $obj = Get-Content -Path $f.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
                if ($obj -and $obj.target_pid -and ([int]$obj.target_pid -eq $script:myAgyPid)) {
                    if (-not $script:myConvId -or -not $obj.conversation_id -or ([string]$obj.conversation_id -eq $script:myConvId)) {
                        return $f.FullName
                    }
                }
            } catch {}
        }
    }
    return ''
}

function Test-HasScheduledQuotaTimer {
    $tp = Get-OwnedQuotaTimerPath
    if (-not $tp) { return $false }
    try {
        $obj = Get-Content -Path $tp -Raw -Encoding UTF8 | ConvertFrom-Json
        return ($obj -and ([string]$obj.status -eq 'scheduled'))
    } catch { return $false }
}

function Cancel-OwnQuotaTimer([string]$reason) {
    $tp = Get-OwnedQuotaTimerPath
    if (-not $tp) { return }
    Remove-Item -Path $tp -Force -ErrorAction SilentlyContinue
    Write-WatchLog ('cancelled quota resume timer ' + (Split-Path $tp -Leaf) + ' (reason=' + $reason + ')')
}

function Schedule-QuotaResume([string]$triggerText, [string]$triggerSource) {
    if (-not $script:quotaEnabled) { return }
    if (-not (Get-Command Parse-QuotaResetTime -ErrorAction SilentlyContinue)) { return }
    $injectPid = Resolve-QuotaTargetPid
    $nowUtc = [DateTimeOffset]::UtcNow

    # Tier 1: Direct parse from error/log text
    $resolved = Parse-QuotaResetTime -Text $triggerText -NowUtc $nowUtc -MaxWaitMinutes $QuotaMaxWaitMinutes
    $srcLabel = if ($resolved.ok) { $triggerSource + '_' + $resolved.status } else { '' }

    # Tier 2: Official /statusline JSON telemetry cache
    if (-not $resolved.ok -and $resolved.status -ne 'exceeds_max_wait') {
        $stRes = Get-StatuslineQuotaReset -StatusDir $QuotaStatusDir -ConvId $script:myConvId -NowUtc $nowUtc -MaxWaitMinutes $QuotaMaxWaitMinutes
        if ($stRes.ok -or $stRes.status -eq 'exceeds_max_wait') {
            $resolved = $stRes
            $srcLabel = $stRes.status
        }
    }

    # Tier 3: Pure-text CONIN$/CONOUT$ probe via /usage (fallback /context)
    if (-not $resolved.ok -and $resolved.status -ne 'exceeds_max_wait' -and $injectPid -gt 0 -and $script:quotaProbeCmdList.Count -gt 0) {
        $injScript = Join-Path $scriptsRoot 'injector\send-console-input.ps1'
        $scrScript = Join-Path $scriptsRoot 'injector\read-console-screen.ps1'
        $injLog    = Get-QuotaInjectorLogOverride
        Write-WatchLog ('probing quota reset time via console commands [' + ($script:quotaProbeCmdList -join ', ') + '] pid=' + $injectPid)
        $pr = Invoke-ConsoleQuotaProbe -TargetPid $injectPid -ProbeCommands $script:quotaProbeCmdList `
            -InjectorScript $injScript -ScreenReaderScript $scrScript -CliLogPath $latest.FullName `
            -ProbeWaitMs $QuotaProbeWaitMs -MaxWaitMinutes $QuotaMaxWaitMinutes -InjectorLogFile $injLog
        if ($pr.ok -or $pr.status -eq 'exceeds_max_wait') {
            $resolved = $pr
            $srcLabel = 'console_probe(' + $pr.command + ':' + $pr.status + ')'
        }
    }

    if ($resolved.status -eq 'exceeds_max_wait') {
        Write-WatchLog ('quota reset exceeds max_wait_minutes=' + $QuotaMaxWaitMinutes + ' (likely weekly cap); skipping auto-resume timer')
        Cancel-OwnQuotaTimer 'exceeds_max_wait'
        return
    }
    if (-not $resolved.ok) {
        Write-WatchLog ('quota exhaustion detected (' + $triggerSource + ') but reset time could not be parsed; timer not scheduled')
        return
    }

    $resetAt = $resolved.reset_at.ToUniversalTime()
    $fireAt  = $resetAt.AddSeconds($QuotaBufferSeconds)
    $waitSec = [int][Math]::Max(0, [Math]::Ceiling(($fireAt - [DateTimeOffset]::UtcNow).TotalSeconds))
    $timerPath = Get-QuotaTimerPath -TimerDir $QuotaTimerDir -ConvId $script:myConvId
    $timerObj = [ordered]@{
        timer_id        = 'quota-' + (Get-Date -Format 'yyyyMMdd_HHmmss') + '-' + (Get-Random -Minimum 1000 -Maximum 9999)
        conversation_id = $script:myConvId
        target_pid      = $injectPid
        detected_at     = $nowUtc.ToString('o')
        reset_at        = $resetAt.ToString('o')
        buffer_seconds  = $QuotaBufferSeconds
        fire_at         = $fireAt.ToString('o')
        source          = $srcLabel
        resume_prompt   = $QuotaResumePrompt
        status          = 'scheduled'
    }
    Save-QuotaTimerFile -Path $timerPath -Obj $timerObj
    Write-WatchLog ('scheduled quota resume timer: conv=' + $script:myConvId + ' pid=' + $injectPid +
        ' reset_at=' + $resetAt.ToString('o') + ' buffer=' + $QuotaBufferSeconds + 's fire_at=' + $fireAt.ToString('o') +
        ' wait=' + $waitSec + 's source=' + $srcLabel)
}

function Test-AndProcessQuotaTimer {
    $tp = Get-OwnedQuotaTimerPath
    if (-not $tp) { return }
    try {
        $obj = Get-Content -Path $tp -Raw -Encoding UTF8 | ConvertFrom-Json
        if (-not $obj) { return }
        $st = [string]$obj.status
        if ($st -eq 'pending_probe') {
            $excerpt = if ($obj.error_excerpt) { [string]$obj.error_excerpt } else { '' }
            Remove-Item -Path $tp -Force -ErrorAction SilentlyContinue
            Schedule-QuotaResume -triggerText $excerpt -triggerSource 'stop_hook'
            return
        }
        if ($st -ne 'scheduled' -or -not $obj.fire_at) { return }
        $fireAt = [DateTimeOffset]::Parse([string]$obj.fire_at).ToUniversalTime()
        if ([DateTimeOffset]::UtcNow -lt $fireAt) { return }

        Remove-Item -Path $tp -Force -ErrorAction SilentlyContinue
        $resumePrompt = if ($obj.resume_prompt) { [string]$obj.resume_prompt } else { $QuotaResumePrompt }
        $injectPid = 0
        if ($obj.target_pid -and [int]$obj.target_pid -gt 0 -and (Get-Process -Id ([int]$obj.target_pid) -ErrorAction SilentlyContinue)) {
            $injectPid = [int]$obj.target_pid
        }
        if ($injectPid -le 0) { $injectPid = Resolve-QuotaTargetPid }
        if ($injectPid -le 0) {
            Write-WatchLog ('quota resume timer fired but no verified target process running; aborted timer=' + $obj.timer_id)
            return
        }
        if ($DryRun) {
            Write-WatchLog ('dry-run: quota resume timer fired; would send prompt="' + $resumePrompt + '" to pid=' + $injectPid)
            return
        }
        $injScript = Join-Path $scriptsRoot 'injector\send-console-input.ps1'
        $injLog    = Get-QuotaInjectorLogOverride
        $deliv = Invoke-QuotaResumeDelivery -TargetPid $injectPid -ResumePrompt $resumePrompt -ConvId $script:myConvId `
            -InjectorScript $injScript -CliLogPath $latest.FullName -InjectorLogFile $injLog
        Write-WatchLog ('quota resume timer fired: sent prompt="' + $resumePrompt + '" to pid=' + $injectPid +
            ' ok=' + $deliv.ok + ' exit=' + $deliv.exit_code + ' flushed_altm=' + $deliv.flushed_altm + ' timer=' + $obj.timer_id)
    } catch {}
}

function Test-AndProcessSidebarRequest {
    if (-not $SidebarRequestDir -or -not $script:myConvId) { return }
    $safeConv = Sanitize-ConvId $script:myConvId
    if (-not $safeConv) { return }
    $reqPath = Join-Path $SidebarRequestDir ($safeConv + '.json')
    if (-not (Test-Path $reqPath)) { return }
    $resPath = Join-Path $SidebarRequestDir ($safeConv + '.result.json')
    $req = $null
    try {
        $req = Get-Content -Path $reqPath -Raw -Encoding UTF8 | ConvertFrom-Json
    } catch {}
    Remove-Item -Path $reqPath -Force -ErrorAction SilentlyContinue
    if (-not $req) { return }

    $action = ([string]$req.action).Trim().ToLowerInvariant()
    if ($action -notin @('open', 'restart', 'stop')) { $action = 'open' }
    $reqId = [string]$req.request_id
    $launcher = Join-Path $scriptsRoot 'sidebar\launch-sidebar.ps1'
    $tmpDir = CfgVal 'paths' 'tmp_dir' (Join-Path $repoRoot 'tmp')
    $stName = if ($ParentPid -gt 0) { "sidebar_state_$ParentPid.json" } else { 'sidebar_state_watchdog.json' }
    $sbState = Join-Path $tmpDir $stName

    $ok = $false
    $outText = ''
    $errText = ''
    if (-not (Test-Path $launcher)) {
        $errText = 'launch-sidebar.ps1 not found'
    }
    elseif ($DryRun) {
        $ok = $true
        $outText = 'DRYRUN:' + $action
    }
    else {
        try {
            $sbParams = @{ StateFile = $sbState }
            if ($action -eq 'stop') {
                $sbParams['Stop'] = $true
            }
            else {
                $sbParams['ConversationId'] = $script:myConvId
                if ($ParentPid -gt 0) { $sbParams['ParentPid'] = $ParentPid }
                if ($action -eq 'restart') { $sbParams['Restart'] = $true }
            }
            $outText = (& $launcher @sbParams | Out-String).Trim()
            $ok = $true
        } catch {
            $errText = $_.Exception.Message
        }
    }

    Write-WatchLog ('sidebar request handled: action=' + $action + ' ok=' + $ok + ' out="' + $outText + '" err="' + $errText + '"')
    try {
        $resDir = Split-Path $resPath -Parent
        if ($resDir -and -not (Test-Path $resDir)) { New-Item -ItemType Directory -Path $resDir -Force | Out-Null }
        @{
            ok = $ok
            request_id = $reqId
            action = $action
            conversation_id = $script:myConvId
            output = $outText
            error = $errText
            watchdog_pid = $PID
            completed_at = [DateTimeOffset]::UtcNow.ToString('o')
        } | ConvertTo-Json -Depth 4 | Set-Content -Path $resPath -Encoding UTF8
    } catch {}
}

try {
while ($true) {
    # 0. Exit cleanly if parent shell vanished; refresh target PID, conversation binding, and heartbeat
    if (-not (Test-ParentAlive)) {
        Write-WatchLog ('parent pid ' + $ParentPid + ' exited; stopping watchdog')
        break
    }
    $idChanged = (Update-MyAgyPid) -or (Sync-ConvFromHookBindings)
    if ($idChanged -or (([DateTimeOffset]::UtcNow - $script:lastHeartbeatAt).TotalSeconds -ge 10)) {
        try { Write-PidHeartbeat $latest.FullName } catch {}
    }

    # 1. Check dispatch_ready compact requests, quota resume timers & interactive sidebar requests owned by this watchdog
    Test-AndDispatchReadyCompact
    Test-AndProcessQuotaTimer
    Test-AndProcessSidebarRequest

    # 2. Non-blocking tail of cli-*.log
    $newLines = @()
    try {
        $curLen = (Get-Item $latest.FullName).Length
        if ($curLen -gt $logOffset) {
            $fs = [System.IO.File]::Open($latest.FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
            try {
                $fs.Seek($logOffset, [System.IO.SeekOrigin]::Begin) | Out-Null
                $sr = New-Object System.IO.StreamReader($fs)
                $delta = $sr.ReadToEnd()
                $logOffset = $fs.Position
            }
            finally { $fs.Dispose() }
            if ($delta) {
                $combined = $lineCarry + $delta
                $parts = $combined -split "`r?`n"
                if ($combined.EndsWith("`n")) {
                    $lineCarry = ''
                    $newLines = $parts | Where-Object { $_ -ne '' }
                }
                else {
                    $lineCarry = $parts[$parts.Length - 1]
                    if ($parts.Length -gt 1) {
                        $newLines = $parts[0..($parts.Length - 2)] | Where-Object { $_ -ne '' }
                    }
                }
            }
        }
    } catch {}

    foreach ($line in $newLines) {
    $trigger = $false

    if ($line -match 'HandleUserInput called with text: "([^"]*)"') {
        $uText = $Matches[1]
        if ($uText -eq '/compact') {
            Write-WatchLog 'compact command observed in cli log'
        }
        elseif (($script:quotaProbeCmdList -contains $uText) -or ($uText -eq $QuotaResumePrompt)) {
            Write-WatchLog ('quota probe/resume input observed: ' + $uText)
        }
        elseif ($uText -ne $Prompt) {
            Write-WatchLog 'manual user input; reset auto-continue counter'
            $continues = 0
            $done = $false
            $eofSeenThisTurn = $false
            Cancel-OwnQuotaTimer 'manual_user_input'
        }
        continue
    }

    if (Test-IsNonRuntimeNoiseLine $line) {
        continue
    }

    $lineConv = Extract-ConversationIdFromLine $line
    if ($lineConv -and $lineConv -ne $script:myConvId) {
        $script:myConvId = $lineConv
        Write-WatchLog ('bound to conversation ' + $lineConv + ' (agy_pid=' + $script:myAgyPid + ')')
        try { Write-PidHeartbeat $latest.FullName } catch {}
    }

    if ($line -match 'TASK_DONE') {
        $done = $true
        Cancel-OwnQuotaTimer 'task_done'
        Write-WatchLog 'done marker seen'
    }

    # Detect genuine agent stream EOF (excluding play.googleapis.com/log and quota noise)
    if (($line -match 'stream reading error.*EOF|Run: attempt \d+ failed.*EOF') -and ($line -notmatch 'play\.googleapis\.com/log|quota')) {
        if (-not $eofSeenThisTurn) {
            $eofSeenThisTurn = $true
            Sync-ConvFromHookBindings | Out-Null
            $othersOnEof = @(Get-OtherLiveWatchdogs)
            $snap = $null
            if ($script:myConvId -or $othersOnEof.Count -eq 0) {
                $snap = Get-ContextSnapshot -convId $script:myConvId
            }
            else {
                Write-WatchLog 'stream EOF detected without bound conversation_id in multi-tab mode; skipping blind transcript lookup'
            }
            $tok = if ($snap -and $snap.ok) { [int]$snap.current_tokens } else { 0 }
            $cid = if ($script:myConvId) { $script:myConvId } elseif ($snap -and $snap.ok) { [string]$snap.conversation_id } else { '' }
            $cd  = if ($snap -and $snap.ok) { [int]$snap.cooldown_remaining_seconds } else { 0 }
            $eofTokensAtDetect = $tok
            Write-WatchLog ('stream EOF detected; conv=' + $cid + ' agy_pid=' + $script:myAgyPid + ' tokens=' + $tok + ' threshold=' + $EofCompactTokens + ' cooldown=' + $cd)

            if ($cid -or $othersOnEof.Count -eq 0) {
                $sigTarget = if ($cid -and $EofSignalDir) { Join-Path $EofSignalDir ((Sanitize-ConvId $cid) + '.json') } else { $EofSignalFile }
                $sigDir = Split-Path $sigTarget -Parent
                if (-not (Test-Path $sigDir)) { New-Item -ItemType Directory -Path $sigDir -Force | Out-Null }
                $sigObj = [ordered]@{
                    signal_id       = 'eof-' + (Get-Date -Format 'yyyyMMdd_HHmmss') + '-' + (Get-Random -Minimum 100 -Maximum 999)
                    conversation_id = $cid
                    target_pid      = $script:myAgyPid
                    current_tokens  = $tok
                    action          = if ($tok -ge $EofCompactTokens) { 'compact_then_breakdown' } else { 'breakdown_only' }
                    source          = 'watchdog'
                    detected_at     = [DateTimeOffset]::UtcNow.ToString('o')
                }
                $sigObj | ConvertTo-Json | Set-Content -Path $sigTarget -Encoding UTF8

                $reqTarget = if ($cid -and $CompactRequestDir) { Join-Path $CompactRequestDir ((Sanitize-ConvId $cid) + '.json') } else { $CompactRequestFile }
                if ($tok -ge $EofCompactTokens -and $cd -eq 0 -and -not (Test-Path $reqTarget)) {
                    $rDir = Split-Path $reqTarget -Parent
                    if (-not (Test-Path $rDir)) { New-Item -ItemType Directory -Path $rDir -Force | Out-Null }
                    $reqPayload = [ordered]@{
                        request_id      = 'eofcmp-' + (Get-Date -Format 'yyyyMMdd_HHmmss') + '-' + (Get-Random -Minimum 1000 -Maximum 9999)
                        conversation_id = $cid
                        log_file        = $latest.FullName
                        command         = '/compact'
                        resume_prompt   = $eofCompactResumePrompt
                        reason          = ('watchdog stream EOF with tokens=' + $tok)
                        current_tokens  = $tok
                        delay_seconds   = 2
                        enter_count     = 1
                        char_delay_ms   = 0
                        created_at      = [DateTimeOffset]::UtcNow.ToString('o')
                    }
                    if ($script:myAgyPid -gt 0) { $reqPayload['target_pid'] = $script:myAgyPid }
                    $reqPayload | ConvertTo-Json -Depth 4 | Set-Content -Path $reqTarget -Encoding UTF8
                    Write-WatchLog ('queued EOF compact+breakdown request: ' + $reqTarget + ' (target_pid=' + $script:myAgyPid + ')')
                }
            }
        }
    }

    if ($line -match 'Stream completed for ([^,\s]+), clearing ResponsePending') {
        $eofSeenThisTurn = $false
        Test-AndDispatchReadyCompact -IncludePendingForOwner
    }

    if ($script:quotaEnabled -and (Get-Command Test-IsQuotaExhaustedLine -ErrorAction SilentlyContinue) -and (Test-IsQuotaExhaustedLine $line)) {
        if (-not (Test-HasScheduledQuotaTimer)) {
            Write-WatchLog ('quota exhaustion detected in cli log: ' + $line)
            Schedule-QuotaResume -triggerText $line -triggerSource 'cli_log'
        }
        $eofSeenThisTurn = $false
        $currentAttempt = 0
        continue
    }

    if ($line -match 'Run: attempt (\d+) failed') {
        $currentAttempt = [int]$Matches[1]
        Write-WatchLog ('attempt ' + $currentAttempt + '/' + $Threshold)
        if ($currentAttempt -ge $Threshold) {
            $trigger = $true
        }
    }
    elseif (Test-IsTerminalFailureLine $line) {
        Write-WatchLog ('terminal failure: ' + $line)
        $trigger = $true
    }

    if ($trigger -and -not $done) {
        if (Test-HasScheduledQuotaTimer) {
            Write-WatchLog 'skipping immediate auto-continue because quota resume timer is active'
            $trigger = $false
            $currentAttempt = 0
            continue
        }
        $ownReqPath = if ($script:myConvId -and $CompactRequestDir) { Join-Path $CompactRequestDir ((Sanitize-ConvId $script:myConvId) + '.json') } else { $CompactRequestFile }
        if ($continues -ge $MaxContinues) {
            Write-WatchLog ('max auto-continues reached: ' + $continues)
        }
        elseif ($eofSeenThisTurn -and $eofTokensAtDetect -ge $EofCompactTokens -and (Test-Path $ownReqPath)) {
            Write-WatchLog ('terminal failure after EOF (>=150k); dispatching compact+breakdown worker instead of plain continue')
            Test-AndDispatchReadyCompact -IncludePendingForOwner
            $continues = $continues + 1
            $eofSeenThisTurn = $false
            $currentAttempt = 0
            Start-Sleep -Seconds $CooldownSeconds
        }
        else {
            $promptToSend = if ($eofSeenThisTurn) { $eofBreakdownPrompt } else { $Prompt }
            Update-MyAgyPid | Out-Null
            $injectPid = 0
            if ($script:myAgyPid -gt 0 -and (Get-Process -Id $script:myAgyPid -ErrorAction SilentlyContinue)) {
                $injectPid = $script:myAgyPid
            }
            elseif ($ParentPid -le 0) {
                $allTargets = @(Get-Process -Name $script:targetProcShort -ErrorAction SilentlyContinue)
                if ($allTargets.Count -eq 1) {
                    $injectPid = [int]$allTargets[0].Id
                }
                elseif ($allTargets.Count -gt 1) {
                    Write-WatchLog ('ambiguous target processes (' + $allTargets.Count + '); refusing blind auto-continue injection')
                }
            }

            if ($injectPid -le 0) {
                Write-WatchLog ('no verified target process found (parent=' + $ParentPid + ' agy_pid=' + $script:myAgyPid + ')')
            }
            elseif ($DryRun) {
                Write-WatchLog ('dry-run: would send prompt to pid ' + $injectPid + ' text="' + $promptToSend + '"')
                $continues = $continues + 1
            }
            else {
                $helper = Join-Path $scriptsRoot 'injector\send-console-input.ps1'
                if (Test-Path $helper) {
                    $b64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($promptToSend))
                    $argLine = '-NoProfile -ExecutionPolicy Bypass -File "' + $helper + '" -ProcessId ' + $injectPid + ' -TextBase64 "' + $b64 + '"'
                    Start-Process -FilePath 'powershell.exe' -ArgumentList $argLine -WindowStyle Hidden -Wait
                    $continues = $continues + 1
                    Write-WatchLog ('sent prompt to pid ' + $injectPid + ' count=' + $continues + ' eof_mode=' + $eofSeenThisTurn)
                }
                else {
                    Write-WatchLog 'send-console-input.ps1 not found'
                }
            }

            $eofSeenThisTurn = $false
            $currentAttempt = 0
            Start-Sleep -Seconds $CooldownSeconds
        }
    }
    }

    Start-Sleep -Milliseconds 400
}
}
finally {
    if ($script:wdRegFile -and (Test-Path $script:wdRegFile)) {
        Remove-Item -Path $script:wdRegFile -Force -ErrorAction SilentlyContinue
    }
    if (Test-Path $PidFile) {
        try {
            $cur = Get-Content -Path $PidFile -Raw -Encoding UTF8 | ConvertFrom-Json
            if ([int]$cur.pid -eq $PID) { Remove-Item -Path $PidFile -Force -ErrorAction SilentlyContinue }
        } catch {}
    }
}
