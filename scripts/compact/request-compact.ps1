param(
    [string]$ConversationId = '',
    [string]$Reason = 'agent requested context compaction',
    [int]$CurrentTokens = 0,
    [string]$Command = '/compact',
    [string]$ResumePrompt = '',
    [int]$DelaySeconds = 2,
    [int]$EnterCount = 1,
    [int]$CharDelayMs = 0,
    [int]$CooldownSeconds = 120,
    [int]$WaitIdleTimeoutSeconds = 25,
    [int]$TargetProcessId = 0,
    [ValidateSet('auto', 'queue', 'direct')][string]$Mode = 'auto',
    [string]$RequestFile = '',
    [string]$RequestDir = '',
    [string]$RegistryDir = '',
    [string]$LogDir = '',
    [string]$OutLog = '',
    [string]$StateFile = '',
    [switch]$AlreadyIdle,
    [switch]$Wait,
    [switch]$DryRun,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$scriptsRoot = Split-Path $PSScriptRoot -Parent
$repoRoot = Split-Path $scriptsRoot -Parent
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

function Sanitize-ConvId([string]$cid) {
    if (-not $cid) { return '' }
    return ($cid.Trim() -replace '[^0-9A-Za-z._-]+', '_')
}

if (-not $RequestDir)  { $RequestDir  = CfgVal 'compact' 'request_dir' (Join-Path $repoRoot 'tmp\compact_requests') }
if (-not $RegistryDir) { $RegistryDir = CfgVal 'watchdog' 'registry_dir' (Join-Path $repoRoot 'logs\watchdogs') }
if (-not $RequestFile) {
    if ($ConversationId) {
        $RequestFile = Join-Path $RequestDir ((Sanitize-ConvId $ConversationId) + '.json')
    }
    else {
        $RequestFile = CfgVal 'compact' 'request_file' (Join-Path $repoRoot 'tmp\compact_request.json')
    }
}
if (-not $OutLog)      { $OutLog      = CfgVal 'compact' 'out_log' (Join-Path $repoRoot 'logs\auto_compact.log') }
if (-not $StateFile)   { $StateFile   = CfgVal 'compact' 'state_file' (Join-Path $repoRoot 'logs\auto_compact_state.json') }

$reqDir = Split-Path $RequestFile -Parent
if (-not (Test-Path $reqDir)) { New-Item -ItemType Directory -Path $reqDir -Force | Out-Null }

# Resolve owning watchdog, agy_pid, and watched_log from per-session registry
$watchdogPid = 0
$resolvedTargetPid = $TargetProcessId
$regWatchedLog = ''
$nowUtc = [DateTimeOffset]::UtcNow

if ($RegistryDir -and (Test-Path $RegistryDir)) {
    $liveWatchdogs = @()
    foreach ($f in (Get-ChildItem -Path $RegistryDir -Filter 'wd_*.json' -File -ErrorAction SilentlyContinue)) {
        try {
            $info = Get-Content -Path $f.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
            if (-not $info -or -not $info.pid) { continue }
            if (-not (Get-Process -Id ([int]$info.pid) -ErrorAction SilentlyContinue)) { continue }
            if ($info.heartbeat_at) {
                $hb = [DateTimeOffset]::Parse([string]$info.heartbeat_at)
                if (($nowUtc - $hb.ToUniversalTime()).TotalSeconds -gt 45) { continue }
            }
            $liveWatchdogs += $info
        } catch {}
    }

    $matchedWd = $null
    if ($ConversationId) {
        $matchedWd = $liveWatchdogs | Where-Object { [string]$_.conversation_id -eq $ConversationId } | Select-Object -First 1
    }
    if (-not $matchedWd -and $resolvedTargetPid -gt 0) {
        $matchedWd = $liveWatchdogs | Where-Object { $_.agy_pid -and ([int]$_.agy_pid -eq $resolvedTargetPid) } | Select-Object -First 1
    }
    if (-not $matchedWd -and $liveWatchdogs.Count -eq 1 -and (-not $liveWatchdogs[0].conversation_id)) {
        $matchedWd = $liveWatchdogs[0]
    }
    if ($matchedWd) {
        $watchdogPid = [int]$matchedWd.pid
        if ($resolvedTargetPid -le 0 -and $matchedWd.agy_pid -and [int]$matchedWd.agy_pid -gt 0) {
            if (Get-Process -Id ([int]$matchedWd.agy_pid) -ErrorAction SilentlyContinue) {
                $resolvedTargetPid = [int]$matchedWd.agy_pid
            }
        }
        if ($matchedWd.watched_log -and (Test-Path ([string]$matchedWd.watched_log))) {
            $regWatchedLog = [string]$matchedWd.watched_log
        }
    }

    if ($resolvedTargetPid -le 0 -and $ConversationId) {
        $bfile = Join-Path $RegistryDir ('conv_' + (Sanitize-ConvId $ConversationId) + '.json')
        if (Test-Path $bfile) {
            try {
                $binfo = Get-Content -Path $bfile -Raw -Encoding UTF8 | ConvertFrom-Json
                if ($binfo -and $binfo.agy_pid -and [int]$binfo.agy_pid -gt 0) {
                    if (Get-Process -Id ([int]$binfo.agy_pid) -ErrorAction SilentlyContinue) {
                        $resolvedTargetPid = [int]$binfo.agy_pid
                    }
                }
            } catch {}
        }
    }
}

# Fallback to legacy watchdog.pid only when no per-session watchdog matched
if ($watchdogPid -le 0) {
    $pidFile = CfgVal 'watchdog' 'pid_file' (Join-Path $repoRoot 'logs\watchdog.pid')
    if (Test-Path $pidFile) {
        try {
            $pinfo = Get-Content -Path $pidFile -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($pinfo.pid) {
                $proc = Get-Process -Id ([int]$pinfo.pid) -ErrorAction SilentlyContinue
                $hbOk = $true
                if ($pinfo.heartbeat_at) {
                    $hb = [DateTimeOffset]::Parse([string]$pinfo.heartbeat_at)
                    $hbOk = (($nowUtc - $hb.ToUniversalTime()).TotalSeconds -le 45)
                }
                $convOk = (-not $ConversationId) -or (-not $pinfo.conversation_id) -or ([string]$pinfo.conversation_id -eq $ConversationId)
                if ($proc -and $hbOk -and $convOk) { $watchdogPid = [int]$pinfo.pid }
            }
        } catch {}
    }
}

$reqId = 'cmp-' + (Get-Date -Format 'yyyyMMdd_HHmmss') + '-' + (Get-Random -Minimum 1000 -Maximum 9999)
$brainDir = CfgVal 'antigravity' 'brain_dir' (Join-Path $env:USERPROFILE '.gemini\antigravity-cli\brain')
$transcriptPath = ''
if ($ConversationId) {
    $transcriptPath = Join-Path $brainDir ($ConversationId + '\.system_generated\logs\transcript.jsonl')
}

$effectiveLogDir = if ($LogDir) { $LogDir } else { CfgVal 'antigravity' 'cli_log_dir' (Join-Path $env:USERPROFILE '.gemini\antigravity-cli\log') }
$logFile = ''
$logOffset = -1
if ($regWatchedLog -and (Test-Path $regWatchedLog)) {
    $logItem = Get-Item $regWatchedLog -ErrorAction SilentlyContinue
    if ($logItem) {
        $logFile = $logItem.FullName
        $logOffset = [int64]$logItem.Length
    }
}
elseif (Test-Path $effectiveLogDir) {
    $latestLog = Get-ChildItem -Path $effectiveLogDir -Filter 'cli-*.log' -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($latestLog) {
        $logFile = $latestLog.FullName
        $logOffset = [int64]$latestLog.Length
    }
}

$payload = [ordered]@{
    request_id      = $reqId
    conversation_id = $ConversationId
    transcript_path = $transcriptPath
    log_file        = $logFile
    log_offset      = $logOffset
    command         = $Command
    resume_prompt   = $ResumePrompt
    reason          = $Reason
    current_tokens  = $CurrentTokens
    delay_seconds   = $DelaySeconds
    enter_count     = $EnterCount
    char_delay_ms   = $CharDelayMs
    created_at      = [DateTimeOffset]::UtcNow.ToString('o')
}
if ($resolvedTargetPid -gt 0) {
    $payload['target_pid'] = $resolvedTargetPid
}
$payload | ConvertTo-Json -Depth 4 | Set-Content -Path $RequestFile -Encoding UTF8

$dispatch = $Mode
if ($Mode -eq 'auto') {
    if ($watchdogPid -gt 0 -and $TargetProcessId -le 0 -and -not $Wait) {
        $dispatch = 'queue'
    }
    else {
        $dispatch = 'direct'
    }
}

$workerPid = 0
if ($dispatch -eq 'direct') {
    $worker = Join-Path $PSScriptRoot 'auto-compact-worker.ps1'
    if (-not (Test-Path $worker)) {
        throw ('auto-compact-worker.ps1 not found at ' + $worker)
    }
    $argsList = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass',
        '-File', $worker,
        '-RequestFile', $RequestFile,
        '-OutLog', $OutLog,
        '-StateFile', $StateFile,
        '-RegistryDir', $RegistryDir,
        '-CooldownSeconds', $CooldownSeconds,
        '-WaitIdleTimeoutSeconds', $WaitIdleTimeoutSeconds
    )
    if ($LogDir)                 { $argsList += @('-LogDir', $LogDir) }
    if ($resolvedTargetPid -gt 0) { $argsList += @('-TargetProcessId', $resolvedTargetPid) }
    if ($AlreadyIdle)            { $argsList += '-AlreadyIdle' }
    if ($DryRun)                 { $argsList += '-DryRun' }
    if ($Force)                  { $argsList += '-Force' }

    if ($Wait) {
        $wp = Start-Process -FilePath 'powershell.exe' -ArgumentList $argsList -WindowStyle Hidden -Wait -PassThru
        $workerPid = $wp.Id
    }
    else {
        $wp = Start-Process -FilePath 'powershell.exe' -ArgumentList $argsList -WindowStyle Hidden -PassThru
        $workerPid = $wp.Id
    }
}

$summary = [ordered]@{
    ok           = $true
    request_id   = $reqId
    dispatch     = $dispatch
    watchdog_pid = $watchdogPid
    target_pid   = $resolvedTargetPid
    worker_pid   = $workerPid
    request_file = $RequestFile
    command      = $Command
    dry_run      = [bool]$DryRun
}
$summary | ConvertTo-Json -Depth 3
