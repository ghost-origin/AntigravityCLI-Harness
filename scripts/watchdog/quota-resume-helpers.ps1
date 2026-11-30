# Modular helpers for 5-hour quota pause detection, pure-text reset time parsing,
# CONOUT$ Unicode text-buffer probing, and non-blocking per-conversation resume timers.

function Test-IsQuotaExhaustedLine([string]$line) {
    if (-not $line) { return $false }
    if (Get-Command Test-IsNonRuntimeNoiseLine -ErrorAction SilentlyContinue) {
        if (Test-IsNonRuntimeNoiseLine $line) { return $false }
    }
    if ($line -match '\binput_loop\.go:\d+\]|HandleUserInput called with text:') { return $false }
    # Ignore background non-turn RPC quota checks
    if ($line -match 'retrieveUserQuotaSummary|fetch_config|fetchAvailableModels|loadCodeAssist|ListExperiments') {
        return $false
    }
    if ($line -match '^I\d{4}\s' -and ($line -notmatch '\b(run|executor|cascade|conversation_manager|server|agent|stream)\w*\.go:\d+\]')) {
        return $false
    }
    return ($line -match '(?i)(RESOURCE_EXHAUSTED|QUOTA_EXHAUSTED|quota[\s_-]*exhausted|exceeded.*quota|quota.*exceeded|usage\s+limit|5[- ]?hour.*(limit|quota)|rate[\s_-]*limit.*(exceeded|reached)|HTTP\s*429|\bstatus(?:_code)?[\s:=]*429\b|\bcode\s*429\b)')
}

