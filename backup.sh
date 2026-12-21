#!/usr/bin/env bash

# ==============================================================================
# Jalankan backup semua target di .config ke repo restic.
#   - Database MySQL/Postgres: di-stream ke restic (satu snapshot per database)
#   - Folder: restic backup langsung
#   - Setelah semua target: restic forget --prune sesuai retention
# Dijalankan oleh cron (dipasang oleh setup.sh), bisa juga manual.
# Exit 0 jika semua sukses, 1 jika ada yang gagal.
# ==============================================================================

set -uo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG="${BACKUP_TOOL_CONFIG:-$DIR/.config}"
LOG_FILE="$DIR/backup.log"
NOTIFY="$DIR/send-notification.sh"

if [ ! -f "$CONFIG" ]; then
    echo "[ERROR] Config tidak ditemukan: $CONFIG (jalankan setup.sh dulu)" >&2
    exit 2
fi
# shellcheck disable=SC1090
source "$CONFIG"

exec > >(tee -a "$LOG_FILE") 2>&1

# Cegah dua run berjalan bersamaan
exec 9>"$DIR/.backup.lock"
if ! flock -n 9; then
    echo "[WARN] Backup lain masih berjalan, run ini dilewati."
    exit 0
fi

export RESTIC_REPOSITORY RESTIC_PASSWORD RESTIC_COMPRESSION
export NOTIFY_WEBHOOK_URL NOTIFY_WEBHOOK_TOKEN NOTIFY_CHANNEL_PATH
[ -n "${AWS_ACCESS_KEY_ID:-}" ] && export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
[ -n "${AWS_DEFAULT_REGION:-}" ] && export AWS_DEFAULT_REGION

run_ts="$(date +%Y%m%d%H%M%S)"
backup_host="$(hostname 2>/dev/null || echo unknown)"
failures=0
tmp_out="$(mktemp)"
results_file="$(mktemp)"
trap 'rm -f "$tmp_out" "$results_file"' EXIT

ts() { date '+%Y-%m-%d %H:%M:%S'; }
log() { echo "[$(ts)] $*"; }

# Catat hasil satu target; notifikasi dikirim sekali sebagai ringkasan di akhir run.
notify() { # status stage name source snapshot size duration
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$@" >> "$results_file"
}

# Ambil nilai dari baris summary JSON restic
summary_field() { # field-string-or-number
    grep '"message_type":"summary"' "$tmp_out" | tail -n 1 \
        | sed -n "s/.*\"$1\":\"\{0,1\}\([^\",}]*\).*/\1/p"
}

# Selesaikan satu target setelah restic berjalan.
# $1=name $2=source $3=start_seconds $4=dump_rc $5=restic_rc
finish() {
    local name="$1" src="$2" start="$3" dump_rc="$4" restic_rc="$5"
    local dur=$((SECONDS - start))
    local snap size
    snap="$(summary_field snapshot_id)"
    size="$(summary_field data_added)"

    if [ "$dump_rc" -ne 0 ]; then
        log "[ERROR] Dump gagal untuk $name (exit $dump_rc)"
        if [ -n "$snap" ]; then
            restic forget --prune "$snap" >/dev/null 2>&1 \
                && log "[INFO] Snapshot parsial $snap dihapus"
        fi
        notify failed dump "$name" "$src" "" 0 "$dur"
        failures=$((failures + 1))
    elif [ "$restic_rc" -ne 0 ] && [ "$restic_rc" -ne 3 ]; then
        log "[ERROR] restic backup gagal untuk $name (exit $restic_rc)"
        notify failed backup "$name" "$src" "" 0 "$dur"
        failures=$((failures + 1))
    else
        [ "$restic_rc" -eq 3 ] && log "[WARN] $name: sebagian file tidak terbaca (snapshot tetap dibuat)"
        log "[INFO] Backup $name selesai: snapshot ${snap:-?}, ditambahkan ${size:-0} bytes, ${dur}s"
        notify success none "$name" "$src" "$snap" "${size:-0}" "$dur"
    fi
}

