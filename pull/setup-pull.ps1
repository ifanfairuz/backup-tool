<#
.SYNOPSIS
  Setup interaktif "pull": tarik snapshot dari repo restic sumber ke repo restic
  lokal memakai `restic copy`. Menulis .config-pull.json di folder skrip ini,
  atau .config-pull-<Name>.json dan entri di repos.json bila -Name diberikan.
  Butuh PowerShell 5.1+ dan restic.exe di PATH.
#>
param([string]$Name = '')

$ErrorActionPreference = 'Stop'
$Dir = $PSScriptRoot
if ($Name -and $Name -notmatch '^[A-Za-z0-9_-]{1,32}$') {
    Write-Host "[ERROR] Nama repo tidak valid: $Name (1-32 karakter A-Z a-z 0-9 _ -)"
    exit 2
}
$ReposFile = Join-Path $Dir 'repos.json'
$Config = Join-Path $Dir ".config-pull$(if ($Name) { "-$Name" }).json"

# ---------- helper ----------------------------------------------------------

function Ask([string]$Prompt, [string]$Default = '') {
    if ($Default) { $r = Read-Host "$Prompt [$Default]" } else { $r = Read-Host $Prompt }
    if ([string]::IsNullOrEmpty($r)) { $r = $Default }
    return $r
}

function AskRequired([string]$Prompt, [string]$Default = '') {
    while ($true) {
        $r = Ask $Prompt $Default
        if ($r) { return $r }
        Write-Host '  Wajib diisi.'
    }
}

function AskOptional([string]$Prompt, [string]$Default = '') {  # "-" = kosongkan
    $r = Ask $Prompt $Default
    if ($r -eq '-') { return '' }
    return $r
}

function AskSecret([string]$Prompt, [string]$Old = '') {  # Enter = tetap, "-" = kosongkan
    $hint = if ($Old) { ' [Enter = tetap, - = kosongkan]' } else { '' }
    $s = Read-Host "$Prompt$hint" -AsSecureString
    $b = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($s)
    try { $r = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($b) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b) }
    if ($Old) { if ($r -eq '') { return $Old } elseif ($r -eq '-') { return '' } }
    return $r
}

function AskYn([string]$Prompt, [string]$Default = 'y') {
    $hint = if ($Default -eq 'y') { 'Y/n' } else { 'y/N' }
    while ($true) {
        $r = Read-Host "$Prompt [$hint]"
        if (-not $r) { $r = $Default }
        switch -Regex ($r.ToLower()) {
            '^(y|yes|ya)$' { return $true }
            '^(n|no|tidak)$' { return $false }
        }
    }
}

function AskChoice([string]$Prompt, [string[]]$Options, [int]$Default = 0) {
    Write-Host $Prompt
    for ($i = 0; $i -lt $Options.Count; $i++) { Write-Host ("  {0}) {1}" -f ($i + 1), $Options[$i]) }
    while ($true) {
        $r = Read-Host "Pilihan [1-$($Options.Count)]$(if ($Default) { " [$Default]" })"
        if (-not $r -and $Default) { return $Default }
        $n = 0
        if ([int]::TryParse($r, [ref]$n) -and $n -ge 1 -and $n -le $Options.Count) { return $n }
    }
}

function AskNumber([string]$Prompt, [string]$Default = '') {
    while ($true) {
        $r = AskOptional $Prompt $Default
        if ($r -eq '' -or $r -match '^\d+$') { return $r }
        Write-Host '  Masukkan angka.'
    }
}

function Section([string]$Title) { Write-Host ''; Write-Host "== $Title ==" }

# ---------- dependensi ------------------------------------------------------

Section 'Pengecekan dependensi'

if (-not (Get-Command restic -ErrorAction SilentlyContinue)) {
    Write-Host '  [--] restic tidak ditemukan'
    Write-Host 'Pasang dulu: winget install restic.restic   (atau: scoop install restic)'
    exit 1
}
Write-Host '  [ok] restic'

$verText = (& restic version) -join ' '
if ($verText -match 'restic (\d+)\.(\d+)') {
    if ([int]$Matches[1] -eq 0 -and [int]$Matches[2] -lt 14) {
        Write-Host "[ERROR] restic $($Matches[1]).$($Matches[2]) terlalu lama. Dibutuhkan >= 0.14."
        exit 1
    }
}

