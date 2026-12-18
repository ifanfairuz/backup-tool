#!/usr/bin/env bash

# ==============================================================================
# Restore file dari repo restic ke file/folder biasa (raw).
# Password repo dimasukkan secara interaktif (tidak ditampilkan, tidak disimpan).
#
# Pemakaian:
#   ./restore.sh                 # tanya repo, snapshot, dan tujuan
#   ./restore.sh <repo> <target> # repo & folder tujuan lewat argumen
#
# Repo default diambil dari .config (RESTIC_REPOSITORY) jika ada, tetapi
# RESTIC_PASSWORD dari .config sengaja TIDAK dipakai.
# ==============================================================================

set -uo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG="${BACKUP_TOOL_CONFIG:-$DIR/.config}"

command -v restic >/dev/null 2>&1 || { echo "[ERROR] restic tidak ditemukan." >&2; exit 2; }

default_repo=""
if [ -f "$CONFIG" ]; then
    # shellcheck disable=SC1090
    default_repo="$( source "$CONFIG" >/dev/null 2>&1; printf '%s' "${RESTIC_REPOSITORY:-}" )"
    # kredensial S3 (jika ada) ikut dimuat agar repo remote bisa dibuka
    # shellcheck disable=SC1090
    eval "$( source "$CONFIG" >/dev/null 2>&1
        for v in AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_DEFAULT_REGION; do
            [ -n "${!v:-}" ] && printf 'export %s=%q\n' "$v" "${!v}"
        done )"
fi

unset RESTIC_PASSWORD RESTIC_PASSWORD_FILE RESTIC_PASSWORD_COMMAND

repo="${1:-}"
target="${2:-}"

if [ -z "$repo" ]; then
    read -r -p "Repo restic${default_repo:+ [$default_repo]}: " repo
    repo="${repo:-$default_repo}"
fi
[ -n "$repo" ] || { echo "[ERROR] Repo wajib diisi." >&2; exit 2; }

read -r -s -p "Password repo: " pw; echo
[ -n "$pw" ] || { echo "[ERROR] Password kosong." >&2; exit 2; }

export RESTIC_REPOSITORY="$repo" RESTIC_PASSWORD="$pw"
unset pw

echo "[INFO] Memeriksa repo..."
if ! restic snapshots --compact; then
    echo "[ERROR] Gagal membuka repo (password/repo salah?)." >&2
    exit 1
fi

read -r -p "ID snapshot [latest]: " snap
snap="${snap:-latest}"

read -r -p "Hanya path/file tertentu di dalam snapshot (kosong = semua): " include

if [ -z "$target" ]; then
    read -r -p "Folder tujuan restore: " target
fi
[ -n "$target" ] || { echo "[ERROR] Folder tujuan wajib diisi." >&2; exit 2; }

if [ -d "$target" ] && [ -n "$(ls -A "$target" 2>/dev/null)" ]; then
    read -r -p "[WARN] $target tidak kosong; file bisa tertimpa. Lanjut? [y/N]: " ok
    case "$ok" in y|Y) ;; *) echo "Dibatalkan."; exit 1 ;; esac
fi
mkdir -p "$target" || exit 1

args=(restore "$snap" --target "$target")
[ -n "$include" ] && args+=(--include "$include")

echo "[INFO] Restore snapshot $snap -> $target"
if ! restic "${args[@]}"; then
    echo "[ERROR] Restore gagal." >&2
    exit 1
fi

echo "[OK] Selesai. Hasil di: $target"
echo "     Dump database (jika ada) berupa file di dalam folder tersebut."
