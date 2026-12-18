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

ask() { # prompt default -> REPLY
    local prompt="$1" def="${2:-}"
    if [ -n "$def" ]; then read -r -p "$prompt [$def]: " REPLY; else read -r -p "$prompt: " REPLY; fi
    REPLY="${REPLY:-$def}"
}

ask_required() {
    while :; do
        ask "$1" "${2:-}"
        [ -n "$REPLY" ] && return
        echo "  Wajib diisi."
    done
}

ask_secret() { read -r -s -p "$1: " REPLY; echo; }

ask_yn() { # prompt default(y|n)
    local def="${2:-y}" hint
    [ "$def" = "y" ] && hint="Y/n" || hint="y/N"
    while :; do
        read -r -p "$1 [$hint]: " REPLY
        REPLY="${REPLY:-$def}"
        case "${REPLY,,}" in
            y | yes | ya) return 0 ;;
            n | no | tidak) return 1 ;;
        esac
    done
}

ask_choice() { # prompt opsi...
    local prompt="$1"; shift
    local i=1 o
    echo "$prompt"
    for o in "$@"; do echo "  $i) $o"; i=$((i + 1)); done
    while :; do
        read -r -p "Pilihan [1-$#]: " REPLY
        [[ "$REPLY" =~ ^[0-9]+$ ]] && [ "$REPLY" -ge 1 ] && [ "$REPLY" -le "$#" ] && return
    done
}

ask_number() {
    while :; do
        ask "$1" "${2:-}"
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

if [ -f "$CONFIG" ]; then
    echo
    ask_yn "$(basename "$CONFIG") sudah ada. Timpa? (cadangan disimpan sebagai $(basename "$CONFIG").bak)" n || { echo "Dibatalkan."; exit 0; }
    cp -p "$CONFIG" "$CONFIG.bak"
fi

# ---------- repo sumber -----------------------------------------------------

section "Repository sumber (yang ditarik)"

aws_key=""; aws_secret=""; aws_region=""
ask_choice "Backend repository sumber:" "S3 / S3-compatible" "SFTP / SSH" "Lokal / mounted disk" "rclone"
case "$REPLY" in
    1)
        ask_required "Endpoint (mis. https://s3.amazonaws.com)"
        endpoint="${REPLY#https://}"; endpoint="${endpoint#http://}"; endpoint="${endpoint%/}"
        scheme="https"; [[ "$REPLY" == http://* ]] && scheme="http"
        ask_required "Bucket"; bucket="$REPLY"
        ask "Prefix/folder di dalam bucket (opsional)" ""; prefix="${REPLY#/}"
        src_repo="s3:$scheme://$endpoint/$bucket${prefix:+/$prefix}"
        ask_required "AWS_ACCESS_KEY_ID"; aws_key="$REPLY"
        ask_secret "AWS_SECRET_ACCESS_KEY"; aws_secret="$REPLY"
        ask "Region (opsional)" ""; aws_region="$REPLY"
        ;;
    2)
        ask_required "Host SFTP"; sftp_host="$REPLY"
        ask_required "User" "$USER"; sftp_user="$REPLY"
        ask_required "Path repo di server"; sftp_path="$REPLY"
        src_repo="sftp:$sftp_user@$sftp_host:$sftp_path"
        echo "  Catatan: SFTP memakai kunci SSH; pastikan login tanpa password sudah jalan."
        ;;
    3)
        ask_required "Path repo sumber"; src_repo="$REPLY"
        ;;
    4)
        command -v rclone &> /dev/null || echo "  [WARN] rclone belum terpasang; pasang sebelum pull."
        ask_required "Remote rclone dan path (mis. b2:bucket/restic)"; src_repo="rclone:$REPLY"
        ;;
esac
ask_secret "Password repository sumber"; src_pass="$REPLY"

cfg SRC_REPOSITORY "$src_repo"
cfg SRC_PASSWORD "$src_pass"
if [ -n "$aws_key" ]; then
    cfg AWS_ACCESS_KEY_ID "$aws_key"
    cfg AWS_SECRET_ACCESS_KEY "$aws_secret"
    [ -n "$aws_region" ] && cfg AWS_DEFAULT_REGION "$aws_region"
fi

# ---------- repo lokal ------------------------------------------------------

section "Repository lokal (tujuan)"

ask_required "Path repo lokal" "$HOME/backup-tool-repo"; local_repo="$REPLY"
while :; do
    ask_secret "Password repo lokal (boleh beda dari sumber)"; local_pass="$REPLY"
    ask_secret "Ulangi password"
    [ -n "$local_pass" ] && [ "$REPLY" = "$local_pass" ] && break
    echo "  Kosong atau tidak sama, ulangi."
done
cfg LOCAL_REPOSITORY "$local_repo"
cfg LOCAL_PASSWORD "$local_pass"

# ---------- retention -------------------------------------------------------

section "Retention repo lokal"
echo "Hanya berlaku di repo lokal. Kosongkan semuanya untuk menyimpan semua snapshot (tanpa prune)."
ask_number "keep-daily" 7;   cfg KEEP_DAILY "$REPLY"
ask_number "keep-weekly" 4;  cfg KEEP_WEEKLY "$REPLY"
ask_number "keep-monthly" 6; cfg KEEP_MONTHLY "$REPLY"
ask_number "keep-yearly" 1;  cfg KEEP_YEARLY "$REPLY"

# ---------- notifikasi ------------------------------------------------------

section "Notifikasi webhook"
echo "Satu ringkasan dikirim di akhir setiap pull repo ini (hasil copy, snapshot baru, retention)."
if ask_yn "Aktifkan notifikasi?" n; then
    ask_required "URL webhook"; cfg NOTIFY_WEBHOOK_URL "$REPLY"
    ask_secret "Token Bearer (kosong jika tidak perlu)"; cfg NOTIFY_WEBHOOK_TOKEN "$REPLY"
    ask "channel_path" "server:puller"; cfg NOTIFY_CHANNEL_PATH "$REPLY"
fi

# ---------- tulis config ----------------------------------------------------

( umask 077; printf '# Dibuat oleh setup-pull.sh pada %s\n' "$(date '+%F %T')" > "$CONFIG"
  printf '%s\n' "${CFG_LINES[@]}" >> "$CONFIG" )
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
