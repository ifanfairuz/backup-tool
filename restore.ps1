<#
.SYNOPSIS
  Restore file dari repo restic ke file/folder biasa (raw). Password repo
  dimasukkan secara interaktif (tidak ditampilkan, tidak disimpan).
  Pemakaian: .\restore.ps1 [-Repo <repo>] [-Target <folder>]
  Repo default dari .config (RESTIC_REPOSITORY) bila ada; RESTIC_PASSWORD di
  sana sengaja tidak dipakai. Butuh PowerShell 5.1+ dan restic.exe di PATH.
  Exit 0 sukses, 1 gagal, 2 argumen/input salah.
#>
param([string]$Repo = '', [string]$Target = '')

function Fail([string]$Msg, [int]$Code) { [Console]::Error.WriteLine("[ERROR] $Msg"); exit $Code }

if (-not (Get-Command restic -ErrorAction SilentlyContinue)) { Fail 'restic tidak ditemukan di PATH.' 2 }

# Baca nilai sederhana KEY=value / KEY="value" dari .config (tanpa mengeksekusinya)
$configPath = if ($env:BACKUP_TOOL_CONFIG) { $env:BACKUP_TOOL_CONFIG } else { Join-Path $PSScriptRoot '.config' }
$defaultRepo = ''
if (Test-Path $configPath) {
    foreach ($line in Get-Content $configPath) {
        if ($line -match '^\s*(?:export\s+)?(RESTIC_REPOSITORY|AWS_ACCESS_KEY_ID|AWS_SECRET_ACCESS_KEY|AWS_DEFAULT_REGION)=(.*)$') {
            $val = $Matches[2].Trim().Trim('"').Trim("'")
            if ($Matches[1] -eq 'RESTIC_REPOSITORY') { $defaultRepo = $val }
            elseif ($val) { Set-Item -Path "Env:$($Matches[1])" -Value $val }
        }
    }
}

Remove-Item Env:RESTIC_PASSWORD, Env:RESTIC_PASSWORD_FILE, Env:RESTIC_PASSWORD_COMMAND -ErrorAction SilentlyContinue

if (-not $Repo) {
    $prompt = if ($defaultRepo) { "Repo restic [$defaultRepo]" } else { 'Repo restic' }
    $Repo = Read-Host $prompt
    if (-not $Repo) { $Repo = $defaultRepo }
}
if (-not $Repo) { Fail 'Repo wajib diisi.' 2 }

$secure = Read-Host 'Password repo' -AsSecureString
$bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
try { $pw = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
if (-not $pw) { Fail 'Password kosong.' 2 }

$env:RESTIC_REPOSITORY = $Repo
$env:RESTIC_PASSWORD = $pw
Remove-Variable pw

$ErrorActionPreference = 'Continue'

Write-Host '[INFO] Memeriksa repo...'
& restic snapshots --compact
if ($LASTEXITCODE -ne 0) { Fail 'Gagal membuka repo (password/repo salah?).' 1 }

$snap = Read-Host 'ID snapshot [latest]'
if (-not $snap) { $snap = 'latest' }
$include = Read-Host 'Hanya path/file tertentu di dalam snapshot (kosong = semua)'

if (-not $Target) { $Target = Read-Host 'Folder tujuan restore' }
if (-not $Target) { Fail 'Folder tujuan wajib diisi.' 2 }

if ((Test-Path $Target -PathType Container) -and (Get-ChildItem -Force $Target | Select-Object -First 1)) {
    $ok = Read-Host "[WARN] $Target tidak kosong; file bisa tertimpa. Lanjut? [y/N]"
    if ($ok -notmatch '^[yY]$') { Write-Host 'Dibatalkan.'; exit 1 }
}
New-Item -ItemType Directory -Force -Path $Target | Out-Null

$resticArgs = @('restore', $snap, '--target', $Target)
if ($include) { $resticArgs += @('--include', $include) }

Write-Host "[INFO] Restore snapshot $snap -> $Target"
& restic @resticArgs
if ($LASTEXITCODE -ne 0) { Fail 'Restore gagal.' 1 }

Write-Host "[OK] Selesai. Hasil di: $Target"
Write-Host '     Dump database (jika ada) berupa file di dalam folder tersebut.'
