#!/usr/bin/env bash

# ==============================================================================
# Setup interaktif "pull": tarik snapshot dari repo restic yang ada (sumber)
# ke repo restic lokal memakai `restic copy`.
#
#   setup-pull.sh            menulis .config-pull (mode satu repo)
#   setup-pull.sh <nama>     menulis .config-pull-<nama> dan mendaftarkan repo
#                            ke repos.json (webhook /webhook/<nama> + token)
# ==============================================================================

# Subshell ( ... ) dipakai sengaja agar export kredensial restic/AWS tidak bocor ke
# bagian skrip lain, jadi SC2030/SC2031 (perubahan variabel lokal di subshell) tidak relevan.
# shellcheck disable=SC2030,SC2031
set -uo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DATA_DIR="${PULL_DATA_DIR:-$DIR}"   # PULL_DATA_DIR: lokasi data (mis. volume Docker)
NAME="${1:-}"
if [ -n "$NAME" ] && ! [[ "$NAME" =~ ^[A-Za-z0-9_-]{1,32}$ ]]; then
    echo "[ERROR] Nama repo tidak valid: $NAME (1-32 karakter A-Z a-z 0-9 _ -)" >&2
    exit 2
fi
CONFIG="$DATA_DIR/.config-pull${NAME:+-$NAME}"
REPOS_FILE="$DATA_DIR/repos.json"

# ---------- helper ----------------------------------------------------------

abort() { echo; echo "Dibatalkan."; exit 1; }

ask() { # prompt default -> REPLY
    local prompt="$1" def="${2:-}"
    if [ -n "$def" ]; then read -r -p "$prompt [$def]: " REPLY || abort; else read -r -p "$prompt: " REPLY || abort; fi
    REPLY="${REPLY:-$def}"
}

ask_required() { # prompt default
    while :; do
        ask "$1" "${2:-}"
        [ -n "$REPLY" ] && return
        echo "  Wajib diisi."
    done
}

ask_optional() { # prompt default -> REPLY ("-" = kosong)
    ask "$1" "${2:-}"
    if [ "$REPLY" = "-" ]; then REPLY=""; fi
}

ask_secret() { # prompt nilai_lama -> REPLY
    local old="${2:-}" hint=""
    [ -n "$old" ] && hint=" [Enter = tetap, - = kosongkan]"
    read -r -s -p "$1$hint: " REPLY || abort
    echo
    [ -n "$old" ] || return 0
    case "$REPLY" in
        "") REPLY="$old" ;;
        -) REPLY="" ;;
    esac
}

ask_yn() { # prompt default(y|n)
    local def="${2:-y}" hint
    [ "$def" = "y" ] && hint="Y/n" || hint="y/N"
    while :; do
        read -r -p "$1 [$hint]: " REPLY || abort
        REPLY="${REPLY:-$def}"
        case "${REPLY,,}" in
            y | yes | ya) return 0 ;;
            n | no | tidak) return 1 ;;
        esac
    done
}

ask_choice_def() { # prompt default_no opsi... -> REPLY (nomor terpilih)
    local prompt="$1" def="$2"; shift 2
    local i=1 o
    echo "$prompt"
    for o in "$@"; do echo "  $i) $o"; i=$((i + 1)); done
    while :; do
        read -r -p "Pilihan [1-$#]${def:+ [$def]}: " REPLY || abort
        REPLY="${REPLY:-$def}"
        [[ "$REPLY" =~ ^[0-9]+$ ]] && [ "$REPLY" -ge 1 ] && [ "$REPLY" -le "$#" ] && return
    done
}

ask_number() { # prompt default(boleh kosong) -> REPLY ("-" = kosong)
    while :; do
        ask_optional "$1" "${2:-}"
        [[ -z "$REPLY" || "$REPLY" =~ ^[0-9]+$ ]] && return
        echo "  Masukkan angka."
    done
}