function Parse-QuotaResetTime {
    param(
        [string]$Text,
        [DateTimeOffset]$NowUtc = [DateTimeOffset]::UtcNow,
        [int]$MaxWaitMinutes = 360
    )
    $empty = @{ ok = $false; reset_at = [DateTimeOffset]::MinValue; status = '' }
    if (-not $Text) { return $empty }
    $maxSec = [Math]::Max(60, $MaxWaitMinutes * 60)

    function _ValidateCand([DateTimeOffset]$candUtc, [string]$tag) {
        $delta = ($candUtc - $NowUtc).TotalSeconds
        if ($delta -lt -60) { return @{ ok = $false; reset_at = [DateTimeOffset]::MinValue; status = '' } }
        if ($delta -lt 0) { $candUtc = $NowUtc }
        if ($delta -gt $maxSec) { return @{ ok = $false; reset_at = [DateTimeOffset]::MinValue; status = 'exceeds_max_wait' } }
        return @{ ok = $true; reset_at = $candUtc.ToUniversalTime(); status = $tag }
    }

    # 0. Prioritize explicit "Five Hour Limit" section (real `agy /usage` prints Weekly Limit BEFORE Five Hour Limit!)
    if ($Text -match '(?is)Five\s+Hour\s+Limit[\s\S]{0,260}?(?:refreshes?|resets?)\s+in[^\r\n\d]{0,20}(?:(?<d>\d+)\s*(?:days?|d|天)\s*)?(?:(?<h>\d+)\s*(?:hours?|hrs?|h|小时)\s*)?(?:(?<m>\d+)\s*(?:minutes?|mins?|m|分钟|分)\s*)?(?:(?<s>\d+)\s*(?:seconds?|secs?|s|秒))?') {
        $d = if ($Matches['d']) { [int]$Matches['d'] } else { 0 }
        $h = if ($Matches['h']) { [int]$Matches['h'] } else { 0 }
        $m = if ($Matches['m']) { [int]$Matches['m'] } else { 0 }
        $s = if ($Matches['s']) { [int]$Matches['s'] } else { 0 }
        $total = ($d * 86400) + ($h * 3600) + ($m * 60) + $s
        if ($total -gt 0) {
            return (_ValidateCand ($NowUtc.AddSeconds($total)) 'five_hour_relative')
        }
    }

    # 1. Explicit ISO-8601 timestamp
    if ($Text -match '(?i)(?:reset[_\s-]*time|resets?\s+at|refreshes?\s+at|until|after|retry[_\s-]*at|重置时间)?[\s:=("'']*(\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:?\d{2}))') {
        try {
            $isoStr = $Matches[1].Replace(' ', 'T')
            $dt = [DateTimeOffset]::Parse($isoStr, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind)
            $r = _ValidateCand $dt.ToUniversalTime() 'iso'
            if ($r.ok -or $r.status -eq 'exceeds_max_wait') { return $r }
        } catch {}
    }

    # 2. Explicit reset_in_seconds / retry_after
    if ($Text -match '(?i)(?:reset_in_seconds|retry[_-]?after|resetInSeconds)["''\s:=]+(\d+)') {
        $secs = [int]$Matches[1]
        return (_ValidateCand ($NowUtc.AddSeconds($secs)) 'seconds')
    }

    # 3. Relative duration across ALL matches (English & Chinese; supports "Refreshes in", "Resets in", days/hours/mins/secs)
    $relRegex = [regex]'(?i)(?:refreshes?\s+in|resets?\s+in|try\s+again\s+in|retry\s+in|available\s+in|wait|重置倒计时)[^\r\n\d]{0,20}(?:(?<d>\d+)\s*(?:days?|d|天)\s*)?(?:(?<h>\d+)\s*(?:hours?|hrs?|h|小时)\s*)?(?:(?<m>\d+)\s*(?:minutes?|mins?|m|分钟|分)\s*)?(?:(?<s>\d+)\s*(?:seconds?|secs?|s|秒))?'
    $sawExceed = $false
    foreach ($rm in $relRegex.Matches($Text)) {
        $d = if ($rm.Groups['d'].Success) { [int]$rm.Groups['d'].Value } else { 0 }
        $h = if ($rm.Groups['h'].Success) { [int]$rm.Groups['h'].Value } else { 0 }
        $m = if ($rm.Groups['m'].Success) { [int]$rm.Groups['m'].Value } else { 0 }
        $s = if ($rm.Groups['s'].Success) { [int]$rm.Groups['s'].Value } else { 0 }
        $total = ($d * 86400) + ($h * 3600) + ($m * 60) + $s
        if ($total -gt 0) {
            $r = _ValidateCand ($NowUtc.AddSeconds($total)) 'relative'
            if ($r.ok) { return $r }
            if ($r.status -eq 'exceeds_max_wait') { $sawExceed = $true }
        }
    }
    if ($sawExceed) {
        return @{ ok = $false; reset_at = [DateTimeOffset]::MinValue; status = 'exceeds_max_wait' }
    }

    # Chinese suffix form: "2小时15分钟后重置"
    if ($Text -match '(?:(?<h>\d+)\s*小时\s*)?(?:(?<m>\d+)\s*分钟?\s*)?(?:(?<s>\d+)\s*秒\s*)?后\s*(?:重置|恢复)') {
        $h = if ($Matches['h']) { [int]$Matches['h'] } else { 0 }
        $m = if ($Matches['m']) { [int]$Matches['m'] } else { 0 }
        $s = if ($Matches['s']) { [int]$Matches['s'] } else { 0 }
        $total = ($h * 3600) + ($m * 60) + $s
        if ($total -gt 0) {
            return (_ValidateCand ($NowUtc.AddSeconds($total)) 'relative')
        }
    }

    # 4. Local clock time ("resets at 04:15", "resets at 4:15 PM", "重置时间 04:15")
    if ($Text -match '(?i)(?:resets?\s+at|available\s+at|重置时间|恢复时间)[\s:：]*(\d{1,2}):(\d{2})(?::(\d{2}))?\s*(AM|PM)?') {
        $hh = [int]$Matches[1]
        $mm = [int]$Matches[2]
        $ss = if ($Matches[3]) { [int]$Matches[3] } else { 0 }
        $ampm = if ($Matches[4]) { $Matches[4].ToUpperInvariant() } else { '' }
        if ($ampm -eq 'PM' -and $hh -lt 12) { $hh += 12 }
        elseif ($ampm -eq 'AM' -and $hh -eq 12) { $hh = 0 }
        if ($hh -ge 0 -and $hh -le 23 -and $mm -ge 0 -and $mm -le 59 -and $ss -ge 0 -and $ss -le 59) {
            $localNow = $NowUtc.ToLocalTime()
            $candLocal = New-Object DateTimeOffset($localNow.Year, $localNow.Month, $localNow.Day, $hh, $mm, $ss, $localNow.Offset)
            if (($candLocal - $localNow).TotalSeconds -lt -60) {
                $candLocal = $candLocal.AddDays(1)
            }
            return (_ValidateCand $candLocal.ToUniversalTime() 'clock')
        }
    }

    return $empty
}

