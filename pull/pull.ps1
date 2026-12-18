<#
.SYNOPSIS
  Tarik snapshot dari repo restic sumber ke repo restic lokal (restic copy),
  lalu jalankan retention di repo lokal. Config: .config-pull.json (folder ini),
  atau .config-pull-<Name>.json bila -Name diberikan (satu config per repo).
  Notifikasi global di .config-notify.json (NotifyUrl/NotifyToken/NotifyChannel) = satu ringkasan per run.
  Exit 0 jika sukses, 1 jika gagal, 2 jika config/argumen salah. Butuh PowerShell 5.1+ dan restic.exe di PATH.
#>
param([string]$Name = '')

$Dir = $PSScriptRoot
if ($Name -and $Name -notmatch '^[A-Za-z0-9_-]{1,32}$') {
    [Console]::Error.WriteLine("[ERROR] Nama repo tidak valid: $Name (1-32 karakter A-Z a-z 0-9 _ -)")
    exit 2
}
$Suffix = if ($Name) { "-$Name" } else { '' }
$ConfigPath = if ($env:BACKUP_TOOL_PULL_CONFIG) { $env:BACKUP_TOOL_PULL_CONFIG } else { Join-Path $Dir ".config-pull$Suffix.json" }
$LogFile = Join-Path $Dir "pull$Suffix.log"

if (-not (Test-Path $ConfigPath)) {
    [Console]::Error.WriteLine("[ERROR] Config tidak ditemukan: $ConfigPath (jalankan setup-pull.ps1$(if ($Name) { " $Name" }) dulu)")
    exit 2
}
if (-not (Get-Command restic -ErrorAction SilentlyContinue)) {
    [Console]::Error.WriteLine('[ERROR] restic tidak ditemukan di PATH.')
    exit 2
}

$cfg = Get-Content $ConfigPath -Raw | ConvertFrom-Json
# Notifikasi global (satu file untuk semua repo), diisi oleh setup-pull.ps1
$NotifyFile = if ($env:PULL_NOTIFY_CONFIG) { $env:PULL_NOTIFY_CONFIG } else { Join-Path $Dir '.config-notify.json' }
$notifyCfg = if (Test-Path $NotifyFile) { Get-Content $NotifyFile -Raw | ConvertFrom-Json } else { $null }

function Log([string]$Msg) {
    $line = "[{0}] {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Msg
    $line | Tee-Object -FilePath $LogFile -Append | Out-Host
}

# Cegah dua run bersamaan (mutex bernama per folder)
$mutexName = 'Global\backup-tool-pull-' + ([BitConverter]::ToString(
    [Security.Cryptography.SHA1]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes("$Dir$Suffix"))) -replace '-', '')
$mutex = New-Object System.Threading.Mutex($false, $mutexName)
if (-not $mutex.WaitOne(0)) {
    Log '[WARN] Pull lain masih berjalan, run ini dilewati.'
    exit 0
}

# restic menulis progres/error ke stderr; jangan jadikan itu terminating error
$ErrorActionPreference = 'Continue'

$script:LastOut = [Collections.Generic.List[string]]::new()
function Invoke-Restic {
    # Jalankan restic, salin keluaran ke log (dan $script:LastOut); kembalikan exit code
    $script:LastOut.Clear()
    & restic @args 2>&1 | ForEach-Object { $l = "$_"; $script:LastOut.Add($l); $l } | Tee-Object -FilePath $LogFile -Append | Out-Host
    return $LASTEXITCODE
}