CFG_LINES=()
cfg() { CFG_LINES+=("$(printf '%s=%q' "$1" "$2")"); }
section() { echo; echo "== $* =="; }

# ---------- dependensi ------------------------------------------------------

section "Pengecekan dependensi"

if ! command -v restic &> /dev/null; then
    echo "  [--] restic tidak ditemukan"
    echo "Pasang dulu: apt install restic   (atau https://restic.readthedocs.io/en/stable/020_installation.html)"
    exit 1
fi
echo "  [ok] restic"

restic_ver="$(restic version | sed -n 's/^restic \([0-9]*\.[0-9]*\).*/\1/p')"
major="${restic_ver%%.*}"; minor="${restic_ver##*.}"
if [ "${major:-0}" -eq 0 ] && [ "${minor:-0}" -lt 14 ]; then
    echo "[ERROR] restic $restic_ver terlalu lama. Dibutuhkan >= 0.14."
    exit 1
fi

# ---------- muat config lama -------------------------------------------------

# Kunci yang dikelola setup; baris lain di config dipertahankan apa adanya.
# NOTIFY_* tidak lagi per repo (global di .config-notify), jadi dibuang dari config repo.
KNOWN_KEYS='SRC_REPOSITORY|SRC_PASSWORD|AWS_ACCESS_KEY_ID|AWS_SECRET_ACCESS_KEY|AWS_DEFAULT_REGION'
KNOWN_KEYS+='|LOCAL_REPOSITORY|LOCAL_PASSWORD|KEEP_(DAILY|WEEKLY|MONTHLY|YEARLY)'
KNOWN_KEYS+='|NOTIFY_WEBHOOK_URL|NOTIFY_WEBHOOK_TOKEN|NOTIFY_CHANNEL_PATH'

# Buang nilai dari environment shell supaya tidak ikut tersimpan.
for v in $(compgen -v | grep -E "^($KNOWN_KEYS)\$"); do unset "$v"; done

extra_lines=()
if [ -f "$CONFIG" ]; then
    # shellcheck disable=SC1090
    source "$CONFIG"
    while IFS= read -r line || [ -n "$line" ]; do
        [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
        [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?($KNOWN_KEYS)= ]] && continue
        extra_lines+=("$line")
    done < "$CONFIG"
    cp -p "$CONFIG" "$CONFIG.bak"
    echo
    echo "Config ditemukan ($(basename "$CONFIG")), Enter untuk mempertahankan nilai. Cadangan: $(basename "$CONFIG").bak"
fi

# Notifikasi bersifat global (satu file untuk semua repo).
NOTIFY_FILE="$DATA_DIR/.config-notify"
g_url=""; g_token=""; g_channel=""
if [ -f "$NOTIFY_FILE" ]; then
    g_url="$( source "$NOTIFY_FILE" > /dev/null 2>&1; printf '%s' "${NOTIFY_WEBHOOK_URL:-}" )"
    g_token="$( source "$NOTIFY_FILE" > /dev/null 2>&1; printf '%s' "${NOTIFY_WEBHOOK_TOKEN:-}" )"
    g_channel="$( source "$NOTIFY_FILE" > /dev/null 2>&1; printf '%s' "${NOTIFY_CHANNEL_PATH:-}" )"
fi

# ---------- repo sumber -----------------------------------------------------

section "Repository sumber (yang ditarik)"

