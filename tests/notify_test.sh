#!/usr/bin/env bash
# Uji mode summary send-notification.sh dengan curl tiruan.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fails=0 ok=1 T=""
fail() { echo "    $*"; ok=0; }

new_env() {
    T="$(mktemp -d)"; mkdir "$T/bin"
    cat > "$T/bin/curl" <<'C'
#!/bin/sh
echo x >> "$T_DIR/calls"
cat > "$T_DIR/body"
exit 0
C
    chmod +x "$T/bin/curl"
}

run() { # args...
    env PATH="$T/bin:$PATH" T_DIR="$T" NOTIFY_WEBHOOK_URL="${URL-https://n.example}" \
        bash "$ROOT/send-notification.sh" "$@" > "$T/out" 2>&1
}

has() { grep -qF -- "$1" "$T/body" || fail "tidak ada: $1"; }
hasnt() { ! grep -qF -- "$1" "$T/body" || fail "seharusnya tidak ada: $1"; }
valid_json() { python3 -c 'import json,sys;json.load(open(sys.argv[1]))' "$T/body" || fail "JSON tidak valid"; }
tab() { local IFS=$'\t'; printf '%s\n' "$*"; }

t() { # nama
    local name="$1"; new_env; ok=1
    "$name"
    if [ "$ok" -eq 1 ]; then echo "PASS $name"; else echo "FAIL $name"; fails=$((fails + 1)); fi
    rm -rf "$T"
}

summary_all_ok() {
    { tab success none mysql:a h1 s1 100 5; tab success none files:/x h2 s2 200 7; } > "$T/res"
    run summary "$T/res" 20260101 "$T/log" ok
    valid_json; has '"severity":"info"'; has '"failed":0'; has '"succeeded":2'; hasnt 'Target gagal'
}
summary_with_failure() {
    { tab success none mysql:a h1 s1 100 5; tab failed dump mysql:app h1 "" 0 3; } > "$T/res"
    printf 'baris log\n' > "$T/log"
    run summary "$T/res" 20260101 "$T/log" ok
    valid_json; has '"severity":"critical"'; has '"failed":1'; has 'mysql:app'; has 'dump'
    has '"failed_targets":"mysql:app"'
}
summary_empty() {
    : > "$T/res"
    run summary "$T/res" 20260101 "$T/log" off
    valid_json; has '"total":0'
}
summary_special_chars() {
    tab failed backup 'a"b\c' h1 "" 0 1 > "$T/res"
    printf 'l1 "q"\nl2\\x\n' > "$T/log"
    run summary "$T/res" 20260101 "$T/log" failed
    valid_json
}
summary_puller_status() {
    : > "$T/res"
    local s
    for s in ok failed off; do
        run summary "$T/res" 20260101 "$T/log" "$s"; has "\"puller\":\"$s\""
    done
}
summary_url_empty() {
    : > "$T/res"
    URL="" run summary "$T/res" 20260101 "$T/log" ok
    [ ! -f "$T/calls" ] || fail "curl dipanggil padahal URL kosong"
}
legacy_mode_unchanged() {
    run success none mysql:a h1 s1 100 5 20260101 "$T/log"
    valid_json; has '"target":"mysql:a"'
}

for f in summary_all_ok summary_with_failure summary_empty summary_special_chars \
         summary_puller_status summary_url_empty legacy_mode_unchanged; do t "$f"; done
[ "$fails" -eq 0 ] && echo "Semua lulus" || { echo "$fails gagal"; exit 1; }