# Kirim satu ringkasan per run. Gagal kirim hanya WARN, tidak mengubah exit code.
function Send-PullSummary([string]$CopyStatus, [string]$RetentionStatus, [int]$NewSnaps, [int]$Seconds) {
    if (-not $notifyCfg -or -not $notifyCfg.NotifyUrl) { return }
    $hostName = [Environment]::MachineName
    $repo = if ($Name) { $Name } else { 'default' }
    $ok = ($CopyStatus -eq 'ok' -and $RetentionStatus -ne 'failed')
    $title = if ($ok) { "Pull $repo berhasil: $NewSnaps snapshot baru" } else { "Pull $repo gagal" }
    $msg = "Host puller: $hostName`nRepo: $repo`nStatus: $(if ($ok) { 'success' } else { 'failed' })`nCopy: $CopyStatus`nSnapshot baru: $NewSnaps`nRetention: $RetentionStatus`nDurasi: ${Seconds}s"
    if (-not $ok -and (Test-Path $LogFile)) { $msg += "`n`nLog terakhir:`n" + ((Get-Content $LogFile -Tail 5) -join "`n") }
    $channel = if ($notifyCfg.NotifyChannel) { $notifyCfg.NotifyChannel } else { 'server:puller' }
    $payload = [ordered]@{
        idempotency_key = "pull-$hostName-$repo-$runTs"
        channel_path    = $channel
        severity        = $(if ($ok) { 'info' } else { 'critical' })
        occurred_at     = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        title           = $title
        message         = $msg.Substring(0, [Math]::Min($msg.Length, 4000))
        metadata        = [ordered]@{
            puller_host = $hostName; repo = $repo; status = $(if ($ok) { 'success' } else { 'failed' })
            copy = $CopyStatus; retention = $RetentionStatus; new_snapshots = $NewSnaps; duration_seconds = $Seconds
        }
    }
    $headers = @{}
    if ($notifyCfg.NotifyToken) { $headers['Authorization'] = "Bearer $($notifyCfg.NotifyToken)" }
    try {
        Invoke-RestMethod -Uri $notifyCfg.NotifyUrl -Method Post -Headers $headers -ContentType 'application/json' `
            -Body ([Text.Encoding]::UTF8.GetBytes(($payload | ConvertTo-Json -Depth 5))) -TimeoutSec 10 | Out-Null
        Log "[INFO] Notifikasi pull terkirim: $repo"
    } catch {
        Log "[WARN] Gagal mengirim notifikasi pull '$repo': $($_.Exception.Message)"
    }
}

$failed = 0
$copyStatus = 'failed'; $retentionStatus = 'skipped'; $newSnaps = 0
$runTs = Get-Date -Format 'yyyyMMddHHmmss'
$swatch = [Diagnostics.Stopwatch]::StartNew()
try {
    $env:RESTIC_REPOSITORY = $cfg.LocalRepository
    $env:RESTIC_PASSWORD = $cfg.LocalPassword
    $env:RESTIC_FROM_REPOSITORY = $cfg.SrcRepository
    $env:RESTIC_FROM_PASSWORD = $cfg.SrcPassword
    if ($cfg.AwsAccessKeyId) {
        $env:AWS_ACCESS_KEY_ID = $cfg.AwsAccessKeyId
        $env:AWS_SECRET_ACCESS_KEY = $cfg.AwsSecretKey
        if ($cfg.AwsRegion) { $env:AWS_DEFAULT_REGION = $cfg.AwsRegion }
    }

    Log '===== Mulai pull ====='
    Log "Sumber: $($cfg.SrcRepository) -> Lokal: $($cfg.LocalRepository)"

    $rc = Invoke-Restic copy
    if ($rc -eq 0) {
        $copyStatus = 'ok'
        $newSnaps = @($script:LastOut | Where-Object { $_ -match '^snapshot [0-9a-f]+ saved' }).Count
        Log "[INFO] Copy selesai ($newSnaps snapshot baru)"
    }
    else { Log "[ERROR] restic copy gagal (exit $rc)"; $failed = 1 }

    $forget = @()
    if ($cfg.KeepDaily)   { $forget += '--keep-daily';   $forget += "$($cfg.KeepDaily)" }
    if ($cfg.KeepWeekly)  { $forget += '--keep-weekly';  $forget += "$($cfg.KeepWeekly)" }
    if ($cfg.KeepMonthly) { $forget += '--keep-monthly'; $forget += "$($cfg.KeepMonthly)" }
    if ($cfg.KeepYearly)  { $forget += '--keep-yearly';  $forget += "$($cfg.KeepYearly)" }

    # Retention hanya jika copy sukses, agar kegagalan copy tidak ikut menghapus snapshot lama
    if ($failed -eq 0 -and $forget.Count -gt 0) {
        Log '[INFO] Retention lokal (forget --prune)'
        Remove-Item Env:RESTIC_FROM_REPOSITORY, Env:RESTIC_FROM_PASSWORD -ErrorAction SilentlyContinue
        $rc = Invoke-Restic forget --prune --group-by 'host,tags,paths' @forget
        if ($rc -eq 0) { Log '[INFO] Retention selesai'; $retentionStatus = 'ok' }
        else { Log "[ERROR] Retention gagal (exit $rc)"; $retentionStatus = 'failed'; $failed = 1 }
    }

    Log ('===== Selesai: ' + $(if ($failed -eq 0) { 'sukses' } else { 'GAGAL' }) + ' =====')
    Send-PullSummary $copyStatus $retentionStatus $newSnaps ([int]$swatch.Elapsed.TotalSeconds)
} finally {
    foreach ($n in 'RESTIC_REPOSITORY','RESTIC_PASSWORD','RESTIC_FROM_REPOSITORY','RESTIC_FROM_PASSWORD',
                    'AWS_ACCESS_KEY_ID','AWS_SECRET_ACCESS_KEY','AWS_DEFAULT_REGION') {
        Remove-Item "Env:$n" -ErrorAction SilentlyContinue
    }
    $mutex.ReleaseMutex()
    $mutex.Dispose()
}
exit $failed