old_repo="${SRC_REPOSITORY:-}"
old_kind=""
case "$old_repo" in
    "") ;;
    s3:*) old_kind=1 ;;
    sftp://*) old_kind=5 ;;
    sftp:*) old_kind=2 ;;
    /*) old_kind=3 ;;
    rclone:*) old_kind=4 ;;
    *) old_kind=5 ;;
esac

backends=("S3 / S3-compatible" "SFTP / SSH" "Lokal / mounted disk" "rclone")
[ "$old_kind" = 5 ] && backends+=("Pertahankan: $old_repo")
ask_choice_def "Backend repository sumber:" "$old_kind" "${backends[@]}"
kind="$REPLY"

# Nilai lama hanya berlaku bila backend tidak diganti.
aws_key=""; aws_secret=""; aws_region=""
old_endpoint=""; old_bucket=""; old_prefix=""; old_host=""; old_user=""; old_path=""
src_pass_old=""
if [ "$kind" = "$old_kind" ]; then
    aws_key="${AWS_ACCESS_KEY_ID:-}"; aws_secret="${AWS_SECRET_ACCESS_KEY:-}"; aws_region="${AWS_DEFAULT_REGION:-}"
    src_pass_old="${SRC_PASSWORD:-}"
    case "$kind" in
        1)
            rest="${old_repo#s3:}"; old_scheme=""
            [[ "$rest" == *://* ]] && { old_scheme="${rest%%://*}://"; rest="${rest#*://}"; }
            old_endpoint="$old_scheme${rest%%/*}"
            [[ "$rest" == */* ]] && rest="${rest#*/}" || rest=""
            old_bucket="${rest%%/*}"
            [[ "$rest" == */* ]] && old_prefix="${rest#*/}"
            ;;
        2)
            rest="${old_repo#sftp:}"
            [[ "$rest" == *@* ]] && { old_user="${rest%%@*}"; rest="${rest#*@}"; }
            old_host="${rest%%:*}"; old_path="${rest#*:}"
            ;;
        3) old_path="$old_repo" ;;
        4) old_path="${old_repo#rclone:}" ;;
    esac
fi

case "$kind" in
    1)
        ask_required "Endpoint (mis. https://s3.amazonaws.com)" "$old_endpoint"; new_endpoint="$REPLY"
        endpoint="${REPLY#https://}"; endpoint="${endpoint#http://}"; endpoint="${endpoint%/}"
        scheme="https"; [[ "$REPLY" == http://* ]] && scheme="http"
        ask_required "Bucket" "$old_bucket"; bucket="$REPLY"
        ask_optional "Prefix/folder di dalam bucket (opsional)" "$old_prefix"; new_prefix="$REPLY"; prefix="${REPLY#/}"
        src_repo="s3:$scheme://$endpoint/$bucket${prefix:+/$prefix}"
        if [ "$old_kind" = 1 ] && [ "$new_endpoint" = "$old_endpoint" ] \
            && [ "$bucket" = "$old_bucket" ] && [ "$new_prefix" = "$old_prefix" ]; then
            src_repo="$old_repo"
        fi
        ask_required "AWS_ACCESS_KEY_ID" "$aws_key"; aws_key="$REPLY"
        ask_secret "AWS_SECRET_ACCESS_KEY" "$aws_secret"; aws_secret="$REPLY"
        ask_optional "Region (opsional)" "$aws_region"; aws_region="$REPLY"
        ;;
    2)
        ask_required "Host SFTP" "$old_host"; sftp_host="$REPLY"
        ask_required "User" "${old_user:-$USER}"; sftp_user="$REPLY"
        ask_required "Path repo di server" "$old_path"; sftp_path="$REPLY"
        src_repo="sftp:$sftp_user@$sftp_host:$sftp_path"
        if [ "$old_kind" = 2 ] && [ "$sftp_host" = "$old_host" ] \
            && [ "$sftp_user" = "${old_user:-$USER}" ] && [ "$sftp_path" = "$old_path" ]; then
            src_repo="$old_repo"
        fi
        echo "  Catatan: SFTP memakai kunci SSH; pastikan login tanpa password sudah jalan."
        ;;
    3)
        ask_required "Path repo sumber" "$old_path"; src_repo="$REPLY"
        ;;
    4)
        command -v rclone &> /dev/null || echo "  [WARN] rclone belum terpasang; pasang sebelum pull."
        ask_required "Remote rclone dan path (mis. b2:bucket/restic)" "$old_path"; src_repo="rclone:$REPLY"
        ;;
    5)
        src_repo="$old_repo"
        src_pass_old="${SRC_PASSWORD:-}"
        ;;
