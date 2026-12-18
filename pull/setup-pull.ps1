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

function AskSecret([string]$Prompt) {
    $s = Read-Host $Prompt -AsSecureString
    $b = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($s)
    try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($b) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b) }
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

function AskChoice([string]$Prompt, [string[]]$Options) {
    Write-Host $Prompt
    for ($i = 0; $i -lt $Options.Count; $i++) { Write-Host ("  {0}) {1}" -f ($i + 1), $Options[$i]) }
    while ($true) {
        $r = Read-Host "Pilihan [1-$($Options.Count)]"
        $n = 0
        if ([int]::TryParse($r, [ref]$n) -and $n -ge 1 -and $n -le $Options.Count) { return $n }
    }
}

function AskNumber([string]$Prompt, [string]$Default = '') {
    while ($true) {
        $r = Ask $Prompt $Default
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

if (Test-Path $Config) {
    Write-Host ''
    if (-not (AskYn "$(Split-Path $Config -Leaf) sudah ada. Timpa? (cadangan: .bak)" 'n')) {
        Write-Host 'Dibatalkan.'; exit 0
    }
    Copy-Item $Config "$Config.bak" -Force
}

# ---------- repo sumber -----------------------------------------------------

Section 'Repository sumber (yang ditarik)'

$awsKey = ''; $awsSecret = ''; $awsRegion = ''
$choice = AskChoice 'Backend repository sumber:' @('S3 / S3-compatible', 'SFTP / SSH', 'Lokal / mounted disk / share', 'rclone')
switch ($choice) {
    1 {
        $ep = AskRequired 'Endpoint (mis. https://s3.amazonaws.com)'
        $scheme = if ($ep -like 'http://*') { 'http' } else { 'https' }
        $ep = ($ep -replace '^https?://', '').TrimEnd('/')
        $bucket = AskRequired 'Bucket'
        $prefix = (Ask 'Prefix/folder di dalam bucket (opsional)' '').TrimStart('/')
        $srcRepo = "s3:${scheme}://$ep/$bucket"
        if ($prefix) { $srcRepo += "/$prefix" }
        $awsKey = AskRequired 'AWS_ACCESS_KEY_ID'
        $awsSecret = AskSecret 'AWS_SECRET_ACCESS_KEY'
        $awsRegion = Ask 'Region (opsional)' ''
    }
    2 {
        if (-not (Get-Command ssh -ErrorAction SilentlyContinue)) {
            Write-Host '  [WARN] ssh tidak ada di PATH. Aktifkan "OpenSSH Client" di Windows Optional Features.'
        }
        $h = AskRequired 'Host SFTP'
        $u = AskRequired 'User' $env:USERNAME
        $p = AskRequired 'Path repo di server'
        $srcRepo = "sftp:${u}@${h}:$p"
        Write-Host '  Catatan: SFTP memakai kunci SSH; pastikan login tanpa password sudah jalan.'
    }
    3 { $srcRepo = AskRequired 'Path repo sumber (mis. D:\restic atau \\server\share\restic)' }
    4 {
        if (-not (Get-Command rclone -ErrorAction SilentlyContinue)) {
            Write-Host '  [WARN] rclone belum terpasang; pasang sebelum pull.'
        }
        $srcRepo = 'rclone:' + (AskRequired 'Remote rclone dan path (mis. b2:bucket/restic)')
    }
}
$srcPass = AskSecret 'Password repository sumber'

# ---------- repo lokal ------------------------------------------------------

Section 'Repository lokal (tujuan)'

$localRepo = AskRequired 'Path repo lokal' (Join-Path $env:USERPROFILE 'backup-tool-repo')
while ($true) {
    $localPass = AskSecret 'Password repo lokal (boleh beda dari sumber)'
    $again = AskSecret 'Ulangi password'
    if ($localPass -and $localPass -ceq $again) { break }
    Write-Host '  Kosong atau tidak sama, ulangi.'
}

# ---------- retention -------------------------------------------------------

Section 'Retention repo lokal'
Write-Host 'Hanya berlaku di repo lokal. Kosongkan semuanya untuk menyimpan semua snapshot (tanpa prune).'
$keepDaily   = AskNumber 'keep-daily' '7'
$keepWeekly  = AskNumber 'keep-weekly' '4'
$keepMonthly = AskNumber 'keep-monthly' '6'
$keepYearly  = AskNumber 'keep-yearly' '1'

# ---------- notifikasi ------------------------------------------------------

Section 'Notifikasi webhook'
Write-Host 'Satu ringkasan dikirim di akhir setiap pull repo ini (hasil copy, snapshot baru, retention).'
$notifyUrl = ''; $notifyToken = ''; $notifyChannel = ''
if (AskYn 'Aktifkan notifikasi?' 'n') {
    $notifyUrl = AskRequired 'URL webhook'
    $notifyToken = AskSecret 'Token Bearer (kosong jika tidak perlu)'
    $notifyChannel = Ask 'channel_path' 'server:puller'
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
    NotifyUrl       = $notifyUrl
    NotifyToken     = $notifyToken
    NotifyChannel   = $notifyChannel
}
# Buat file kosong, batasi ACL ke user saat ini, baru isi (tanpa jendela terbuka)
New-Item -ItemType File -Path $Config -Force | Out-Null
& icacls $Config /inheritance:r /grant:r "$($env:USERNAME):(R,W)" | Out-Null
$obj | ConvertTo-Json | Set-Content -Path $Config -Encoding UTF8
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