function Get-StatuslineQuotaReset {
    param(
        [string]$StatusDir,
        [string]$ConvId = '',
        [DateTimeOffset]$NowUtc = [DateTimeOffset]::UtcNow,
        [int]$MaxWaitMinutes = 360
    )
    $empty = @{ ok = $false; reset_at = [DateTimeOffset]::MinValue; status = '' }
    if (-not $StatusDir -or -not (Test-Path $StatusDir)) { return $empty }
    $maxSec = [Math]::Max(60, $MaxWaitMinutes * 60)

    $files = @()
    if ($ConvId) {
        $safeId = ($ConvId.Trim() -replace '[^0-9A-Za-z._-]+', '_')
        $files += (Join-Path $StatusDir ('quota_' + $safeId + '.json'))
    }
    $files += (Join-Path $StatusDir 'quota_status.json')

    foreach ($fp in $files) {
        if (-not (Test-Path $fp)) { continue }
        try {
            $data = Get-Content -Path $fp -Raw -Encoding UTF8 | ConvertFrom-Json
            if (-not $data -or -not $data.quota) { continue }
            $updatedDt = $null
            if ($data.updated_at) {
                try { $updatedDt = [DateTimeOffset]::Parse([string]$data.updated_at).ToUniversalTime() } catch { $updatedDt = $null }
                if ($updatedDt -and ($NowUtc - $updatedDt).TotalSeconds -gt 21600) { continue }
            }
            $ml = if ($data.model) { ([string]$data.model).ToLowerInvariant() } else { '' }
            $is3p = ($ml -match 'claude|gpt|o1|o3|sonnet|opus')
            $pref = if ($is3p) { @('3p-5h', 'gemini-5h', '3p-weekly', 'gemini-weekly') } else { @('gemini-5h', '3p-5h', 'gemini-weekly', '3p-weekly') }
            $allKeys = @($data.quota.PSObject.Properties | ForEach-Object { $_.Name })
            $ordered = @($pref | Where-Object { $allKeys -contains $_ }) + @($allKeys | Where-Object { $pref -notcontains $_ })

            $exhausted = @()
            foreach ($k in $ordered) {
                $b = $data.quota.$k
                if ($b -and (-not $b.disabled) -and ($null -ne $b.remaining_fraction) -and ([double]$b.remaining_fraction -le 0.001)) {
                    $exhausted += $k
                }
            }
            $pickKeys = $exhausted + @($ordered | Where-Object { $exhausted -notcontains $_ })
            foreach ($k in $pickKeys) {
                $b = $data.quota.$k
                if (-not $b -or $b.disabled) { continue }
                $cand = $null
                if ($b.reset_time) {
                    try { $cand = [DateTimeOffset]::Parse([string]$b.reset_time).ToUniversalTime() } catch { $cand = $null }
                }
                if (-not $cand -and ($null -ne $b.reset_in_seconds) -and $updatedDt) {
                    $cand = $updatedDt.AddSeconds([int]$b.reset_in_seconds)
                }
                if (-not $cand) { continue }
                $delta = ($cand - $NowUtc).TotalSeconds
                if ($delta -lt -60) { continue }
                if ($delta -gt $maxSec) {
                    return @{ ok = $false; reset_at = [DateTimeOffset]::MinValue; status = 'exceeds_max_wait' }
                }
                if ($delta -lt 0) { $cand = $NowUtc }
                return @{ ok = $true; reset_at = $cand; status = ('statusline:' + $k) }
            }
        } catch {}
    }
    return $empty
}

