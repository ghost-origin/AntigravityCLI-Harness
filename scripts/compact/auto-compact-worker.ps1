param(
    [string]$RequestFile = '',
    [string]$LogDir = '',
    [string]$OutLog = '',
    [string]$StateFile = '',
    [string]$RegistryDir = '',
    [string]$TargetProcessName = 'agy',
    [int]$CooldownSeconds = 120,
    [int]$WaitIdleTimeoutSeconds = 25,
    [int]$ResumeWaitTimeoutSeconds = 90,
    [int]$ResumeSettleMs = 2000,
    [int]$ResumeVerifyTimeoutMs = 2500,
    [int]$ResumeAltMMaxAttempts = 2,
    [int]$TargetProcessId = 0,
    [switch]$AlreadyIdle,
    [switch]$DryRun,
    [switch]$Force
)

$ErrorActionPreference = 'Continue'
$scriptsRoot = Split-Path $PSScriptRoot -Parent
$repoRoot = Split-Path $scriptsRoot -Parent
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

if (-not $RequestFile) { $RequestFile = CfgVal 'compact' 'request_file' (Join-Path $repoRoot 'tmp\compact_request.json') }
if (-not $LogDir)      { $LogDir      = CfgVal 'antigravity' 'cli_log_dir' (Join-Path $env:USERPROFILE '.gemini\antigravity-cli\log') }
if (-not $OutLog)      { $OutLog      = CfgVal 'compact' 'out_log' (Join-Path $repoRoot 'logs\auto_compact.log') }
if (-not $StateFile)   { $StateFile   = CfgVal 'compact' 'state_file' (Join-Path $repoRoot 'logs\auto_compact_state.json') }
if (-not $RegistryDir) { $RegistryDir = CfgVal 'watchdog' 'registry_dir' (Join-Path $repoRoot 'logs\watchdogs') }

function Sanitize-ConvId([string]$cid) {
    if (-not $cid) { return '' }
    return ($cid.Trim() -replace '[^0-9A-Za-z._-]+', '_')
}

function Test-ProcMatchesTarget([int]$procId, [string]$expectedName) {
    if ($procId -le 0) { return $false }
    $p = Get-Process -Id $procId -ErrorAction SilentlyContinue
    if (-not $p) { return $false }
    if (-not $expectedName) { return $true }
    return ($p.ProcessName -ieq $expectedName)
}

function Resolve-SessionFromRegistry([string]$cid, [string]$expectedName) {
    $res = @{ agy_pid = 0; watched_log = ''; other_conv_for_pid = @{} }
    if (-not $RegistryDir -or -not (Test-Path $RegistryDir)) { return $res }
    $nowUtc = [DateTimeOffset]::UtcNow

    foreach ($f in (Get-ChildItem -Path $RegistryDir -Filter 'wd_*.json' -File -ErrorAction SilentlyContinue)) {
        try {
            $info = Get-Content -Path $f.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
            if (-not $info -or -not $info.pid) { continue }
            if (-not (Get-Process -Id ([int]$info.pid) -ErrorAction SilentlyContinue)) { continue }
            if ($info.heartbeat_at) {
                $hb = [DateTimeOffset]::Parse([string]$info.heartbeat_at)
                if (($nowUtc - $hb.ToUniversalTime()).TotalSeconds -gt 60) { continue }
            }
            $infoAgy = if ($info.agy_pid) { [int]$info.agy_pid } else { 0 }
            $infoConv = if ($info.conversation_id) { [string]$info.conversation_id } else { '' }
            if ($infoAgy -gt 0 -and $infoConv) {
                $res.other_conv_for_pid[$infoAgy] = $infoConv
            }
            if ($cid -and $infoConv -eq $cid) {
                if ($info.watched_log -and -not $res.watched_log) { $res.watched_log = [string]$info.watched_log }
                if ($infoAgy -gt 0 -and (Test-ProcMatchesTarget $infoAgy $expectedName)) {
                    $res.agy_pid = $infoAgy
                }
            }
        } catch {}
    }

    if ($cid -and $res.agy_pid -le 0) {
        $bf = Join-Path $RegistryDir ('conv_' + (Sanitize-ConvId $cid) + '.json')
        if (Test-Path $bf) {
            try {
                $binfo = Get-Content -Path $bf -Raw -Encoding UTF8 | ConvertFrom-Json
                $bpid = if ($binfo -and $binfo.agy_pid) { [int]$binfo.agy_pid } else { 0 }
                if ($bpid -gt 0 -and (Test-ProcMatchesTarget $bpid $expectedName)) {
                    $res.agy_pid = $bpid
                }
            } catch {}
        }
    }
    return $res
}