# Config lama dipakai sebagai default (Enter = tetap). Notifikasi bersifat global.
$old = $null
if (Test-Path $Config) {
    $old = Get-Content $Config -Raw | ConvertFrom-Json
    Copy-Item $Config "$Config.bak" -Force
    Write-Host ''
    Write-Host "Config ditemukan ($(Split-Path $Config -Leaf)), Enter untuk mempertahankan nilai. Cadangan: .bak"
}
function Old([string]$Key, [string]$Default = '') {
    if ($old -and $old.PSObject.Properties[$Key]) { return [string]$old.$Key }
    return $Default
}
$NotifyFile = Join-Path $Dir '.config-notify.json'
$gNotify = $null
if (Test-Path $NotifyFile) { $gNotify = Get-Content $NotifyFile -Raw | ConvertFrom-Json }

# ---------- repo sumber -----------------------------------------------------

Section 'Repository sumber (yang ditarik)'

$oldRepo = Old 'SrcRepository'
$oldKind = 0
if ($oldRepo -like 's3:*') { $oldKind = 1 } elseif ($oldRepo -like 'sftp:*') { $oldKind = 2 }
elseif ($oldRepo -like 'rclone:*') { $oldKind = 4 } elseif ($oldRepo) { $oldKind = 3 }
$choice = AskChoice 'Backend repository sumber:' @('S3 / S3-compatible', 'SFTP / SSH', 'Lokal / mounted disk / share', 'rclone') $oldKind

# Nilai lama hanya berlaku bila backend tidak diganti.
$awsKey = ''; $awsSecret = ''; $awsRegion = ''; $srcPassOld = ''
$oEp = ''; $oBucket = ''; $oPrefix = ''; $oHost = ''; $oUser = ''; $oPath = ''
if ($choice -eq $oldKind) {
    $awsKey = Old 'AwsAccessKeyId'; $awsSecret = Old 'AwsSecretKey'; $awsRegion = Old 'AwsRegion'
    $srcPassOld = Old 'SrcPassword'
    switch ($choice) {
        1 { if ($oldRepo -match '^s3:(https?://[^/]+)/([^/]+)(?:/(.*))?$') { $oEp = $Matches[1]; $oBucket = $Matches[2]; $oPrefix = $Matches[3] } }
        2 { if ($oldRepo -match '^sftp:(?:([^@]+)@)?([^:]+):(.*)$') { $oUser = $Matches[1]; $oHost = $Matches[2]; $oPath = $Matches[3] } }
        3 { $oPath = $oldRepo }
        4 { $oPath = $oldRepo -replace '^rclone:', '' }
    }
}
switch ($choice) {
    1 {
        $ep = AskRequired 'Endpoint (mis. https://s3.amazonaws.com)' $oEp
        $scheme = if ($ep -like 'http://*') { 'http' } else { 'https' }
        $ep = ($ep -replace '^https?://', '').TrimEnd('/')
        $bucket = AskRequired 'Bucket' $oBucket
        $prefix = (AskOptional 'Prefix/folder di dalam bucket (opsional)' $oPrefix).TrimStart('/')
        $srcRepo = "s3:${scheme}://$ep/$bucket"
        if ($prefix) { $srcRepo += "/$prefix" }
        $awsKey = AskRequired 'AWS_ACCESS_KEY_ID' $awsKey
        $awsSecret = AskSecret 'AWS_SECRET_ACCESS_KEY' $awsSecret
        $awsRegion = AskOptional 'Region (opsional)' $awsRegion
    }
    2 {
        if (-not (Get-Command ssh -ErrorAction SilentlyContinue)) {
            Write-Host '  [WARN] ssh tidak ada di PATH. Aktifkan "OpenSSH Client" di Windows Optional Features.'
        }
        $h = AskRequired 'Host SFTP' $oHost
        $u = AskRequired 'User' $(if ($oUser) { $oUser } else { $env:USERNAME })
        $p = AskRequired 'Path repo di server' $oPath
        $srcRepo = "sftp:${u}@${h}:$p"
        Write-Host '  Catatan: SFTP memakai kunci SSH; pastikan login tanpa password sudah jalan.'
    }
    3 { $srcRepo = AskRequired 'Path repo sumber (mis. D:\restic atau \\server\share\restic)' $oPath }
    4 {
        if (-not (Get-Command rclone -ErrorAction SilentlyContinue)) {
            Write-Host '  [WARN] rclone belum terpasang; pasang sebelum pull.'
        }
        $srcRepo = 'rclone:' + (AskRequired 'Remote rclone dan path (mis. b2:bucket/restic)' $oPath)
    }
}
$srcPass = AskSecret 'Password repository sumber' $srcPassOld
if (-not $srcPass) { Write-Host '[ERROR] Password sumber wajib diisi.'; exit 1 }

