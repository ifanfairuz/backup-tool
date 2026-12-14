#!/usr/bin/env bash

# ==============================================================================
# Kirim notifikasi hasil backup satu target ke webhook (POST JSON).
#
# Pemakaian:
#   send-notification.sh <status> <stage> <name> <source> <snapshot_id> <size_bytes> <durasi_detik> <run_ts> [log_file] [failures]
#
#   name "run" = event ringkasan satu run backup (dikirim ke puller); failures = jumlah target gagal.
#
#   status       success | failed
#   stage        none | dump | backup | prune   (tahap yang gagal; none jika sukses)
#   name         nama target, mis. "mysql:appdb", "files:/var/www", "retention"
#   source       host sumber (host DB), atau host backup untuk folder
#   snapshot_id  ID snapshot restic; kosong jika tidak ada
#   size_bytes   data baru yang ditambahkan ke repo (data_added dari restic)
#
# Environment (dari .config):
#   NOTIFY_WEBHOOK_URL    URL lengkap endpoint ingest; kosong = notifikasi mati
#   NOTIFY_WEBHOOK_TOKEN  token Bearer (opsional)
#   NOTIFY_CHANNEL_PATH   channel_path event (default server:backup)
#
# Skrip ini tidak pernah membuat backup gagal: exit selalu 0, kegagalan kirim
# hanya dicetak sebagai [WARN].
# ==============================================================================

[ -n "$NOTIFY_WEBHOOK_URL" ] || exit 0

status="$1"; stage="$2"; name="$3"; source_host="$4"; snapshot_id="$5"
size_bytes="$6"; duration="$7"; run_ts="$8"; log_file="$9"; failures="${10:-0}"

NOTIFY_CHANNEL_PATH="${NOTIFY_CHANNEL_PATH:-server:backup}"

if ! command -v curl &> /dev/null; then
    echo "[WARN] Notifikasi dilewati: 'curl' tidak ditemukan."
    exit 0
fi

[[ "$size_bytes" =~ ^[0-9]+$ ]] || size_bytes=0
[[ "$duration" =~ ^[0-9]+$ ]] || duration=0
[[ "$failures" =~ ^[0-9]+$ ]] || failures=0

# Potong ke maksimal N karakter, lalu escape untuk string JSON
json_str() {
    local s="${1:0:$2}"
    s=$(printf '%s' "$s" | tr -d '\000-\010\013\014\016-\037')
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\r'/}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\t'/\\t}"
    printf '%s' "$s"
}

human_size() {
    numfmt --to=iec --suffix=B "$1" 2>/dev/null || echo "${1}B"
}

backup_host="$(hostname 2>/dev/null || echo unknown)"

if [ "$status" = "success" ]; then
    severity="info"
    title="Backup $name berhasil"
else
    severity="critical"
    title="Backup $name gagal (tahap: $stage)"
fi
title="${title//$'\n'/ }"

message="Host backup: $backup_host"$'\n'"Sumber: $source_host"$'\n'"Target: $name"$'\n'"Status: $status"
[ "$stage" != "none" ] && message+=$'\n'"Tahap gagal: $stage"
[ -n "$snapshot_id" ] && message+=$'\n'"Snapshot: $snapshot_id"
message+=$'\n'"Data baru di repo: $(human_size "$size_bytes")"
message+=$'\n'"Durasi: ${duration}s"
if [ "$status" != "success" ] && [ -n "$log_file" ] && [ -f "$log_file" ]; then
    message+=$'\n\n'"Log terakhir:"$'\n'"$(tail -n 5 "$log_file" 2>/dev/null)"
fi

occurred_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
idem_key="backup-${backup_host}-${name}-${run_ts}"

body=$(printf '{"idempotency_key":"%s","channel_path":"%s","severity":"%s","occurred_at":"%s","title":"%s","message":"%s","metadata":{"backup_host":"%s","source":"%s","target":"%s","stage":"%s","snapshot_id":"%s","size_bytes":%s,"duration_seconds":%s,"failures":%s}}' \
    "$(json_str "$idem_key" 200)" \
    "$(json_str "$NOTIFY_CHANNEL_PATH" 200)" \
    "$severity" \
    "$occurred_at" \
    "$(json_str "$title" 200)" \
    "$(json_str "$message" 4000)" \
    "$(json_str "$backup_host" 500)" \
    "$(json_str "$source_host" 500)" \
    "$(json_str "$name" 500)" \
    "$(json_str "$stage" 500)" \
    "$(json_str "$snapshot_id" 500)" \
    "$size_bytes" \
    "$duration" \
    "$failures")

# Token lewat config curl (process substitution) agar tidak tampil di daftar proses
curl_cfg() {
    printf 'header = "Content-Type: application/json"\n'
    if [ -n "$NOTIFY_WEBHOOK_TOKEN" ]; then
        local t="${NOTIFY_WEBHOOK_TOKEN//\\/\\\\}"
        t="${t//\"/\\\"}"
        printf 'header = "Authorization: Bearer %s"\n' "$t"
    fi
}

if err=$(printf '%s' "$body" | curl -fsS --max-time 10 -X POST -o /dev/null \
        -K <(curl_cfg) --data-binary @- "$NOTIFY_WEBHOOK_URL" 2>&1); then
    echo "[INFO] Notifikasi terkirim untuk target: $name"
else
    echo "[WARN] Gagal mengirim notifikasi untuk target '$name': $err"
fi

exit 0
