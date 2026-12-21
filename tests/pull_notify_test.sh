#!/usr/bin/env bash
# Uji pull.sh: satu notifikasi ringkasan per run, restic dan curl tiruan.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fails=0 ok=1 T=""
fail() { echo "    $*"; ok=0; }

new_env() {
    T="$(mktemp -d)"; mkdir "$T/bin" "$T/data"
    cp "$ROOT/pull/pull.sh" "$ROOT/pull/notify-pull.sh" "$T/"
    cat > "$T/bin/restic" <<'R'
#!/bin/sh
echo "$*" >> "$T_DIR/calls"
case "$1" in
  unlock) [ "${UNLOCK_FAIL:-0}" = 1 ] && exit 1; exit 0 ;;
  copy) [ "${COPY_FAIL:-0}" = 1 ] && { echo "boom" >&2; exit 1; }
        for i in $(seq 1 "${NEW_SNAPS:-2}"); do echo "snapshot abc$i saved"; done
        echo "skipping snapshot old1, was already copied"; exit 0 ;;
  forget) [ "${FORGET_FAIL:-0}" = 1 ] && exit 1; exit 0 ;;
esac
exit 0
R
    cat > "$T/bin/curl" <<'C'
#!/bin/sh
cat >> "$T_DIR/bodies"; echo >> "$T_DIR/bodies"
[ "${CURL_FAIL:-0}" = 1 ] && exit 22
exit 0
C
    chmod +x "$T/bin"/*
    {
        echo 'SRC_REPOSITORY=/src'; echo 'SRC_PASSWORD=a'; echo 'LOCAL_REPOSITORY=/loc'; echo 'LOCAL_PASSWORD=b'
        echo 'KEEP_DAILY=7'
        [ "${NO_NOTIFY:-0}" = 1 ] || { echo 'NOTIFY_WEBHOOK_URL=http://n'; echo 'NOTIFY_CHANNEL_PATH=x:y'; }
    } > "$T/data/.config-pull-web1"
}

run() { env PATH="$T/bin:$PATH" T_DIR="$T" PULL_DATA_DIR="$T/data" "$@" bash "$T/pull.sh" web1 > "$T/out" 2>&1; echo $? > "$T/rc"; }
nbodies() { [ -f "$T/bodies" ] && grep -c . "$T/bodies" || echo 0; }
has() { grep -qF -- "$1" "$T/bodies" || fail "tidak ada: $1"; }
valid_json() { python3 -c 'import json,sys;[json.loads(l) for l in open(sys.argv[1]) if l.strip()]' "$T/bodies" || fail "JSON tidak valid"; }

t() { local name="$1"; new_env; ok=1; "$name"
    if [ "$ok" -eq 1 ]; then echo "PASS $name"; else echo "FAIL $name"; fails=$((fails + 1)); fi
    rm -rf "$T"; }

success_one_summary() {
    run; valid_json
    [ "$(nbodies)" = 1 ] || fail "bodies != 1"
    has '"severity":"info"'; has '"new_snapshots":2'; has '"repo":"web1"'; has '"retention":"ok"'
    has '"channel_path":"x:y"'
}
no_new_snapshots_still_sent() {
    run NEW_SNAPS=0
    [ "$(nbodies)" = 1 ] || fail "tetap harus kirim"; has '"new_snapshots":0'
}
copy_failure() {
    run COPY_FAIL=1; valid_json
    [ "$(nbodies)" = 1 ] || fail "bodies != 1"
    has '"severity":"critical"'; has '"copy":"failed"'; has '"retention":"skipped"'
    [ "$(cat "$T/rc")" = 1 ] || fail "exit code harus 1"
}
retention_failure() {
    run FORGET_FAIL=1
    has '"severity":"critical"'; has '"retention":"failed"'
}
notify_off() {
    NO_NOTIFY=1 new_env; run
    [ ! -f "$T/bodies" ] || fail "tidak boleh kirim"
}
notify_failure_keeps_exit() {
    run CURL_FAIL=1
    [ "$(cat "$T/rc")" = 0 ] || fail "exit code harus tetap 0"
}

global_config_used() {
    # notifikasi hanya di file global, tidak di config repo
    NO_NOTIFY=1 new_env
    printf 'NOTIFY_WEBHOOK_URL=http://g\nNOTIFY_CHANNEL_PATH=g:chan\n' > "$T/data/.config-notify"
    run; valid_json
    [ "$(nbodies)" = 1 ] || fail "bodies != 1"; has '"channel_path":"g:chan"'
}
unlock_before_copy() {
    run
    [ "$(head -n1 "$T/calls")" = unlock ] || fail "unlock harus panggilan pertama"
}
unlock_failure_continues() {
    run UNLOCK_FAIL=1
    grep -q '^copy' "$T/calls" || fail "copy harus tetap jalan"
    [ "$(cat "$T/rc")" = 0 ] || fail "exit code harus 0"
}

for f in unlock_before_copy unlock_failure_continues global_config_used success_one_summary no_new_snapshots_still_sent copy_failure retention_failure notify_off notify_failure_keeps_exit; do t "$f"; done
[ "$fails" -eq 0 ] && echo "Semua lulus" || { echo "$fails gagal"; exit 1; }
