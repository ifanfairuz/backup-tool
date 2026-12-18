#!/usr/bin/env bash
# Uji exclude tabel pada dump database di backup.sh (mysqldump/pg_dump tiruan).
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fails=0 ok=1 T=""
fail() { echo "    $*"; ok=0; }

new_env() { # type exclude dbs
    T="$(mktemp -d)"; mkdir "$T/bin"
    cp "$ROOT/backup.sh" "$ROOT/send-notification.sh" "$T/"
    cat > "$T/bin/restic" <<'R'
#!/bin/sh
case "$1" in backup) cat > /dev/null; echo '{"message_type":"summary","snapshot_id":"abc","data_added":1}' ;; esac
exit 0
R
    for c in mysqldump pg_dump; do
        printf '#!/bin/sh\necho "$0 $*" >> "$T_DIR/calls"\necho "-- dump"\n' > "$T/bin/$c"
    done
    printf '#!/bin/sh\nexit 0\n' > "$T/bin/curl"
    chmod +x "$T/bin"/*
    {
        echo 'RESTIC_REPOSITORY=/nonexistent'; echo 'RESTIC_PASSWORD=x'; echo 'T_COUNT=1'
        echo "T1_TYPE=$1"; echo 'T1_HOST=h'; echo 'T1_PORT=1'; echo 'T1_USER=u'; echo 'T1_PASS=p'
        echo "T1_DBS='$3'"; echo "T1_EXCLUDE='$2'"
    } > "$T/.config"
}
run() { env PATH="$T/bin:$PATH" T_DIR="$T" bash "$T/backup.sh" > "$T/out" 2>&1; }
call_for() { grep -- " $1\$" "$T/calls"; }  # baris panggilan yang berakhir dengan nama db
t() { local name="$1"; ok=1; "$name"
    if [ "$ok" -eq 1 ]; then echo "PASS $name"; else echo "FAIL $name"; fails=$((fails + 1)); fi
    rm -rf "$T"; }

mysql_plain_and_db_scoped() {
    new_env mysql 'logs, other.audit' 'app other'; run
    local a o; a="$(call_for app)"; o="$(call_for other)"
    [[ "$a" == *"--ignore-table=app.logs"* ]] || fail "app: tanpa app.logs"
    [[ "$a" != *"audit"* ]] || fail "app: audit tidak boleh ikut"
    [[ "$o" == *"--ignore-table=other.logs"* && "$o" == *"--ignore-table=other.audit"* ]] || fail "other: $o"
}
postgres_patterns() {
    new_env postgres 'logs,public.audit_*' 'app'; run
    local a; a="$(call_for app)"
    [[ "$a" == *"-T logs"* && "$a" == *"-T public.audit_*"* ]] || fail "pg: $a"
}
empty_exclude_adds_nothing() {
    new_env mysql '' 'app'; run
    [[ "$(call_for app)" != *"ignore-table"* ]] || fail "tidak boleh ada ignore-table"
}
exclude_is_logged() {
    new_env mysql 'logs' 'app'; run
    grep -q 'exclude' "$T/out" || fail "log tidak menyebut exclude"
}

for f in mysql_plain_and_db_scoped postgres_patterns empty_exclude_adds_nothing exclude_is_logged; do t "$f"; done
[ "$fails" -eq 0 ] && echo "Semua lulus" || { echo "$fails gagal"; exit 1; }