esac
ask_secret "Password repository sumber" "$src_pass_old"; src_pass="$REPLY"
[ -n "$src_pass" ] || { echo "[ERROR] Password sumber wajib diisi."; exit 1; }

cfg SRC_REPOSITORY "$src_repo"
cfg SRC_PASSWORD "$src_pass"
if [ -n "$aws_key" ]; then
    cfg AWS_ACCESS_KEY_ID "$aws_key"
    cfg AWS_SECRET_ACCESS_KEY "$aws_secret"
    [ -n "$aws_region" ] && cfg AWS_DEFAULT_REGION "$aws_region"
fi

# ---------- repo lokal ------------------------------------------------------

section "Repository lokal (tujuan)"

ask_required "Path repo lokal" "${LOCAL_REPOSITORY:-$HOME/backup-tool-repo}"; local_repo="$REPLY"
if [ "$local_repo" = "${LOCAL_REPOSITORY:-}" ] && [ -n "${LOCAL_PASSWORD:-}" ]; then
    ask_secret "Password repo lokal" "$LOCAL_PASSWORD"; local_pass="$REPLY"
    [ -n "$local_pass" ] || { echo "[ERROR] Password lokal wajib diisi."; exit 1; }
else
    while :; do
        ask_secret "Password repo lokal (boleh beda dari sumber)"; local_pass="$REPLY"
        ask_secret "Ulangi password"
        [ -n "$local_pass" ] && [ "$REPLY" = "$local_pass" ] && break
        echo "  Kosong atau tidak sama, ulangi."
    done
fi
cfg LOCAL_REPOSITORY "$local_repo"
cfg LOCAL_PASSWORD "$local_pass"

# ---------- retention -------------------------------------------------------

section "Retention repo lokal"
echo "Hanya berlaku di repo lokal. Kosongkan semuanya untuk menyimpan semua snapshot (tanpa prune)."
ask_number "keep-daily" "${KEEP_DAILY-7}"; cfg KEEP_DAILY "$REPLY"
ask_number "keep-weekly" "${KEEP_WEEKLY-4}"; cfg KEEP_WEEKLY "$REPLY"
ask_number "keep-monthly" "${KEEP_MONTHLY-6}"; cfg KEEP_MONTHLY "$REPLY"
ask_number "keep-yearly" "${KEEP_YEARLY-1}"; cfg KEEP_YEARLY "$REPLY"

# ---------- notifikasi (global) ---------------------------------------------

section "Notifikasi webhook (berlaku untuk semua repo)"
echo "Satu ringkasan dikirim di akhir setiap pull. Disimpan di $(basename "$NOTIFY_FILE"), dipakai bersama semua repo."
notify_def=n; [ -n "$g_url" ] && notify_def=y
n_url=""; n_token=""; n_channel=""
if ask_yn "Aktifkan notifikasi?" "$notify_def"; then
    ask_required "URL webhook" "$g_url"; n_url="$REPLY"
    ask_secret "Token Bearer (kosong jika tidak perlu)" "$g_token"; n_token="$REPLY"
    ask "channel_path" "${g_channel:-server:puller}"; n_channel="$REPLY"
fi

# ---------- tulis config ----------------------------------------------------

( umask 077; printf '# Dibuat oleh setup-pull.sh pada %s\n' "$(date '+%F %T')" > "$CONFIG"
  printf '%s\n' "${CFG_LINES[@]}" >> "$CONFIG"
  [ "${#extra_lines[@]}" -gt 0 ] && printf '%s\n' "${extra_lines[@]}" >> "$CONFIG"
  printf '# Dibuat oleh setup-pull.sh pada %s\nNOTIFY_WEBHOOK_URL=%q\nNOTIFY_WEBHOOK_TOKEN=%q\nNOTIFY_CHANNEL_PATH=%q\n' \
      "$(date '+%F %T')" "$n_url" "$n_token" "$n_channel" > "$NOTIFY_FILE" )