function Write-CompactLog([string]$msg) {
    $line = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + ' ' + $msg
    $dir = Split-Path $OutLog -Parent
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    Add-Content -Path $OutLog -Value $line -Encoding UTF8
    Write-Output $line
}

function Get-PostCheckpointState([string]$transcriptPath) {
    $res = @{
        checkpoint_count   = 0
        has_planner        = $false
        has_user_input     = $false
        has_tool_step      = $false
        has_eof_step2_hook = $false
        user_input_count   = 0
        planner_count      = 0
        any_active         = $false
    }
    if (-not $transcriptPath -or -not (Test-Path $transcriptPath)) { return $res }
    try {
        $lines = New-Object System.Collections.Generic.List[string]
        $fs = [System.IO.File]::Open($transcriptPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
            while (-not $sr.EndOfStream) {
                $lines.Add($sr.ReadLine())
            }
        }
        finally { $fs.Dispose() }

        $lastCpIdx = -1
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match '"type"\s*:\s*"CHECKPOINT"') {
                $res.checkpoint_count++
                $lastCpIdx = $i
            }
        }
        if ($lastCpIdx -ge 0) {
            for ($i = $lastCpIdx + 1; $i -lt $lines.Count; $i++) {
                $ln = $lines[$i]
                if ($ln -match '"type"\s*:\s*"PLANNER_RESPONSE"') {
                    $res.has_planner = $true
                    $res.planner_count++
                }
                elseif ($ln -match '"type"\s*:\s*"USER_INPUT"') {
                    $res.has_user_input = $true
                    $res.user_input_count++
                }
                elseif ($ln -match '"type"\s*:\s*"GENERIC"') {
                    $res.has_tool_step = $true
                }
                elseif ($ln -match '"type"\s*:\s*"SYSTEM_MESSAGE"' -and $ln -match '\[EOF RECOVERY - STEP 2\]') {
                    $res.has_eof_step2_hook = $true
                }
            }
            $res.any_active = ($res.has_planner -or $res.has_user_input -or $res.has_tool_step -or $res.has_eof_step2_hook)
        }
    } catch {}
    return $res
}

function Get-CheckpointCount([string]$transcriptPath) {
    return (Get-PostCheckpointState $transcriptPath).checkpoint_count
}

function Read-LogDelta([string]$logPath, [ref]$offsetRef) {
    if (-not $logPath -or -not (Test-Path $logPath) -or $offsetRef.Value -lt 0) { return '' }
    try {
        $curLen = [int64](Get-Item $logPath -ErrorAction Stop).Length
        if ($curLen -le $offsetRef.Value) { return '' }
        $fs = [System.IO.File]::Open($logPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            $fs.Seek($offsetRef.Value, [System.IO.SeekOrigin]::Begin) | Out-Null
            $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
            $delta = $sr.ReadToEnd()
            $offsetRef.Value = $fs.Position
            return $delta
        }
        finally { $fs.Dispose() }
    } catch { return '' }
}

if (-not (Test-Path $RequestFile)) {
    Write-CompactLog ('no pending request file: ' + $RequestFile)
    exit 0
}

