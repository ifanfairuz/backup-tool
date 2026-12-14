#!/usr/bin/env bash

# ==============================================================================
# Tarik snapshot dari repo restic sumber ke repo restic lokal (restic copy),
# lalu jalankan retention di repo lokal. Config: .config-pull (folder ini).
# Exit 0 jika sukses, 1 jika gagal.
# ==============================================================================

set -uo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Config, log, dan lock disimpan di PULL_DATA_DIR (default: folder skrip ini)
DATA_DIR="${PULL_DATA_DIR:-$DIR}"
CONFIG="${BACKUP_TOOL_PULL_CONFIG:-$DATA_DIR/.config-pull}"
LOG_FILE="$DATA_DIR/pull.log"

if [ ! -f "$CONFIG" ]; then
    echo "[ERROR] Config tidak ditemukan: $CONFIG (jalankan setup-pull.sh dulu)" >&2
    exit 2
fi
# shellcheck disable=SC1090
source "$CONFIG"

exec > >(tee -a "$LOG_FILE") 2>&1

exec 9>"$DATA_DIR/.pull.lock"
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
log "===== Mulai pull ====="
log "Sumber: $SRC_REPOSITORY -> Lokal: $LOCAL_REPOSITORY"

if restic copy; then
    log "[INFO] Copy selesai"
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
    else
        log "[ERROR] Retention gagal"
        failed=1
    fi
fi

log "===== Selesai: $([ "$failed" -eq 0 ] && echo sukses || echo GAGAL) ====="
exit "$failed"