# ---------- repo lokal ------------------------------------------------------

Section 'Repository lokal (tujuan)'

$oldLocal = Old 'LocalRepository'
$localRepo = AskRequired 'Path repo lokal' $(if ($oldLocal) { $oldLocal } else { Join-Path $env:USERPROFILE 'backup-tool-repo' })
if ($oldLocal -and $localRepo -ceq $oldLocal -and (Old 'LocalPassword')) {
    $localPass = AskSecret 'Password repo lokal' (Old 'LocalPassword')
    if (-not $localPass) { Write-Host '[ERROR] Password lokal wajib diisi.'; exit 1 }
} else {
    while ($true) {
        $localPass = AskSecret 'Password repo lokal (boleh beda dari sumber)'
        $again = AskSecret 'Ulangi password'
        if ($localPass -and $localPass -ceq $again) { break }
        Write-Host '  Kosong atau tidak sama, ulangi.'
    }
}

# ---------- retention -------------------------------------------------------

Section 'Retention repo lokal'
Write-Host 'Hanya berlaku di repo lokal. Kosongkan semuanya untuk menyimpan semua snapshot (tanpa prune).'
$keepDaily   = AskNumber 'keep-daily' (Old 'KeepDaily' '7')
$keepWeekly  = AskNumber 'keep-weekly' (Old 'KeepWeekly' '4')
$keepMonthly = AskNumber 'keep-monthly' (Old 'KeepMonthly' '6')
$keepYearly  = AskNumber 'keep-yearly' (Old 'KeepYearly' '1')

# ---------- notifikasi ------------------------------------------------------

Section 'Notifikasi webhook (berlaku untuk semua repo)'
Write-Host "Satu ringkasan dikirim di akhir setiap pull. Disimpan di $(Split-Path $NotifyFile -Leaf), dipakai bersama semua repo."
$gUrl = if ($gNotify) { [string]$gNotify.NotifyUrl } else { '' }
$gToken = if ($gNotify) { [string]$gNotify.NotifyToken } else { '' }
$gChannel = if ($gNotify) { [string]$gNotify.NotifyChannel } else { '' }
$notifyUrl = ''; $notifyToken = ''; $notifyChannel = ''
if (AskYn 'Aktifkan notifikasi?' $(if ($gUrl) { 'y' } else { 'n' })) {
    $notifyUrl = AskRequired 'URL webhook' $gUrl
    $notifyToken = AskSecret 'Token Bearer (kosong jika tidak perlu)' $gToken
    $notifyChannel = Ask 'channel_path' $(if ($gChannel) { $gChannel } else { 'server:puller' })
}

# ---------- tulis config ----------------------------------------------------

$obj = [ordered]@{
    SrcRepository   = $srcRepo
    SrcPassword     = $srcPass
    AwsAccessKeyId  = $awsKey
    AwsSecretKey    = $awsSecret
    AwsRegion       = $awsRegion
    LocalRepository = $localRepo
    LocalPassword   = $localPass
    KeepDaily       = $keepDaily
    KeepWeekly      = $keepWeekly
    KeepMonthly     = $keepMonthly
    KeepYearly      = $keepYearly
}
# Buat file kosong, batasi ACL ke user saat ini, baru isi (tanpa jendela terbuka)
New-Item -ItemType File -Path $Config -Force | Out-Null
& icacls $Config /inheritance:r /grant:r "$($env:USERNAME):(R,W)" | Out-Null
$obj | ConvertTo-Json | Set-Content -Path $Config -Encoding UTF8
New-Item -ItemType File -Path $NotifyFile -Force | Out-Null
& icacls $NotifyFile /inheritance:r /grant:r "$($env:USERNAME):(R,W)" | Out-Null
[ordered]@{ NotifyUrl = $notifyUrl; NotifyToken = $notifyToken; NotifyChannel = $notifyChannel } |
    ConvertTo-Json | Set-Content -Path $NotifyFile -Encoding UTF8
