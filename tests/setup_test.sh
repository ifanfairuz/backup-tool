#!/usr/bin/env bash
# Uji setup.sh di direktori sementara dengan perintah tiruan; .config dan crontab asli tidak disentuh.
# shellcheck disable=SC2016
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fails=0
ok=1
T=""

fail() { echo "    $*"; ok=0; }

new_env() {
    T="$(mktemp -d)"
    mkdir "$T/bin"
    cp "$ROOT/setup.sh" "$T/"
    local c
    for c in curl flock mysql mysqldump pg_dump psql; do
        printf '#!/bin/sh\nexit 0\n' > "$T/bin/$c"
    done
    printf '#!/bin/sh\n[ "$1" = version ] && echo "restic 0.17.0"\nexit 0\n' > "$T/bin/restic"
    printf '#!/bin/sh\nif [ "$1" = -l ]; then cat "%s/cron" 2>/dev/null; else cat > "%s/cron"; fi\n' "$T" "$T" > "$T/bin/crontab"
    chmod +x "$T"/bin/*
}

run() { # stdin = jawaban; [VAR=nilai...]
    env -u AWS_ACCESS_KEY_ID -u AWS_SECRET_ACCESS_KEY -u AWS_DEFAULT_REGION \
        PATH="$T/bin:$PATH" USER=tester "$@" timeout 10 bash "$T/setup.sh" > "$T/out" 2>&1
}

put() { printf '%s=%q\n' "$1" "$2" >> "$T/.config"; }

common_config() {
    put RESTIC_PASSWORD "p a\$s'*w"
    put RESTIC_COMPRESSION max
    put T1_TYPE mysql; put T1_HOST db.local; put T1_PORT 3307; put T1_USER bk; put T1_PASS 'db pass'; put T1_DBS '*'
    put T2_TYPE files; put T2_PATH /etc; put T2_EXCLUDE '*.log'
    put T_COUNT 2
    put KEEP_DAILY 3; put KEEP_WEEKLY ''; put KEEP_MONTHLY 2; put KEEP_YEARLY ''
    put NOTIFY_WEBHOOK_URL https://n.example; put NOTIFY_WEBHOOK_TOKEN tok-n; put NOTIFY_CHANNEL_PATH a:b
    put PULL_WEBHOOK_URL http://p.example/webhook; put PULL_WEBHOOK_TOKEN tok-p
    echo 'EXTRA_FLAG=1' >> "$T/.config"
}

seed() {
    new_env
    put RESTIC_REPOSITORY s3:https://minio.example.com/bkt/pre
    put AWS_ACCESS_KEY_ID AK; put AWS_SECRET_ACCESS_KEY SK-secret
    common_config
    printf '30 4 * * 1 "%s/backup.sh" >/dev/null 2>&1 # backup-tool\n' "$T" > "$T/cron"
    cp "$T/.config" "$T/before"
    cp "$T/cron" "$T/cron.before"
}

vals() { grep -v '^#' "$1" | sort; }
same_config() { has "[OK] Config ditulis" "$T/out"; [ "$(vals "$T/before")" = "$(vals "$T/.config")" ] || fail "config berubah: $(diff <(vals "$T/before") <(vals "$T/.config"))"; }
has() { grep -qF -- "$1" "$2" || fail "$2 tidak memuat: $1"; }
hasnt() { ! grep -qF -- "$1" "$2" || fail "$2 memuat: $1"; }

test_enter_keeps_all() {
    seed
    local n
    for n in 1 2; do
        yes '' | run
        local rc=${PIPESTATUS[1]}
        [ "$rc" -eq 0 ] || fail "run $n exit $rc: $(tail -n 5 "$T/out")"
    done
    same_config
    [ "$(cat "$T/cron.before")" = "$(cat "$T/cron")" ] || fail "cron berubah: $(cat "$T/cron")"
    [ "$(stat -c %a "$T/.config")" = 600 ] || fail "permission bukan 600"
    local s
    for s in "p a\$s'*w" SK-secret 'db pass' tok-n tok-p; do hasnt "$s" "$T/out"; done
}

test_unknown_backend_kept() {
    new_env
    put RESTIC_REPOSITORY b2:bkt:dir
    echo 'B2_ACCOUNT_KEY=xyz' >> "$T/.config"
    common_config
    cp "$T/.config" "$T/before"
    yes '' | run
    same_config
}

test_env_not_leaked() {
    new_env
    put RESTIC_REPOSITORY /mnt/r
    common_config
    cp "$T/.config" "$T/before"
    yes '' | run AWS_ACCESS_KEY_ID=ENVKEY AWS_SECRET_ACCESS_KEY=ENVSECRET
    same_config
    hasnt ENVKEY "$T/.config"
}

test_eof_aborts() {
    seed
    printf '\n\n' | run
    local rc=$?
    { [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ]; } || fail "exit $rc"
    cmp -s "$T/before" "$T/.config" || fail ".config berubah"
    [ ! -e "$T/.config.bak" ] || fail ".config.bak dibuat"
}

test_edit() {
    seed
    local answers=(
        3 /mnt/r -        # backend lokal, tanpa grup
        '' ''             # password, kompresi
        3 ''              # T1 hapus, T2 pertahankan
        3 /srv '' ''      # tambah files /srv, selesai
        - '' '' ''        # retention
        '' '' '' ''       # notifikasi tetap
        n                 # puller mati
        '' ''             # cron
    )
    printf '%s\n' "${answers[@]}" | run || fail "exit $?: $(tail -n 5 "$T/out")"
    hasnt AWS_ "$T/.config"
    hasnt REPO_GROUP "$T/.config"
    has 'RESTIC_REPOSITORY=/mnt/r' "$T/.config"
    has 'T_COUNT=2' "$T/.config"
    has 'T1_PATH=/etc' "$T/.config"
    has 'T2_PATH=/srv' "$T/.config"
    hasnt 'T1_HOST' "$T/.config"
    has "KEEP_DAILY=''" "$T/.config"
    has "PULL_WEBHOOK_URL=''" "$T/.config"
    hasnt PULL_WEBHOOK_TOKEN "$T/.config"
    has 'EXTRA_FLAG=1' "$T/.config"
    [ -f "$T/.config.bak" ] || fail ".config.bak tidak ada"
}

test_fresh() {
    new_env
    local answers=(3 /mnt/r '' pw pw 1 3 /etc '' 4 '' '' '' '' n '' '' '')
    printf '%s\n' "${answers[@]}" | run || fail "exit $?: $(tail -n 5 "$T/out")"
    has 'T_COUNT=1' "$T/.config"
    has 'REPO_GROUP=backup' "$T/.config"
    has 'KEEP_DAILY=7' "$T/.config"
    has '0 2 * * *' "$T/cron"
}

test_at_schedule_kept() {
    seed
    printf '@daily "%s/backup.sh" >/dev/null 2>&1 # backup-tool\n' "$T" > "$T/cron"
    cp "$T/cron" "$T/cron.before"
    yes '' | run
    [ "$(cat "$T/cron.before")" = "$(cat "$T/cron")" ] || fail "cron berubah: $(cat "$T/cron")"
}

test_backup_failure_keeps_config() {
    seed
    printf '#!/bin/sh\nexit 1\n' > "$T/bin/cp"
    chmod +x "$T/bin/cp"
    yes '' | run
    local rc=${PIPESTATUS[1]}
    { [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ]; } || fail "exit $rc"
    cmp -s "$T/before" "$T/.config" || fail ".config berubah"
}

test_retention_hint() {
    seed
    yes '' | run
    has 'Isi - untuk melewati satu kategori' "$T/out"
}

test_exclude_table_kept() {
    seed
    put T1_EXCLUDE 'logs,db1.audit'
    yes '' | run
    has 'T1_EXCLUDE=logs\,db1.audit' "$T/.config"
}

for t in test_exclude_table_kept test_enter_keeps_all test_unknown_backend_kept test_env_not_leaked test_eof_aborts test_edit test_fresh \
    test_at_schedule_kept test_backup_failure_keeps_config test_retention_hint; do
    ok=1
    "$t"
    if [ "$ok" -eq 1 ]; then echo "PASS $t"; else echo "FAIL $t"; fails=$((fails + 1)); fi
    rm -rf "$T"
done

echo "$fails gagal"
[ "$fails" -eq 0 ]
