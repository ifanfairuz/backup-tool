#!/usr/bin/env bash

# ==============================================================================
# Tarik snapshot dari repo restic sumber ke repo restic lokal (restic copy),
# lalu jalankan retention di repo lokal.
#
#   pull.sh            config .config-pull (mode satu repo)
#   pull.sh <nama>     config .config-pull-<nama>, log pull-<nama>.log
#
# Exit 0 jika sukses, 1 jika gagal, 2 jika config/argumen salah.
# ==============================================================================

set -uo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Config, log, dan lock disimpan di PULL_DATA_DIR (default: folder skrip ini)
DATA_DIR="${PULL_DATA_DIR:-$DIR}"
NAME="${1:-}"
if [ -n "$NAME" ] && ! [[ "$NAME" =~ ^[A-Za-z0-9_-]{1,32}$ ]]; then
    echo "[ERROR] Nama repo tidak valid: $NAME (1-32 karakter A-Z a-z 0-9 _ -)" >&2
    exit 2
fi
SUFFIX="${NAME:+-$NAME}"
CONFIG="${BACKUP_TOOL_PULL_CONFIG:-$DATA_DIR/.config-pull$SUFFIX}"
LOG_FILE="$DATA_DIR/pull$SUFFIX.log"

if [ ! -f "$CONFIG" ]; then
    echo "[ERROR] Config tidak ditemukan: $CONFIG (jalankan setup-pull.sh${NAME:+ $NAME} dulu)" >&2
    exit 2
fi
# shellcheck disable=SC1090
source "$CONFIG"
# Notifikasi global (satu file untuk semua repo), diisi oleh setup-pull.sh
NOTIFY_FILE="${PULL_NOTIFY_CONFIG:-$DATA_DIR/.config-notify}"
# shellcheck disable=SC1090
[ -f "$NOTIFY_FILE" ] && source "$NOTIFY_FILE"

exec > >(tee -a "$LOG_FILE") 2>&1

exec 9>"$DATA_DIR/.pull$SUFFIX.lock"
if ! flock -n 9; then
    echo "[WARN] Pull lain masih berjalan, run ini dilewati."
    exit 0
fi

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }

export RESTIC_REPOSITORY="$LOCAL_REPOSITORY" RESTIC_PASSWORD="$LOCAL_PASSWORD"
export RESTIC_FROM_REPOSITORY="$SRC_REPOSITORY" RESTIC_FROM_PASSWORD="$SRC_PASSWORD"
[ -n "${AWS_ACCESS_KEY_ID:-}" ] && export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
[ -n "${AWS_DEFAULT_REGION:-}" ] && export AWS_DEFAULT_REGION

failed=0
copy_status=failed; retention_status=skipped; new_snaps=0
run_ts="$(date +%Y%m%d%H%M%S)"
copy_out="$(mktemp)"
trap 'rm -f "$copy_out"' EXIT
log "===== Mulai pull ====="
log "Sumber: $SRC_REPOSITORY -> Lokal: $LOCAL_REPOSITORY"

# Buang lock basi di repo lokal (run sebelumnya terbunuh); flock di atas menjamin tidak ada pull lain.
restic unlock >/dev/null 2>&1 || log "[WARN] restic unlock gagal (dilanjutkan)"

restic copy 2>&1 | tee "$copy_out"
if [ "${PIPESTATUS[0]}" -eq 0 ]; then
    copy_status=ok
    new_snaps="$(grep -Ec '^snapshot [0-9a-f]+ saved' "$copy_out" || true)"
    log "[INFO] Copy selesai ($new_snaps snapshot baru)"
else
    log "[ERROR] restic copy gagal"
    failed=1
fi

forget_args=()
[ -n "${KEEP_DAILY:-}" ]   && forget_args+=(--keep-daily "$KEEP_DAILY")
[ -n "${KEEP_WEEKLY:-}" ]  && forget_args+=(--keep-weekly "$KEEP_WEEKLY")
[ -n "${KEEP_MONTHLY:-}" ] && forget_args+=(--keep-monthly "$KEEP_MONTHLY")
[ -n "${KEEP_YEARLY:-}" ]  && forget_args+=(--keep-yearly "$KEEP_YEARLY")

# Retention hanya dijalankan jika copy sukses, agar kegagalan copy tidak
# ikut menghapus snapshot lama di lokal.
if [ "$failed" -eq 0 ] && [ "${#forget_args[@]}" -gt 0 ]; then
    log "[INFO] Retention lokal (forget --prune)"
    # RESTIC_FROM_* tidak dipakai forget, tapi dikosongkan agar jelas hanya lokal yang disentuh
    if env -u RESTIC_FROM_REPOSITORY -u RESTIC_FROM_PASSWORD \
        restic forget --prune --group-by host,tags,paths "${forget_args[@]}"; then
        log "[INFO] Retention selesai"
        retention_status=ok
    else
        log "[ERROR] Retention gagal"
        retention_status=failed
        failed=1
    fi
fi

log "===== Selesai: $([ "$failed" -eq 0 ] && echo sukses || echo GAGAL) ====="

# Satu notifikasi ringkasan per run (kosongkan NOTIFY_WEBHOOK_URL untuk mematikan)
if [ -n "${NOTIFY_WEBHOOK_URL:-}" ]; then
    NOTIFY_SCRIPT="${PULL_NOTIFY_SCRIPT:-$DIR/notify-pull.sh}"
    NOTIFY_WEBHOOK_URL="$NOTIFY_WEBHOOK_URL" NOTIFY_WEBHOOK_TOKEN="${NOTIFY_WEBHOOK_TOKEN:-}" \
        NOTIFY_CHANNEL_PATH="${NOTIFY_CHANNEL_PATH:-server:puller}" \
        bash "$NOTIFY_SCRIPT" "${NAME:-default}" "$copy_status" "$retention_status" "$new_snaps" \
        "$SECONDS" "$run_ts" "$LOG_FILE"
fi
exit "$failed"