# Atomically claim request file so watchdog and worker never double-fire
$claimFile = $RequestFile + '.processing.' + $PID
try {
    Move-Item -Path $RequestFile -Destination $claimFile -Force -ErrorAction Stop
}
catch {
    Write-CompactLog ('request already claimed by another worker: ' + $_.Exception.Message)
    exit 0
}

$req = $null
try {
    $raw = Get-Content -Path $claimFile -Raw -Encoding UTF8
    $req = $raw | ConvertFrom-Json
}
catch {
    Write-CompactLog ('invalid request json: ' + $_.Exception.Message)
    Remove-Item -Path $claimFile -Force -ErrorAction SilentlyContinue
    exit 1
}
Remove-Item -Path $claimFile -Force -ErrorAction SilentlyContinue

$reqId      = if ($req.request_id)      { [string]$req.request_id }      else { 'req-' + (Get-Date -Format 'yyyyMMdd_HHmmss') }
$convId     = if ($req.conversation_id) { [string]$req.conversation_id } else { '' }
$cmdText    = if ($req.command)         { [string]$req.command }         else { '/compact' }
$resumeText = if ($req.resume_prompt)   { [string]$req.resume_prompt }   else { '' }
$delaySec   = if ($null -ne $req.delay_seconds) { [int]$req.delay_seconds } else { 2 }
$enterCount = if ($null -ne $req.enter_count)   { [int]$req.enter_count }   else { 1 }
$charDelay  = if ($null -ne $req.char_delay_ms) { [int]$req.char_delay_ms } else { 0 }
$transcript = if ($req.transcript_path) { [string]$req.transcript_path } else { '' }
$brainDir = CfgVal 'antigravity' 'brain_dir' (Join-Path $env:USERPROFILE '.gemini\antigravity-cli\brain')
if (-not $transcript -and $convId) {
    $transcript = Join-Path $brainDir ($convId + '\.system_generated\logs\transcript.jsonl')
}

$regSession = Resolve-SessionFromRegistry -cid $convId -expectedName $TargetProcessName

# Per-conversation cooldown check (with legacy flat-state fallback)
if (-not $Force -and (Test-Path $StateFile)) {
    try {
        $st = Get-Content -Path $StateFile -Raw -Encoding UTF8 | ConvertFrom-Json
        $lastTsStr = ''
        if ($st.conversations) {
            if ($convId -and $st.conversations.PSObject.Properties[$convId]) {
                $lastTsStr = [string]$st.conversations.$convId.last_compact_at
            }
            elseif (-not $convId -and $st.last_compact_at) {
                $lastTsStr = [string]$st.last_compact_at
            }
        }
        elseif ($st.last_compact_at) {
            $stConv = if ($st.last_conversation_id) { [string]$st.last_conversation_id } else { '' }
            if (-not $convId -or -not $stConv -or $stConv -eq $convId) {
                $lastTsStr = [string]$st.last_compact_at
            }
        }
        if ($lastTsStr) {
            $lastDt = [DateTimeOffset]::Parse($lastTsStr)
            $elapsed = ([DateTimeOffset]::UtcNow - $lastDt.ToUniversalTime()).TotalSeconds
            if ($elapsed -lt $CooldownSeconds) {
                $rem = [int][Math]::Ceiling($CooldownSeconds - $elapsed)
                Write-CompactLog ('skipped req=' + $reqId + ' conv=' + $convId + ' reason=cooldown remaining=' + $rem + 's')
                exit 0
            }
        }
    } catch {}
}

