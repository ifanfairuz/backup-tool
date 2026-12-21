#!/usr/bin/env bash
# Uji backup.sh: satu notifikasi ringkasan per run, dikirim setelah pemicu puller.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fails=0 ok=1 T=""
fail() { echo "    $*"; ok=0; }

new_env() {
    T="$(mktemp -d)"; mkdir "$T/bin"
    cp "$ROOT/backup.sh" "$ROOT/send-notification.sh" "$T/"
    cat > "$T/bin/restic" <<'R'
#!/bin/sh
echo "$*" >> "$T_DIR/calls"
case "$1" in
  unlock) [ "${UNLOCK_FAIL:-0}" = 1 ] && exit 1; exit 0 ;;
  backup)
    # gagal jika path target ada di RESTIC_FAIL_PATH
    for a in "$@"; do [ "$a" = "${RESTIC_FAIL_PATH:-//none}" ] && exit 1; done
    echo '{"message_type":"summary","snapshot_id":"abc","data_added":10}'; exit 0 ;;
esac
exit 0
R
    cat > "$T/bin/curl" <<'C'
#!/bin/sh
body=$(cat)
url=""; for a in "$@"; do case "$a" in http*) url="$a" ;; esac; done
[ "$url" = "$CURL_FAIL_URL" ] && { echo "boom" >&2; exit 22; }
printf '%s %s\n' "$url" "$body" >> "$T_DIR/bodies"
exit 0
C
    chmod +x "$T/bin"/*
    {
        echo 'RESTIC_REPOSITORY=/nonexistent'; echo 'RESTIC_PASSWORD=x'
        echo 'T_COUNT=2'
        echo 'T1_TYPE=files'; echo 'T1_PATH=/p1'; echo 'T1_EXCLUDE='
        echo 'T2_TYPE=files'; echo 'T2_PATH=/p2'; echo 'T2_EXCLUDE='
        echo 'NOTIFY_WEBHOOK_URL=http://notif'
        [ "${WITH_PULLER:-1}" = 1 ] && echo 'PULL_WEBHOOK_URL=http://puller'
    } > "$T/.config"
}

run() { env PATH="$T/bin:$PATH" T_DIR="$T" "$@" bash "$T/backup.sh" > "$T/out" 2>&1; }
count() { grep -c "^$1 " "$T/bodies" 2>/dev/null || true; }
has() { grep -q -- "$1" "$T/bodies" || fail "tidak ada: $1"; }

t() { local name="$1"; new_env; ok=1; "$name"
    if [ "$ok" -eq 1 ]; then echo "PASS $name"; else echo "FAIL $name"; fails=$((fails + 1)); fi
    rm -rf "$T"; }

one_summary_per_run() {
    run
    [ "$(count http://notif)" = 1 ] || fail "notif != 1 ($(count http://notif))"
    [ "$(count http://puller)" = 1 ] || fail "puller != 1"
    has '"succeeded":2'
}
puller_before_summary() {
    run
    [ "$(head -n1 "$T/bodies" | cut -d' ' -f1)" = http://puller ] || fail "puller bukan yang pertama"
    [ "$(tail -n1 "$T/bodies" | cut -d' ' -f1)" = http://notif ] || fail "ringkasan bukan yang terakhir"
}
failure_in_summary() {
    run RESTIC_FAIL_PATH=/p2
    [ "$(count http://notif)" = 1 ] || fail "notif != 1"
    has '"severity":"critical"'; has 'files:/p2'
}
puller_failed_status() {
    run CURL_FAIL_URL=http://puller
    has '"puller":"failed"'
}
puller_off_status() {
    WITH_PULLER=0 new_env
    run
    has '"puller":"off"'
}
unlock_before_forget() {
    echo 'KEEP_DAILY=7' >> "$T/.config"
    run
    local u f
    u="$(grep -n '^unlock' "$T/calls" | head -1 | cut -d: -f1)"
    f="$(grep -n '^forget' "$T/calls" | head -1 | cut -d: -f1)"
    [ -n "$u" ] && [ -n "$f" ] && [ "$u" -lt "$f" ] || fail "unlock harus sebelum forget"
    ! grep -q -- '--remove-all' "$T/calls" || fail "tidak boleh --remove-all"
}
unlock_failure_continues() {
    echo 'KEEP_DAILY=7' >> "$T/.config"
    run UNLOCK_FAIL=1
    grep -q '^forget' "$T/calls" || fail "forget harus tetap jalan"
}

for f in unlock_before_forget unlock_failure_continues one_summary_per_run puller_before_summary failure_in_summary puller_failed_status puller_off_status; do t "$f"; done
[ "$fails" -eq 0 ] && echo "Semua lulus" || { echo "$fails gagal"; exit 1; }