Write-Host ''
Write-Host "[OK] Config ditulis ke $Config (hanya user $env:USERNAME yang bisa membaca)"

# ---------- tes sumber & init lokal ------------------------------------------

Section 'Pengecekan repository'

function Clear-ResticEnv {
    foreach ($n in 'RESTIC_REPOSITORY','RESTIC_PASSWORD','RESTIC_FROM_REPOSITORY','RESTIC_FROM_PASSWORD',
                    'AWS_ACCESS_KEY_ID','AWS_SECRET_ACCESS_KEY','AWS_DEFAULT_REGION') {
        Remove-Item "Env:$n" -ErrorAction SilentlyContinue
    }
}

function Set-AwsEnv {
    if ($awsKey) {
        $env:AWS_ACCESS_KEY_ID = $awsKey
        $env:AWS_SECRET_ACCESS_KEY = $awsSecret
        if ($awsRegion) { $env:AWS_DEFAULT_REGION = $awsRegion }
    }
}

$ErrorActionPreference = 'Continue'   # restic menulis error ke stderr; cek lewat exit code
try {
    Clear-ResticEnv
    $env:RESTIC_REPOSITORY = $srcRepo; $env:RESTIC_PASSWORD = $srcPass; Set-AwsEnv
    & restic cat config *> $null
    if ($LASTEXITCODE -ne 0) {
        Write-Host '[ERROR] Repo sumber tidak bisa dibuka (cek URL, kredensial, password).'
        Write-Host '        Config sudah tersimpan; perbaiki lewat setup ulang.'
        exit 1
    }
    Write-Host '[OK] Repo sumber bisa dibuka.'

    Clear-ResticEnv
    $env:RESTIC_REPOSITORY = $localRepo; $env:RESTIC_PASSWORD = $localPass
    & restic cat config *> $null
    if ($LASTEXITCODE -eq 0) {
        Write-Host '[OK] Repo lokal sudah ada.'
    } else {
        Write-Host 'Repo lokal belum ada; membuat (chunker params disamakan dengan sumber).'
        Clear-ResticEnv
        $env:RESTIC_REPOSITORY = $localRepo; $env:RESTIC_PASSWORD = $localPass
        $env:RESTIC_FROM_REPOSITORY = $srcRepo; $env:RESTIC_FROM_PASSWORD = $srcPass; Set-AwsEnv
        & restic init --copy-chunker-params
        if ($LASTEXITCODE -ne 0) { Write-Host '[ERROR] restic init gagal.'; exit 1 }
    }
} finally {
    Clear-ResticEnv
}

if ($Name) {
    $repos = if (Test-Path $ReposFile) { @(Get-Content $ReposFile -Raw | ConvertFrom-Json) } else { @() }
    if ($repos | Where-Object { $_.name -eq $Name }) {
        Write-Host "[OK] Repo '$Name' sudah ada di $ReposFile (token tidak diubah)."
    } else {
        $bytes = New-Object byte[] 16
        [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
        $token = ($bytes | ForEach-Object { $_.ToString('x2') }) -join ''
        $repos = @($repos) + [pscustomobject]@{ name = $Name; token = $token }
        ConvertTo-Json -InputObject @($repos) | Set-Content -Path $ReposFile -Encoding UTF8
        & icacls $ReposFile /inheritance:r /grant:r "$($env:USERNAME):(R,W)" | Out-Null
        Write-Host "[OK] Repo '$Name' didaftarkan di $ReposFile"
        Write-Host "     Webhook : /webhook/$Name"
        Write-Host "     Token   : $token   (isi sebagai PULL_WEBHOOK_TOKEN di backup)"
    }
}

Write-Host ''
Write-Host "Selesai. Jalankan manual: $(Join-Path $Dir 'pull.ps1')$(if ($Name) { " -Name $Name" })"