# Wait until CLI turn finishes (ResponsePending cleared), unless already idle or custom target PID
if (-not $AlreadyIdle -and $TargetProcessId -le 0 -and (Test-Path $LogDir)) {
    $latestLog = $null
    if ($req.log_file -and (Test-Path ([string]$req.log_file))) {
        $latestLog = Get-Item ([string]$req.log_file) -ErrorAction SilentlyContinue
    }
    if (-not $latestLog -and $regSession.watched_log -and (Test-Path $regSession.watched_log)) {
        $latestLog = Get-Item $regSession.watched_log -ErrorAction SilentlyContinue
    }
    if (-not $latestLog) {
        $latestLog = Get-ChildItem -Path $LogDir -Filter 'cli-*.log' -File -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
    }
    if ($latestLog) {
        $curItemLen = (Get-Item $latestLog.FullName).Length
        if ($null -ne $req.log_offset -and [int64]$req.log_offset -ge 0 -and [int64]$req.log_offset -le $curItemLen) {
            $baselineLen = [int64]$req.log_offset
        }
        else {
            $baselineLen = $curItemLen
        }
        $deadline = (Get-Date).AddSeconds($WaitIdleTimeoutSeconds)
        $pattern = if ($convId) { 'Stream completed for ' + [regex]::Escape($convId) + ', clearing ResponsePending' } else { 'Stream completed for .*, clearing ResponsePending' }
        $idleSeen = $false
        while ((Get-Date) -lt $deadline) {
            try {
                $curLen = (Get-Item $latestLog.FullName).Length
                if ($curLen -gt $baselineLen) {
                    $fs = [System.IO.File]::Open($latestLog.FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
                    try {
                        $fs.Seek($baselineLen, [System.IO.SeekOrigin]::Begin) | Out-Null
                        $sr = New-Object System.IO.StreamReader($fs)
                        $delta = $sr.ReadToEnd()
                        $baselineLen = $fs.Position
                    }
                    finally { $fs.Dispose() }
                    if ($delta -match $pattern) {
                        $idleSeen = $true
                        Write-CompactLog ('idle detected in ' + $latestLog.Name + ' for req=' + $reqId)
                        break
                    }
                }
            } catch {}
            Start-Sleep -Milliseconds 400
        }
        if (-not $idleSeen) {
            Write-CompactLog ('idle wait timed out after ' + $WaitIdleTimeoutSeconds + 's; proceeding req=' + $reqId)
        }
    }
}

if ($delaySec -gt 0) { Start-Sleep -Seconds $delaySec }

# Resolve target process strictly for this conversation (fail closed when ambiguous across multiple tabs)
$pidToUse = $TargetProcessId
$pidSource = if ($pidToUse -gt 0) { 'param' } else { '' }

if ($pidToUse -gt 0 -and -not $DryRun) {
    if (-not (Get-Process -Id $pidToUse -ErrorAction SilentlyContinue)) {
        Write-CompactLog ('aborted req=' + $reqId + ' conv=' + $convId + ' reason=target_pid_not_running pid=' + $pidToUse)
        exit 1
    }
}

if ($pidToUse -le 0 -and $req.target_pid) {
    $reqPid = 0
    try { $reqPid = [int]$req.target_pid } catch { $reqPid = 0 }
    if ($reqPid -gt 0) {
        if ($DryRun -or (Test-ProcMatchesTarget $reqPid $TargetProcessName)) {
            $pidToUse = $reqPid
            $pidSource = 'request_target_pid'
        }
        else {
            Write-CompactLog ('ignored stale req.target_pid=' + $reqPid + ' for req=' + $reqId)
        }
    }
}

if ($pidToUse -le 0 -and $convId) {
    # Re-query registry right before injection in case binding updated while waiting for idle
    $regSession = Resolve-SessionFromRegistry -cid $convId -expectedName $TargetProcessName
    if ($regSession.agy_pid -gt 0) {
        $pidToUse = [int]$regSession.agy_pid
        $pidSource = 'registry'
    }
}

if ($pidToUse -le 0 -and $convId) {
    # Best-effort command-line match for agy.exe -r <convId>
    try {
        $exeFilter = "Name='" + $TargetProcessName + ".exe'"
        $cimMatches = @(Get-CimInstance Win32_Process -Filter $exeFilter -ErrorAction Stop |
            Where-Object { $_.CommandLine -and $_.CommandLine.IndexOf($convId, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 })
        if ($cimMatches.Count -eq 1) {
            $pidToUse = [int]$cimMatches[0].ProcessId
            $pidSource = 'cmdline'
        }
    } catch {}
}

if ($pidToUse -le 0) {
    $procs = @(Get-Process -Name $TargetProcessName -ErrorAction SilentlyContinue)
    if ($procs.Count -eq 0) {
        Write-CompactLog ('aborted req=' + $reqId + ' conv=' + $convId + ' reason=no_agy_process')
        exit 1
    }
    elseif ($procs.Count -eq 1) {
        $solePid = [int]$procs[0].Id
        if ($convId -and $regSession.other_conv_for_pid.ContainsKey($solePid) -and ($regSession.other_conv_for_pid[$solePid] -ne $convId)) {
            Write-CompactLog ('aborted req=' + $reqId + ' conv=' + $convId + ' reason=target_process_conversation_mismatch pid=' + $solePid + ' owner_conv=' + $regSession.other_conv_for_pid[$solePid])
            exit 1
        }
        $pidToUse = $solePid
        $pidSource = 'sole_process'
    }
    else {
        Write-CompactLog ('aborted req=' + $reqId + ' conv=' + $convId + ' reason=ambiguous_target_process count=' + $procs.Count)
        exit 1
    }
}

$beforeCp = Get-CheckpointCount $transcript

function Invoke-ConsoleInjector([int]$targetPid, [string]$textValue, [int]$enters, [int]$cDelay, [string]$altKey = '', [switch]$Escape) {
    $injector = CfgVal 'compact' 'injector_script' (Join-Path $scriptsRoot 'injector\send-console-input.ps1')
    if (-not (Test-Path $injector)) {
        return $null
    }
    $argStr = '-NoProfile -ExecutionPolicy Bypass -File "' + $injector + '" -ProcessId ' + $targetPid +
        ' -EnterCount ' + $enters + ' -CharDelayMs ' + $cDelay
    $outLogDir = Split-Path $OutLog -Parent
    $defaultLogDir = Split-Path (CfgVal 'compact' 'out_log' (Join-Path $repoRoot 'logs\auto_compact.log')) -Parent
    if ($outLogDir -and $defaultLogDir -and ($outLogDir -ine $defaultLogDir)) {
        $argStr += ' -LogFile "' + (Join-Path $outLogDir 'send_console_input.log') + '"'
    }
    if ($textValue) {
        $b64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($textValue))
        $argStr += ' -TextBase64 "' + $b64 + '"'
    }
    if ($altKey) {
        $argStr += ' -AltKey "' + $altKey + '"'
    }
    if ($Escape) {
        $argStr += ' -Escape'
    }
    return (Start-Process -FilePath 'powershell.exe' -ArgumentList $argStr -WindowStyle Hidden -Wait -PassThru)
}

if ($DryRun) {
    Write-CompactLog ('dry-run: would inject cmd="' + $cmdText + '" enters=' + $enterCount + ' pid=' + $pidToUse + ' source=' + $pidSource + ' conv=' + $convId + ' req=' + $reqId + ' resume="' + $resumeText + '"')
}
else {
    $cmdLogPath = ''
    if ($req.log_file -and (Test-Path ([string]$req.log_file))) {
        $cmdLogPath = [string]$req.log_file
    }
    elseif ($regSession.watched_log -and (Test-Path $regSession.watched_log)) {
        $cmdLogPath = [string]$regSession.watched_log
    }
    $cmdLogCursor = if ($cmdLogPath) { [int64](Get-Item $cmdLogPath -ErrorAction SilentlyContinue).Length } else { -1 }

    $p = Invoke-ConsoleInjector -targetPid $pidToUse -textValue $cmdText -enters $enterCount -cDelay $charDelay
    if (-not $p) {
        Write-CompactLog ('aborted req=' + $reqId + ' reason=injector_not_found')
        exit 1
    }
    Write-CompactLog ('injected cmd="' + $cmdText + '" enters=' + $enterCount + ' pid=' + $pidToUse + ' source=' + $pidSource + ' conv=' + $convId + ' exit=' + $p.ExitCode + ' req=' + $reqId)
    if ($p.ExitCode -ne 0) {
        Write-CompactLog ('aborted post-inject steps req=' + $reqId + ' reason=injector_failed exit=' + $p.ExitCode)
        exit 1
    }

    # Verify CLI accepted the command; if swallowed by an open overlay (e.g. /usage, /context), send Esc and retry
    if ($cmdLogPath -and $cmdLogCursor -ge 0) {
        $cmdAcceptPat = 'HandleUserInput called with text:|(Forwarding|Sending) user message to conversation '
        $cmdSeen = ''
        $cmdAccepted = $false
        $waitAccept = {
            param([int]$ms)
            $dl = (Get-Date).AddMilliseconds($ms)
            while ((Get-Date) -lt $dl) {
                if (-not (Get-Process -Id $pidToUse -ErrorAction SilentlyContinue)) { return $true }
                $cmdSeen += Read-LogDelta -logPath $cmdLogPath -offsetRef ([ref]$cmdLogCursor)
                if ($cmdSeen -match $cmdAcceptPat) { return $true }
                if ((Get-CheckpointCount $transcript) -gt $beforeCp) { return $true }
                Start-Sleep -Milliseconds 180
            }
            return $false
        }
        $cmdAccepted = & $waitAccept 1400
        if (-not $cmdAccepted) {
            for ($escAttempt = 1; $escAttempt -le 2; $escAttempt++) {
                if (-not (Get-Process -Id $pidToUse -ErrorAction SilentlyContinue)) { $cmdAccepted = $true; break }
                Write-CompactLog ('cmd="' + $cmdText + '" not acknowledged in cli log (possible open overlay such as /usage); sending Esc and retrying attempt=' + $escAttempt + '/2 pid=' + $pidToUse + ' req=' + $reqId)
                Invoke-ConsoleInjector -targetPid $pidToUse -textValue '' -enters 0 -cDelay 0 -Escape | Out-Null
                Start-Sleep -Milliseconds 250
                $rpCmd = Invoke-ConsoleInjector -targetPid $pidToUse -textValue $cmdText -enters $enterCount -cDelay $charDelay
                if ($rpCmd -and $rpCmd.ExitCode -eq 0) {
                    $cmdAccepted = & $waitAccept 1500
                    if ($cmdAccepted) {
                        Write-CompactLog ('cmd="' + $cmdText + '" accepted after Esc overlay dismissal attempt=' + $escAttempt + ' pid=' + $pidToUse + ' req=' + $reqId)
                        break
                    }
                }
            }
            if (-not $cmdAccepted) {
                Write-CompactLog ('cmd="' + $cmdText + '" still unacknowledged in cli log after Esc retries pid=' + $pidToUse + ' req=' + $reqId)
            }
        }
    }
}

# Persist per-conversation state (avoid polluting default state during DryRun unless custom StateFile was provided)
$defaultState = CfgVal 'compact' 'state_file' (Join-Path $repoRoot 'logs\auto_compact_state.json')
if (-not $DryRun -or ($StateFile -ne $defaultState)) {
    $stDir = Split-Path $StateFile -Parent
    if (-not (Test-Path $stDir)) { New-Item -ItemType Directory -Path $stDir -Force | Out-Null }
    $nowIso = [DateTimeOffset]::UtcNow.ToString('o')
    $convsMap = @{}
    if (Test-Path $StateFile) {
        try {
            $prevSt = Get-Content -Path $StateFile -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($prevSt -and $prevSt.conversations) {
                foreach ($prop in $prevSt.conversations.PSObject.Properties) {
                    $convsMap[$prop.Name] = $prop.Value
                }
            }
        } catch {}
    }
    $entryObj = [ordered]@{
        last_compact_at = $nowIso
        last_request_id = $reqId
        last_pid        = $pidToUse
        last_command    = $cmdText
        dry_run         = [bool]$DryRun
    }
    if ($convId) {
        $convsMap[$convId] = $entryObj
    }
    $stObj = [ordered]@{
        last_compact_at      = $nowIso
        last_conversation_id = $convId
        last_request_id      = $reqId
        last_pid             = $pidToUse
        last_command         = $cmdText
        dry_run              = [bool]$DryRun
        conversations        = $convsMap
    }
    $tmpSt = $StateFile + '.tmp.' + $PID
    $stObj | ConvertTo-Json -Depth 5 | Set-Content -Path $tmpSt -Encoding UTF8
    Move-Item -Path $tmpSt -Destination $StateFile -Force
}

# Optional auto-resume after CHECKPOINT appears in transcript.jsonl
if ($resumeText -and -not $DryRun) {
    $deadline = (Get-Date).AddSeconds($ResumeWaitTimeoutSeconds)
    $cpPollMs = if ($ResumeWaitTimeoutSeconds -le 15) { 300 } else { 1500 }
    $cpDone = $false
    while ((Get-Date) -lt $deadline) {
        if ((Get-CheckpointCount $transcript) -gt $beforeCp) {
            $cpDone = $true
            break
        }
        Start-Sleep -Milliseconds $cpPollMs
    }
    if ($cpDone) {
        if ($ResumeSettleMs -gt 0) { Start-Sleep -Milliseconds $ResumeSettleMs }
        $postCp = Get-PostCheckpointState $transcript

        $isAutoEofResume = ($reqId -match '^(eofcmp|hookcmp)-') -or ($resumeText -match '^EOF recovery:')
        $skipIfActive = $isAutoEofResume
        if ($null -ne $req.skip_resume_if_active) {
            $skipIfActive = [bool]$req.skip_resume_if_active
        }

        if ($skipIfActive -and $postCp.any_active) {
            Write-CompactLog ('auto-resume skipped: conversation already active after CHECKPOINT (user_inputs=' +
                $postCp.user_input_count + ' planners=' + $postCp.planner_count + ' eof_hook=' +
                $postCp.has_eof_step2_hook + ') pid=' + $pidToUse + ' req=' + $reqId)
        }
        else {
            $resumeLogPath = ''
            if ($req.log_file -and (Test-Path ([string]$req.log_file))) {
                $resumeLogPath = [string]$req.log_file
            }
            elseif ($regSession.watched_log -and (Test-Path $regSession.watched_log)) {
                $resumeLogPath = [string]$regSession.watched_log
            }
            $logCursor = if ($resumeLogPath) { [int64](Get-Item $resumeLogPath -ErrorAction SilentlyContinue).Length } else { -1 }
            $preUserInputs = $postCp.user_input_count
            $prePlanners = $postCp.planner_count

            $rp = Invoke-ConsoleInjector -targetPid $pidToUse -textValue $resumeText -enters 1 -cDelay 0
            $rExit = if ($rp) { $rp.ExitCode } else { -1 }
            Write-CompactLog ('auto-resumed prompt="' + $resumeText + '" pid=' + $pidToUse + ' exit=' + $rExit + ' req=' + $reqId)

            if ($rExit -eq 0 -and $ResumeVerifyTimeoutMs -gt 0 -and $ResumeAltMMaxAttempts -gt 0) {
                $fwdPattern = if ($convId) {
                    '(Forwarding|Sending) user message to conversation ' + [regex]::Escape($convId) + '|Auto-flush: sending \d+ queued input'
                } else {
                    '(Forwarding|Sending) user message to conversation |Auto-flush: sending \d+ queued input'
                }
                $seenLog = ''
                $delivered = $false
                $handleSeenAt = $null
                $verifyDeadline = (Get-Date).AddMilliseconds($ResumeVerifyTimeoutMs)
                $queueHoldMs = [Math]::Min(900, [Math]::Max(300, [int]($ResumeVerifyTimeoutMs / 2)))

                while ((Get-Date) -lt $verifyDeadline) {
                    Start-Sleep -Milliseconds 200
                    if ($resumeLogPath) {
                        $seenLog += Read-LogDelta -logPath $resumeLogPath -offsetRef ([ref]$logCursor)
                        if ($seenLog -match $fwdPattern) {
                            $delivered = $true
                            break
                        }
                        if (-not $handleSeenAt -and ($seenLog -match 'HandleUserInput called with text:')) {
                            $handleSeenAt = Get-Date
                        }
                    }
                    $curPost = Get-PostCheckpointState $transcript
                    if ($curPost.user_input_count -gt $preUserInputs) {
                        $delivered = $true
                        break
                    }
                    if ($handleSeenAt -and (((Get-Date) - $handleSeenAt).TotalMilliseconds -ge $queueHoldMs)) {
                        break
                    }
                }

                if ($delivered) {
                    Write-CompactLog ('auto-resume delivery confirmed (immediate) pid=' + $pidToUse + ' req=' + $reqId)
                }
                else {
                    $curPost = Get-PostCheckpointState $transcript
                    $queueReason = ''
                    if ($handleSeenAt) {
                        $queueReason = 'queued_in_cli_log'
                    }
                    elseif (-not $resumeLogPath -and $transcript -and (Test-Path $transcript) -and
                            $curPost.user_input_count -le $preUserInputs -and $curPost.planner_count -le $prePlanners) {
                        $queueReason = 'no_transcript_progress'
                    }

                    if ($queueReason) {
                        $flushed = $false
                        for ($attempt = 1; $attempt -le $ResumeAltMMaxAttempts; $attempt++) {
                            $ap = Invoke-ConsoleInjector -targetPid $pidToUse -textValue '' -enters 0 -cDelay 0 -altKey 'm'
                            $aExit = if ($ap) { $ap.ExitCode } else { -1 }
                            Write-CompactLog ('auto-resume queued (' + $queueReason + '); sent Alt+M immediate-flush attempt=' +
                                $attempt + '/' + $ResumeAltMMaxAttempts + ' pid=' + $pidToUse + ' exit=' + $aExit + ' req=' + $reqId)
                            $flushWaitDeadline = (Get-Date).AddMilliseconds([Math]::Max(1200, $ResumeVerifyTimeoutMs))
                            while ((Get-Date) -lt $flushWaitDeadline) {
                                Start-Sleep -Milliseconds 200
                                if ($resumeLogPath) {
                                    $seenLog += Read-LogDelta -logPath $resumeLogPath -offsetRef ([ref]$logCursor)
                                    if ($seenLog -match $fwdPattern) {
                                        $flushed = $true
                                        break
                                    }
                                }
                                $curPost = Get-PostCheckpointState $transcript
                                if ($curPost.user_input_count -gt $preUserInputs) {
                                    $flushed = $true
                                    break
                                }
                            }
                            if ($flushed) {
                                Write-CompactLog ('auto-resume flushed immediately via Alt+M attempt=' + $attempt + ' pid=' + $pidToUse + ' req=' + $reqId)
                                break
                            }
                        }
                        if (-not $flushed) {
                            Write-CompactLog ('auto-resume Alt+M flush unconfirmed after ' + $ResumeAltMMaxAttempts + ' attempts pid=' + $pidToUse + ' req=' + $reqId)
                        }
                    }
                }
            }
        }
    }
    else {
        Write-CompactLog ('auto-resume skipped: CHECKPOINT not observed within ' + $ResumeWaitTimeoutSeconds + 's req=' + $reqId)
    }
}