function Invoke-ConsoleQuotaProbe {
    param(
        [int]$TargetPid,
        [string[]]$ProbeCommands = @('/usage', '/context'),
        [string]$InjectorScript,
        [string]$ScreenReaderScript,
        [string]$CliLogPath = '',
        [int]$ProbeWaitMs = 2200,
        [int]$MaxWaitMinutes = 360,
        [string]$InjectorLogFile = ''
    )
    $empty = @{ ok = $false; reset_at = [DateTimeOffset]::MinValue; status = ''; command = '' }
    if ($TargetPid -le 0 -or -not (Test-Path $InjectorScript)) { return $empty }
    if (-not (Get-Process -Id $TargetPid -ErrorAction SilentlyContinue)) { return $empty }

    foreach ($rawCmd in $ProbeCommands) {
        $cmd = ([string]$rawCmd).Trim()
        if (-not $cmd) { continue }
        $logCursor = -1
        if ($CliLogPath -and (Test-Path $CliLogPath)) {
            try { $logCursor = [int64](Get-Item $CliLogPath -ErrorAction Stop).Length } catch { $logCursor = -1 }
        }

        $b64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($cmd))
        $injArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $InjectorScript, '-ProcessId', $TargetPid, '-TextBase64', $b64, '-EnterCount', '1')
        if ($InjectorLogFile) { $injArgs += @('-LogFile', $InjectorLogFile) }
        $ip = Start-Process -FilePath 'powershell.exe' -ArgumentList $injArgs -WindowStyle Hidden -Wait -PassThru
        if (-not $ip -or $ip.ExitCode -ne 0) { continue }

        Start-Sleep -Milliseconds ([Math]::Max(400, $ProbeWaitMs))

        $captured = ''
        if ($CliLogPath -and (Test-Path $CliLogPath) -and $logCursor -ge 0) {
            try {
                $curLen = [int64](Get-Item $CliLogPath -ErrorAction Stop).Length
                if ($curLen -gt $logCursor) {
                    $fs = [System.IO.File]::Open($CliLogPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
                    try {
                        $fs.Seek($logCursor, [System.IO.SeekOrigin]::Begin) | Out-Null
                        $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
                        $captured += ($sr.ReadToEnd() + "`n")
                    }
                    finally { $fs.Dispose() }
                }
            } catch {}
        }

        if ($ScreenReaderScript -and (Test-Path $ScreenReaderScript)) {
            try {
                $screenOut = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $ScreenReaderScript -ProcessId $TargetPid 2>$null
                if ($screenOut) { $captured += (($screenOut -join "`n") + "`n") }
            } catch {}
        }

        # Dismiss any modal overlay (/usage or /context) cleanly with Escape
        try {
            $escArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $InjectorScript, '-ProcessId', $TargetPid, '-EnterCount', '0', '-Escape')
            if ($InjectorLogFile) { $escArgs += @('-LogFile', $InjectorLogFile) }
            Start-Process -FilePath 'powershell.exe' -ArgumentList $escArgs -WindowStyle Hidden -Wait | Out-Null
        } catch {}

        $parsed = Parse-QuotaResetTime -Text $captured -NowUtc ([DateTimeOffset]::UtcNow) -MaxWaitMinutes $MaxWaitMinutes
        if ($parsed.ok -or $parsed.status -eq 'exceeds_max_wait') {
            $parsed['command'] = $cmd
            return $parsed
        }
    }
    return $empty
}

function Get-QuotaTimerPath([string]$TimerDir, [string]$ConvId) {
    $safe = if ($ConvId) { ($ConvId.Trim() -replace '[^0-9A-Za-z._-]+', '_') } else { 'default' }
    return (Join-Path $TimerDir ($safe + '.json'))
}

function Save-QuotaTimerFile([string]$Path, [hashtable]$Obj) {
    $dir = Split-Path $Path -Parent
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $tmp = $Path + '.tmp.' + $PID
    $Obj | ConvertTo-Json -Depth 4 | Set-Content -Path $tmp -Encoding UTF8
    Move-Item -Path $tmp -Destination $Path -Force
}

