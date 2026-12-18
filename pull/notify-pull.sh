#!/usr/bin/env bash

# ==============================================================================
# Kirim ringkasan satu run pull ke webhook (POST JSON). Dipanggil oleh pull.sh.
#
#   notify-pull.sh <repo_name> <copy:ok|failed> <retention:ok|failed|skipped> \
#                  <new_snapshots> <duration_s> <run_ts> <log_file>
#
# Environment: NOTIFY_WEBHOOK_URL (kosong = mati), NOTIFY_WEBHOOK_TOKEN,
#              NOTIFY_CHANNEL_PATH (default server:puller)
# Tidak pernah membuat pull gagal: exit selalu 0.
# ==============================================================================

[ -n "${NOTIFY_WEBHOOK_URL:-}" ] || exit 0

repo="${1:-default}"; copy="${2:-failed}"; retention="${3:-skipped}"; new="${4:-0}"
duration="${5:-0}"; run_ts="${6:-}"; log_file="${7:-}"
NOTIFY_CHANNEL_PATH="${NOTIFY_CHANNEL_PATH:-server:puller}"

command -v curl > /dev/null 2>&1 || { echo "[WARN] Notifikasi dilewati: 'curl' tidak ditemukan."; exit 0; }
[[ "$new" =~ ^[0-9]+$ ]] || new=0
[[ "$duration" =~ ^[0-9]+$ ]] || duration=0

json_str() { # string maks_panjang
    local s="${1:0:$2}"
    s=$(printf '%s' "$s" | tr -d '\000-\010\013\014\016-\037')
    s="${s//\\/\\\\}"; s="${s//\"/\\\"}"; s="${s//$'\r'/}"
    s="${s//$'\n'/\\n}"; s="${s//$'\t'/\\t}"
    printf '%s' "$s"
}

curl_cfg() {
    printf 'header = "Content-Type: application/json"\n'
    if [ -n "${NOTIFY_WEBHOOK_TOKEN:-}" ]; then
        local t="${NOTIFY_WEBHOOK_TOKEN//\\/\\\\}"
        printf 'header = "Authorization: Bearer %s"\n' "${t//\"/\\\"}"
    fi
}

host="$(hostname 2> /dev/null || echo unknown)"
if [ "$copy" = ok ] && [ "$retention" != failed ]; then
    severity=info; status=success; title="Pull $repo berhasil: $new snapshot baru"
else
    severity=critical; status=failed; title="Pull $repo gagal"
fi

message="Host puller: $host"$'\n'"Repo: $repo"$'\n'"Status: $status"
message+=$'\n'"Copy: $copy"$'\n'"Snapshot baru: $new"$'\n'"Retention: $retention"$'\n'"Durasi: ${duration}s"
if [ "$status" = failed ] && [ -n "$log_file" ] && [ -f "$log_file" ]; then
    message+=$'\n\n'"Log terakhir:"$'\n'"$(tail -n 5 "$log_file" 2> /dev/null)"
fi

body=$(printf '{"idempotency_key":"%s","channel_path":"%s","severity":"%s","occurred_at":"%s","title":"%s","message":"%s","metadata":{"puller_host":"%s","repo":"%s","status":"%s","copy":"%s","retention":"%s","new_snapshots":%s,"duration_seconds":%s}}' \
    "$(json_str "pull-${host}-${repo}-${run_ts}" 200)" "$(json_str "$NOTIFY_CHANNEL_PATH" 200)" \
    "$severity" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$(json_str "$title" 200)" "$(json_str "$message" 4000)" \
    "$(json_str "$host" 500)" "$(json_str "$repo" 100)" "$status" "$(json_str "$copy" 20)" \
    "$(json_str "$retention" 20)" "$new" "$duration")

if err=$(printf '%s' "$body" | curl -fsS --max-time 10 -X POST -o /dev/null \
        -K <(curl_cfg) --data-binary @- "$NOTIFY_WEBHOOK_URL" 2>&1); then
    echo "[INFO] Notifikasi pull terkirim: $repo"
else
    echo "[WARN] Gagal mengirim notifikasi pull '$repo': $err"
fi
exit 0