chmod 600 "$NOTIFY_FILE"
chmod 600 "$CONFIG"
echo
echo "[OK] Config ditulis ke $CONFIG (permission 600)"

# ---------- tes sumber & init lokal ------------------------------------------

section "Pengecekan repository"

run_src() { # perintah restic untuk repo sumber
    (
        export RESTIC_REPOSITORY="$src_repo" RESTIC_PASSWORD="$src_pass"
        [ -n "$aws_key" ] && export AWS_ACCESS_KEY_ID="$aws_key" AWS_SECRET_ACCESS_KEY="$aws_secret"
        [ -n "$aws_region" ] && export AWS_DEFAULT_REGION="$aws_region"
        restic "$@"
    )
}

if ! run_src cat config > /dev/null; then
    echo "[ERROR] Repo sumber tidak bisa dibuka (cek URL, kredensial, password)."
    echo "        Config sudah tersimpan; perbaiki lewat setup ulang."
    exit 1
fi
echo "[OK] Repo sumber bisa dibuka."

if RESTIC_REPOSITORY="$local_repo" RESTIC_PASSWORD="$local_pass" restic cat config &> /dev/null; then
    echo "[OK] Repo lokal sudah ada."
else
    echo "Repo lokal belum ada; membuat (chunker params disamakan dengan sumber)."
    (
        export RESTIC_REPOSITORY="$local_repo" RESTIC_PASSWORD="$local_pass"
        export RESTIC_FROM_REPOSITORY="$src_repo" RESTIC_FROM_PASSWORD="$src_pass"
        [ -n "$aws_key" ] && export AWS_ACCESS_KEY_ID="$aws_key" AWS_SECRET_ACCESS_KEY="$aws_secret"
        [ -n "$aws_region" ] && export AWS_DEFAULT_REGION="$aws_region"
        restic init --copy-chunker-params
    ) || { echo "[ERROR] restic init gagal."; exit 1; }
fi

# ---------- daftarkan ke repos.json ------------------------------------------

register_repo() {
    local token entry
    if [ -f "$REPOS_FILE" ] && command -v jq &> /dev/null \
        && jq -e --arg n "$NAME" 'any(.[]; .name == $n)' "$REPOS_FILE" &> /dev/null; then
        echo "[OK] Repo '$NAME' sudah ada di $REPOS_FILE (token tidak diubah)."
        return
    fi
    token="$(openssl rand -hex 16 2> /dev/null || od -An -tx1 -N16 /dev/urandom | tr -d ' \n')"
    entry="{\"name\":\"$NAME\",\"token\":\"$token\"}"
    if [ ! -f "$REPOS_FILE" ]; then
        ( umask 077; printf '[%s]\n' "$entry" > "$REPOS_FILE" )
    elif command -v jq &> /dev/null; then
        ( umask 077; jq --argjson e "$entry" '. + [$e]' "$REPOS_FILE" > "$REPOS_FILE.tmp" ) \
            && mv "$REPOS_FILE.tmp" "$REPOS_FILE"
    else
        echo "[WARN] jq tidak ada; tambahkan entri ini ke $REPOS_FILE secara manual:"
        echo "       $entry"
    fi
    echo "[OK] Repo '$NAME' didaftarkan di $REPOS_FILE"
    echo "     Webhook : /webhook/$NAME"
    echo "     Token   : $token   (isi sebagai PULL_WEBHOOK_TOKEN di backup)"
}

[ -n "$NAME" ] && register_repo

chmod +x "$DIR/pull.sh" 2> /dev/null
echo
echo "Selesai. Jalankan manual: $DIR/pull.sh${NAME:+ $NAME}"