function Invoke-QuotaResumeDelivery {
    param(
        [int]$TargetPid,
        [string]$ResumePrompt,
        [string]$ConvId,
        [string]$InjectorScript,
        [string]$CliLogPath = '',
        [string]$InjectorLogFile = '',
        [int]$VerifyTimeoutMs = 2000
    )
    $logCursor = -1
    if ($CliLogPath -and (Test-Path $CliLogPath)) {
        try { $logCursor = [int64](Get-Item $CliLogPath -ErrorAction Stop).Length } catch { $logCursor = -1 }
    }
    $b64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($ResumePrompt))
    $injArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $InjectorScript, '-ProcessId', $TargetPid, '-TextBase64', $b64, '-EnterCount', '1')
    if ($InjectorLogFile) { $injArgs += @('-LogFile', $InjectorLogFile) }
    $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $injArgs -WindowStyle Hidden -Wait -PassThru
    if (-not $p -or $p.ExitCode -ne 0) {
        return @{ ok = $false; exit_code = if ($p) { $p.ExitCode } else { -1 }; flushed_altm = $false }
    }

    $flushedAltM = $false
    if ($CliLogPath -and (Test-Path $CliLogPath) -and $logCursor -ge 0 -and $VerifyTimeoutMs -gt 0) {
        $fwdPat = if ($ConvId) {
            '(Forwarding|Sending) user message to conversation ' + [regex]::Escape($ConvId) + '|Auto-flush: sending \d+ queued input'
        } else {
            '(Forwarding|Sending) user message to conversation |Auto-flush: sending \d+ queued input'
        }
        $seen = ''
        $delivered = $false
        $handleAt = $null
        $dl = (Get-Date).AddMilliseconds($VerifyTimeoutMs)
        while ((Get-Date) -lt $dl) {
            Start-Sleep -Milliseconds 200
            try {
                $curLen = [int64](Get-Item $CliLogPath -ErrorAction Stop).Length
                if ($curLen -gt $logCursor) {
                    $fs = [System.IO.File]::Open($CliLogPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
                    try {
                        $fs.Seek($logCursor, [System.IO.SeekOrigin]::Begin) | Out-Null
                        $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
                        $seen += $sr.ReadToEnd()
                        $logCursor = $fs.Position
                    }
                    finally { $fs.Dispose() }
                }
            } catch {}
            if ($seen -match $fwdPat) { $delivered = $true; break }
            if (-not $handleAt -and ($seen -match 'HandleUserInput called with text:')) { $handleAt = Get-Date }
            if ($handleAt -and (((Get-Date) - $handleAt).TotalMilliseconds -ge 800)) { break }
        }
        if (-not $delivered -and -not $handleAt) {
            # Swallowed by an open overlay (such as /usage) -> dismiss with Esc and re-inject once
            $escArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $InjectorScript, '-ProcessId', $TargetPid, '-EnterCount', '0', '-Escape')
            if ($InjectorLogFile) { $escArgs += @('-LogFile', $InjectorLogFile) }
            Start-Process -FilePath 'powershell.exe' -ArgumentList $escArgs -WindowStyle Hidden -Wait | Out-Null
            Start-Sleep -Milliseconds 250
            Start-Process -FilePath 'powershell.exe' -ArgumentList $injArgs -WindowStyle Hidden -Wait | Out-Null
            $dl2 = (Get-Date).AddMilliseconds($VerifyTimeoutMs)
            while ((Get-Date) -lt $dl2) {
                Start-Sleep -Milliseconds 200
                try {
                    $curLen = [int64](Get-Item $CliLogPath -ErrorAction Stop).Length
                    if ($curLen -gt $logCursor) {
                        $fs = [System.IO.File]::Open($CliLogPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
                        try {
                            $fs.Seek($logCursor, [System.IO.SeekOrigin]::Begin) | Out-Null
                            $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
                            $seen += $sr.ReadToEnd()
                            $logCursor = $fs.Position
                        }
                        finally { $fs.Dispose() }
                    }
                } catch {}
                if ($seen -match $fwdPat) { $delivered = $true; break }
                if (-not $handleAt -and ($seen -match 'HandleUserInput called with text:')) { $handleAt = Get-Date }
                if ($handleAt -and (((Get-Date) - $handleAt).TotalMilliseconds -ge 800)) { break }
            }
        }
        if (-not $delivered -and $handleAt) {
            $altArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $InjectorScript, '-ProcessId', $TargetPid, '-EnterCount', '0', '-AltKey', 'm')
            if ($InjectorLogFile) { $altArgs += @('-LogFile', $InjectorLogFile) }
            Start-Process -FilePath 'powershell.exe' -ArgumentList $altArgs -WindowStyle Hidden -Wait | Out-Null
            $flushedAltM = $true
        }
    }
    return @{ ok = $true; exit_code = 0; flushed_altm = $flushedAltM }
}