backup_database() { # engine host port user pass dbname exclude(comma separated)
    local engine="$1" host="$2" port="$3" user="$4" pass="$5" db="$6" exclude="${7:-}"
    local name="$engine:$db" start=$SECONDS
    log "[INFO] Backup database $name @ $host"

    # Exclude tabel: MySQL "tabel" (semua database) atau "db.tabel" (hanya db itu);
    # PostgreSQL: pola pg_dump ("tabel", "skema.tabel", boleh wildcard), berlaku di semua database.
    local -a excl=()
    local ent
    local -a ents
    IFS=',' read -ra ents <<< "$exclude"
    for ent in "${ents[@]}"; do
        ent="${ent#"${ent%%[![:space:]]*}"}"; ent="${ent%"${ent##*[![:space:]]}"}"
        [ -n "$ent" ] || continue
        if [ "$engine" = "mysql" ]; then
            if [[ "$ent" == *.* ]]; then
                [ "${ent%%.*}" = "$db" ] && excl+=("--ignore-table=$ent")
            else
                excl+=("--ignore-table=$db.$ent")
            fi
        else
            excl+=(-T "$ent")
        fi
    done
    [ "${#excl[@]}" -gt 0 ] && log "[INFO] $name: exclude tabel: ${excl[*]}"

    local -a dump_cmd
    if [ "$engine" = "mysql" ]; then
        dump_cmd=(mysqldump -h "$host" -P "$port" -u "$user" --single-transaction --quick --max-allowed-packet=1G --routines --triggers --events "${excl[@]}" "$db")
    else
        dump_cmd=(pg_dump -h "$host" -p "$port" -U "$user" --no-password "${excl[@]}" "$db")
    fi

    : > "$tmp_out"
    (
        export MYSQL_PWD="$pass" PGPASSWORD="$pass"
        "${dump_cmd[@]}"
    ) | restic backup --stdin --stdin-filename "db-$db.sql" --json \
            --tag db --tag "$engine" --tag "$host" > "$tmp_out"
    local -a rc=("${PIPESTATUS[@]}")

    finish "$name" "$host" "$start" "${rc[0]}" "${rc[1]}"
}

list_databases() { # engine host port user pass
    local engine="$1" host="$2" port="$3" user="$4" pass="$5"
    if [ "$engine" = "mysql" ]; then
        MYSQL_PWD="$pass" mysql -h "$host" -P "$port" -u "$user" -N -B -e 'SHOW DATABASES' \
            | grep -Ev '^(information_schema|performance_schema|sys|mysql)$'
    else
        PGPASSWORD="$pass" psql -h "$host" -p "$port" -U "$user" --no-password -d postgres -At \
            -c 'SELECT datname FROM pg_database WHERE NOT datistemplate'
    fi
}

backup_folder() { # path exclude(comma separated)
    local path="$1" exclude="$2" start=$SECONDS
    local name="files:$path"
    log "[INFO] Backup folder $path"

    local -a args=()
    local IFS=','
    local pat
    for pat in $exclude; do
        [ -n "$pat" ] && args+=(--exclude "$pat")
    done
    unset IFS

    : > "$tmp_out"
    restic backup "$path" --json --tag files "${args[@]}" > "$tmp_out"
    local rc=$?
    finish "$name" "$backup_host" "$start" 0 "$rc"
}

log "===== Mulai backup (run $run_ts) ====="

for ((i = 1; i <= T_COUNT; i++)); do
    type_v="T${i}_TYPE"; type="${!type_v}"
    case "$type" in
        mysql | postgres)
            host_v="T${i}_HOST"; port_v="T${i}_PORT"; user_v="T${i}_USER"
            pass_v="T${i}_PASS"; dbs_v="T${i}_DBS"; excl_v="T${i}_EXCLUDE"
            host="${!host_v}"; port="${!port_v}"; user="${!user_v}"
            pass="${!pass_v}"; dbs="${!dbs_v}"
            if [ "$dbs" = "*" ]; then
                if ! dbs="$(list_databases "$type" "$host" "$port" "$user" "$pass")" || [ -z "$dbs" ]; then
                    log "[ERROR] Gagal mengambil daftar database dari $host"
                    notify failed dump "$type:*" "$host" "" 0 0
                    failures=$((failures + 1))
                    continue
                fi
            fi
            for db in $dbs; do
                backup_database "$type" "$host" "$port" "$user" "$pass" "$db" "${!excl_v:-}"
            done
            ;;
        files)
            path_v="T${i}_PATH"; excl_v="T${i}_EXCLUDE"
            backup_folder "${!path_v}" "${!excl_v}"
            ;;
        *)
            log "[ERROR] Tipe target tidak dikenal: $type (target $i)"
            failures=$((failures + 1))
            ;;
    esac
