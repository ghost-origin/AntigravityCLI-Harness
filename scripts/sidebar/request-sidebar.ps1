param(
    [ValidateSet('open', 'restart', 'stop')]
    [string]$Action = 'open',
    [string]$ConversationId = '',
    [int]$TimeoutSeconds = 12
)

$ErrorActionPreference = 'Stop'
$sidebarDir = $PSScriptRoot
$repoRoot = Split-Path (Split-Path $sidebarDir -Parent) -Parent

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

$reqDir = CfgVal 'sidebar' 'request_dir' (Join-Path $repoRoot 'tmp\sidebar_requests')
$regDir = CfgVal 'watchdog' 'registry_dir' (Join-Path $repoRoot 'logs\watchdogs')

function Find-LiveWatchdogForConv([string]$ConvId) {
    if (-not $ConvId -or -not (Test-Path $regDir)) { return $null }
    $nowUtc = [DateTimeOffset]::UtcNow
    $files = @(Get-ChildItem -Path $regDir -Filter 'wd_*.json' -ErrorAction SilentlyContinue | Sort-Object LastWriteTimeUtc -Descending)
    foreach ($f in $files) {
        try {
            $obj = Get-Content -Path $f.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
            if ([string]$obj.conversation_id -ne $ConvId) { continue }
            $wpid = [int]($obj.pid)
            if ($wpid -gt 0 -and (Get-Process -Id $wpid -ErrorAction SilentlyContinue)) {
                return $obj
            }
            $hbFresh = $false
            if ($obj.heartbeat_at) {
                try {
                    $hb = [DateTimeOffset]::Parse([string]$obj.heartbeat_at)
                    if (($nowUtc - $hb).TotalSeconds -le 45) { $hbFresh = $true }
                } catch {}
            }
            if (-not $hbFresh -and (($nowUtc.UtcDateTime - $f.LastWriteTimeUtc).TotalSeconds -le 45)) {
                $hbFresh = $true
            }
            if ($hbFresh) {
                return $obj
            }
        } catch {}
    }
    return $null
}

$safeConv = ($ConversationId -replace '[^0-9a-zA-Z_-]', '')
$wd = Find-LiveWatchdogForConv $ConversationId

if ($wd -and $safeConv) {
    if (-not (Test-Path $reqDir)) {
        New-Item -ItemType Directory -Path $reqDir -Force | Out-Null
    }
    $reqId = 'sb-' + [Guid]::NewGuid().ToString('N').Substring(0, 12)
    $reqPath = Join-Path $reqDir ($safeConv + '.json')
    $resPath = Join-Path $reqDir ($safeConv + '.result.json')
    $payload = @{
        request_id = $reqId
        action = $Action
        conversation_id = $ConversationId
        created_at = [DateTimeOffset]::UtcNow.ToString('o')
    } | ConvertTo-Json -Depth 4
    Set-Content -Path $reqPath -Value $payload -Encoding UTF8

    $deadline = [DateTime]::UtcNow.AddSeconds([Math]::Max(3, $TimeoutSeconds))
    while ([DateTime]::UtcNow -lt $deadline) {
        if (Test-Path $resPath) {
            try {
                $res = Get-Content -Path $resPath -Raw -Encoding UTF8 | ConvertFrom-Json
                if ([string]$res.request_id -eq $reqId) {
                    Write-Output ($res | ConvertTo-Json -Compress)
                    if ($res.ok) { exit 0 } else { exit 1 }
                }
            } catch {}
        }
        Start-Sleep -Milliseconds 150
    }

    Remove-Item -Path $reqPath -Force -ErrorAction SilentlyContinue
    Write-Output (@{
        ok = $false
        error = 'watchdog_timeout_or_outdated'
        watchdog_pid = [int]$wd.pid
        hint = 'The active watchdog did not acknowledge sidebar_requests. Reopen agy once or run agy-sidebar -Restart directly in PowerShell.'
    } | ConvertTo-Json -Compress)
    exit 2
}

# Fallback for direct interactive PowerShell usage without a watchdog
$launcher = Join-Path $sidebarDir 'launch-sidebar.ps1'
$stateFile = Join-Path $repoRoot 'tmp\sidebar_state_slash.json'
$pass = @{ StateFile = $stateFile }
if ($Action -eq 'stop') {
    $pass['Stop'] = $true
} else {
    if ($ConversationId) { $pass['ConversationId'] = $ConversationId }
    if ($Action -eq 'restart') { $pass['Restart'] = $true }
}
$out = (& $launcher @pass | Out-String).Trim()
Write-Output (@{
    ok = $true
    mode = 'direct'
    action = $Action
    output = $out
} | ConvertTo-Json -Compress)
exit 0
