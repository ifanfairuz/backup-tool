#!/usr/bin/env bash
# Uji setup-pull.sh: jalankan ulang dengan nilai lama, notifikasi global.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fails=0 ok=1 T=""
fail() { echo "    $*"; ok=0; }

new_env() {
    T="$(mktemp -d)"; mkdir "$T/bin" "$T/data"
    cp "$ROOT/pull/setup-pull.sh" "$T/"
    for c in curl openssl; do printf '#!/bin/sh\nexit 0\n' > "$T/bin/$c"; done
    printf '#!/bin/sh\n[ "$1" = version ] && echo "restic 0.17.0"\nexit 0\n' > "$T/bin/restic"
    chmod +x "$T/bin"/*
}
run() { # stdin = jawaban; args = nama repo
    env PATH="$T/bin:$PATH" PULL_DATA_DIR="$T/data" USER=tester timeout 10 bash "$T/setup-pull.sh" "$@" > "$T/out" 2>&1
}
cfgval() { ( source "$T/data/$1" >/dev/null 2>&1; printf '%s' "${!2:-}" ); }
t() { local name="$1"; new_env; ok=1; "$name"
    if [ "$ok" -eq 1 ]; then echo "PASS $name"; else echo "FAIL $name"; fails=$((fails + 1)); fi
    rm -rf "$T"; }
eq() { [ "$1" = "$2" ] || fail "$3: '$1' != '$2'"; }

# jawaban: backend lokal(3), path sumber, pass sumber, repo lokal, pass lokal+ulang, retensi x4, notifikasi
first_run() { # nama
    printf '%s\n' 3 /src/repo srcpass /loc/repo locpass locpass 7 4 6 1 y https://n.example tok '' | run "$1"
}

first_run_creates_config_and_global_notify() {
    first_run web1
    eq "$(cfgval .config-pull-web1 SRC_REPOSITORY)" /src/repo src
    eq "$(cfgval .config-pull-web1 NOTIFY_WEBHOOK_URL)" "" "notif tidak per repo"
    eq "$(cfgval .config-notify NOTIFY_WEBHOOK_URL)" https://n.example url
    eq "$(cfgval .config-notify NOTIFY_CHANNEL_PATH)" server:puller channel
}
rerun_keeps_old_values_on_enter() {
    first_run web1
    # semua Enter: backend, path, pass sumber, repo lokal, pass lokal, 4 retensi, notifikasi, url, token, channel
    printf '\n\n\n\n\n\n\n\n\n\n\n\n\n' | run web1
    eq "$(cfgval .config-pull-web1 SRC_REPOSITORY)" /src/repo src
    eq "$(cfgval .config-pull-web1 SRC_PASSWORD)" srcpass srcpass
    eq "$(cfgval .config-pull-web1 LOCAL_PASSWORD)" locpass locpass
    eq "$(cfgval .config-pull-web1 KEEP_DAILY)" 7 keep
    eq "$(cfgval .config-notify NOTIFY_WEBHOOK_TOKEN)" tok token
    [ -f "$T/data/.config-pull-web1.bak" ] || fail "tidak ada .bak"
}
second_repo_offers_global_notify_default() {
    first_run web1
    printf '%s\n' 3 /src/two s2 /loc/two l2 l2 7 4 6 1 '' '' '' '' | run db
    eq "$(cfgval .config-notify NOTIFY_WEBHOOK_URL)" https://n.example "url global tetap"
}
extra_lines_preserved() {
    first_run web1
    echo 'MY_CUSTOM=1' >> "$T/data/.config-pull-web1"
    printf '\n\n\n\n\n\n\n\n\n\n\n\n\n' | run web1
    grep -q '^MY_CUSTOM=1' "$T/data/.config-pull-web1" || fail "baris custom hilang"
}
old_per_repo_notify_dropped() {
    first_run web1
    echo 'NOTIFY_WEBHOOK_URL=http://old' >> "$T/data/.config-pull-web1"
    printf '\n\n\n\n\n\n\n\n\n\n\n\n\n' | run web1
    eq "$(cfgval .config-pull-web1 NOTIFY_WEBHOOK_URL)" "" "per-repo harus dibuang"
}
disable_notify_with_n() {
    first_run web1
    printf '\n\n\n\n\n\n\n\n\nn\n' | run web1
    eq "$(cfgval .config-notify NOTIFY_WEBHOOK_URL)" "" "dimatikan"
}

for f in first_run_creates_config_and_global_notify rerun_keeps_old_values_on_enter \
         second_repo_offers_global_notify_default extra_lines_preserved \
         old_per_repo_notify_dropped disable_notify_with_n; do t "$f"; done
[ "$fails" -eq 0 ] && echo "Semua lulus" || { echo "$fails gagal"; exit 1; }