done

# Retention
start=$SECONDS
forget_args=()
[ -n "${KEEP_DAILY:-}" ]   && forget_args+=(--keep-daily "$KEEP_DAILY")
[ -n "${KEEP_WEEKLY:-}" ]  && forget_args+=(--keep-weekly "$KEEP_WEEKLY")
[ -n "${KEEP_MONTHLY:-}" ] && forget_args+=(--keep-monthly "$KEEP_MONTHLY")
[ -n "${KEEP_YEARLY:-}" ]  && forget_args+=(--keep-yearly "$KEEP_YEARLY")

if [ "${#forget_args[@]}" -gt 0 ]; then
    # Buang lock basi (mis. puller terbunuh saat restic copy) agar prune tidak terblokir.
    # Tanpa --remove-all: hanya lock yang tidak diperbarui >30 menit / prosesnya mati.
    restic unlock || log "[WARN] restic unlock gagal (dilanjutkan)"
    # Jika pull masih membaca repo, tunggu lock (butuh restic >= 0.16; versi lama dilewati)
    lock_args=()
    restic forget --help 2>&1 | grep -q -- '--retry-lock' && lock_args=(--retry-lock 10m)
    log "[INFO] Menjalankan retention (forget --prune)"
    if restic forget --prune "${lock_args[@]}" --group-by host,tags,paths "${forget_args[@]}"; then
        log "[INFO] Retention selesai"
    else
        log "[ERROR] Retention gagal"
        notify failed prune retention "$backup_host" "" 0 $((SECONDS - start))
        failures=$((failures + 1))
    fi
fi

# Repo lokal: beri grup REPO_GROUP dan permission baca-tulis grup (+setgid pada folder agar
# file baru mewarisi grup) supaya puller bisa membaca/menulis lewat SFTP. Dijalankan tiap run
# karena restic membuat file baru dengan mode 0600. Hanya menyentuh yang belum sesuai
# (cepat untuk repo besar). Gagal = peringatan saja.
if [ -n "${REPO_GROUP:-}" ] && [[ "$RESTIC_REPOSITORY" == /* ]]; then
    if find "$RESTIC_REPOSITORY" ! -group "$REPO_GROUP" -exec chgrp "$REPO_GROUP" {} + \
        && find "$RESTIC_REPOSITORY" -type d ! -perm -g=rwxs -exec chmod g+rwxs {} + \
        && find "$RESTIC_REPOSITORY" -type f ! -perm -g=rw -exec chmod g+rw {} +; then
        log "[INFO] Repo lokal bisa dibaca/ditulis oleh grup '$REPO_GROUP'"
    else
        log "[WARN] Gagal mengatur grup/permission repo ke '$REPO_GROUP' (user ini harus anggota grup itu)"
    fi
fi

# Event "run selesai" ke puller (URL terpisah dari notifikasi ringkasan).
# Dikirim selalu; puller hanya memicu pull jika status success.
puller_status=off
if [ -n "${PULL_WEBHOOK_URL:-}" ]; then
    if [ "$failures" -eq 0 ]; then run_status=success; run_stage=none; else run_status=failed; run_stage=run; fi
    pull_out="$(NOTIFY_WEBHOOK_URL="$PULL_WEBHOOK_URL" NOTIFY_WEBHOOK_TOKEN="${PULL_WEBHOOK_TOKEN:-}" \
        bash "$NOTIFY" "$run_status" "$run_stage" run "$backup_host" "" 0 "$SECONDS" "$run_ts" "$LOG_FILE" "$failures" 2>&1)"
    echo "$pull_out"
    if [[ "$pull_out" == *"Notifikasi terkirim"* ]]; then puller_status=ok; else puller_status=failed; fi
fi

# Ringkasan run: satu notifikasi, dikirim paling akhir.
bash "$NOTIFY" summary "$results_file" "$run_ts" "$LOG_FILE" "$puller_status"

log "===== Selesai: $failures target gagal ====="
[ "$failures" -eq 0 ]
