#!/usr/bin/env bash

# ==============================================================================
# Setup interaktif backup-tool: menulis .config dan memasang cron.
# ==============================================================================

set -uo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG="$DIR/.config"

# ---------- helper ----------------------------------------------------------

abort() { echo; echo "Dibatalkan (input habis)." >&2; exit 1; }

ask() { # prompt default -> REPLY
    local prompt="$1" def="${2:-}"
    if [ -n "$def" ]; then
        read -r -p "$prompt [$def]: " REPLY || abort
    else
        read -r -p "$prompt: " REPLY || abort
    fi
    REPLY="${REPLY:-$def}"
}

ask_required() { # prompt default
    while :; do
        ask "$1" "${2:-}"
        [ -n "$REPLY" ] && return
        echo "  Wajib diisi."
    done
}

ask_optional() { # prompt default -> REPLY ("-" = kosong)
    ask "$1" "${2:-}"
    if [ "$REPLY" = "-" ]; then REPLY=""; fi
}

ask_secret() { # prompt nilai_lama -> REPLY
    local old="${2:-}" hint=""
    [ -n "$old" ] && hint=" [Enter = tetap, - = kosongkan]"
    read -r -s -p "$1$hint: " REPLY || abort
    echo
    [ -n "$old" ] || return 0
    case "$REPLY" in
        "") REPLY="$old" ;;
        -) REPLY="" ;;
    esac
}

ask_yn() { # prompt default(y|n) -> return 0 jika ya
    local def="${2:-y}" hint
    [ "$def" = "y" ] && hint="Y/n" || hint="y/N"
    while :; do
        read -r -p "$1 [$hint]: " REPLY || abort
        REPLY="${REPLY:-$def}"
        case "${REPLY,,}" in
            y | yes | ya) return 0 ;;
            n | no | tidak) return 1 ;;
        esac
    done
}

ask_choice_def() { # prompt default_no(boleh kosong) opsi... -> REPLY (nomor terpilih)
    local prompt="$1" def="$2"; shift 2
    local i=1 o
    echo "$prompt"
    for o in "$@"; do echo "  $i) $o"; i=$((i + 1)); done
    while :; do
        read -r -p "Pilihan [1-$#]${def:+ [$def]}: " REPLY || abort
        REPLY="${REPLY:-$def}"
        [[ "$REPLY" =~ ^[0-9]+$ ]] && [ "$REPLY" -ge 1 ] && [ "$REPLY" -le "$#" ] && return
    done
}

ask_number() { # prompt default(boleh kosong) -> REPLY (angka atau kosong; "-" = kosong)
    while :; do
        ask_optional "$1" "${2:-}"
        [[ -z "$REPLY" || "$REPLY" =~ ^[0-9]+$ ]] && return
        echo "  Masukkan angka."
    done
}

CFG_LINES=()
cfg() { # nama nilai -> tambahkan baris config
    CFG_LINES+=("$(printf '%s=%q' "$1" "$2")")
}

section() { echo; echo "== $* =="; }

# ---------- cek dependensi dasar ---------------------------------------------

section "Pengecekan dependensi"

missing=()
hints=()
need() { # perintah petunjuk
    if command -v "$1" &> /dev/null; then
        echo "  [ok] $1"
    else
        echo "  [--] $1 tidak ditemukan"
        missing+=("$1"); hints+=("$2")
    fi
}

need restic "apt install restic   (atau: https://restic.readthedocs.io/en/stable/020_installation.html)"
need curl "apt install curl"
need flock "apt install util-linux"

if [ "${#missing[@]}" -gt 0 ]; then
    echo
    echo "Pasang dulu yang kurang, lalu jalankan ulang setup.sh:"
    for h in "${hints[@]}"; do echo "  $h"; done
    exit 1
fi

restic_ver="$(restic version | sed -n 's/^restic \([0-9]*\.[0-9]*\).*/\1/p')"
major="${restic_ver%%.*}"; minor="${restic_ver##*.}"
if [ "${major:-0}" -eq 0 ] && [ "${minor:-0}" -lt 14 ]; then
    echo "[ERROR] restic $restic_ver terlalu lama. Dibutuhkan >= 0.14 (kompresi)."
    exit 1
fi

# ---------- muat config lama -------------------------------------------------

# Kunci yang dikelola setup; baris lain di .config dipertahankan apa adanya.
KNOWN_KEYS='RESTIC_REPOSITORY|RESTIC_PASSWORD|RESTIC_COMPRESSION|REPO_GROUP'
KNOWN_KEYS+='|AWS_ACCESS_KEY_ID|AWS_SECRET_ACCESS_KEY|AWS_DEFAULT_REGION'
KNOWN_KEYS+='|T_COUNT|T[0-9]+_(TYPE|HOST|PORT|USER|PASS|DBS|PATH|EXCLUDE)'
KNOWN_KEYS+='|KEEP_(DAILY|WEEKLY|MONTHLY|YEARLY)'
KNOWN_KEYS+='|NOTIFY_WEBHOOK_URL|NOTIFY_WEBHOOK_TOKEN|NOTIFY_CHANNEL_PATH'
KNOWN_KEYS+='|PULL_WEBHOOK_URL|PULL_WEBHOOK_TOKEN'

# Buang nilai dari environment shell supaya tidak ikut tersimpan.
for v in $(compgen -v | grep -E "^($KNOWN_KEYS)\$"); do unset "$v"; done

rerun=0
extra_lines=()
if [ -f "$CONFIG" ]; then
    rerun=1
    # shellcheck disable=SC1090
    source "$CONFIG"
    while IFS= read -r line || [ -n "$line" ]; do
        [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
        [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?($KNOWN_KEYS)= ]] && continue
        extra_lines+=("$line")
    done < "$CONFIG"
    echo
    echo "Config ditemukan, Enter untuk mempertahankan nilai."
fi

# ---------- repo restic -----------------------------------------------------

section "Repository restic"

old_repo="${RESTIC_REPOSITORY:-}"
old_kind=""
case "$old_repo" in
    "") ;;
    s3:*) old_kind=1 ;;
    sftp://*) old_kind=5 ;;
    sftp:*) old_kind=2 ;;
    /*) old_kind=3 ;;
    rclone:*) old_kind=4 ;;
    *) old_kind=5 ;;
esac

backends=("S3 / S3-compatible" "SFTP / SSH" "Lokal / mounted disk" "rclone")
[ "$old_kind" = 5 ] && backends+=("Pertahankan: $old_repo")
ask_choice_def "Backend repository:" "$old_kind" "${backends[@]}"
kind="$REPLY"

# Nilai lama hanya berlaku bila backend tidak diganti.
repo_group=""; aws_key=""; aws_secret=""; aws_region=""
old_endpoint=""; old_bucket=""; old_prefix=""
old_host=""; old_user=""; old_path=""
if [ "$kind" = "$old_kind" ]; then
    repo_group="${REPO_GROUP:-}"
    aws_key="${AWS_ACCESS_KEY_ID:-}"
    aws_secret="${AWS_SECRET_ACCESS_KEY:-}"
    aws_region="${AWS_DEFAULT_REGION:-}"
    case "$kind" in
        1)
            rest="${old_repo#s3:}"; old_scheme=""
            [[ "$rest" == *://* ]] && { old_scheme="${rest%%://*}://"; rest="${rest#*://}"; }
            old_endpoint="$old_scheme${rest%%/*}"
            [[ "$rest" == */* ]] && rest="${rest#*/}" || rest=""
            old_bucket="${rest%%/*}"
            [[ "$rest" == */* ]] && old_prefix="${rest#*/}"
            ;;
        2)
            rest="${old_repo#sftp:}"
            [[ "$rest" == *@* ]] && { old_user="${rest%%@*}"; rest="${rest#*@}"; }
            old_host="${rest%%:*}"
            old_path="${rest#*:}"
            ;;
        3) old_path="$old_repo" ;;
        4) old_path="${old_repo#rclone:}" ;;
    esac
fi

case "$kind" in
    1)
        ask_required "Endpoint (mis. https://s3.amazonaws.com atau https://minio.example.com)" "$old_endpoint"
        new_endpoint="$REPLY"
        endpoint="${REPLY#https://}"; endpoint="${endpoint#http://}"; endpoint="${endpoint%/}"
        scheme="https"; [[ "$REPLY" == http://* ]] && scheme="http"
        ask_required "Bucket" "$old_bucket"; bucket="$REPLY"
        ask_optional "Prefix/folder di dalam bucket (opsional)" "$old_prefix"; new_prefix="$REPLY"; prefix="${REPLY#/}"
        repo="s3:$scheme://$endpoint/$bucket${prefix:+/$prefix}"
        # Isian tidak berubah: pakai string lama persis.
        if [ "$old_kind" = 1 ] && [ "$new_endpoint" = "$old_endpoint" ] \
            && [ "$bucket" = "$old_bucket" ] && [ "$new_prefix" = "$old_prefix" ]; then
            repo="$old_repo"
        fi
        ask_required "AWS_ACCESS_KEY_ID" "$aws_key"; aws_key="$REPLY"
        ask_secret "AWS_SECRET_ACCESS_KEY" "$aws_secret"; aws_secret="$REPLY"
        ask_optional "Region (opsional)" "$aws_region"; aws_region="$REPLY"
        ;;
    2)
        ask_required "Host SFTP" "$old_host"; sftp_host="$REPLY"
        ask_required "User" "${old_user:-$USER}"; sftp_user="$REPLY"
        ask_required "Path repo di server (mis. /backups/restic)" "$old_path"; sftp_path="$REPLY"
        repo="sftp:$sftp_user@$sftp_host:$sftp_path"
        if [ "$old_kind" = 2 ] && [ "$sftp_host" = "$old_host" ] \
            && [ "$sftp_user" = "${old_user:-$USER}" ] && [ "$sftp_path" = "$old_path" ]; then
            repo="$old_repo"
        fi
        echo "  Catatan: SFTP memakai autentikasi kunci SSH. Pastikan login tanpa password sudah jalan"
        echo "  untuk user yang menjalankan cron (ssh $sftp_user@$sftp_host)."
        ;;
    3)
        ask_required "Path repo lokal (mis. /mnt/backup/restic)" "$old_path"; repo="$REPLY"
        echo "  Agar puller bisa membaca repo lewat SFTP, setelah tiap backup repo diberi grup"
        echo "  di bawah ini dan permission baca-tulis grup. Isi - untuk melewati."
        [ "$old_kind" = 3 ] || repo_group="backup"
        ask_optional "Grup pembaca repo" "$repo_group"; repo_group="$REPLY"
        ;;
    4)
        command -v rclone &> /dev/null || echo "  [WARN] rclone belum terpasang; pasang sebelum backup pertama."
        ask_required "Remote rclone dan path (mis. b2:bucket/restic)" "$old_path"; repo="rclone:$REPLY"
        ;;
    5) repo="$old_repo" ;;
esac

old_pass="${RESTIC_PASSWORD:-}"
while :; do
    ask_secret "Password repository restic (hilang = backup tidak bisa dibuka!)" "$old_pass"; repo_pass="$REPLY"
    [ -n "$old_pass" ] && [ "$repo_pass" = "$old_pass" ] && break
    ask_secret "Ulangi password"
    [ -n "$repo_pass" ] && [ "$REPLY" = "$repo_pass" ] && break
    echo "  Kosong atau tidak sama, ulangi."
done
if [ -n "$old_pass" ] && [ "$repo_pass" != "$old_pass" ]; then
    echo "  [WARN] Hanya .config yang berubah; password repository restic TIDAK ikut diganti"
    echo "  (untuk itu gunakan 'restic key passwd')."
fi

compressions=("auto (seimbang, disarankan)" "max (terkecil, lebih lambat)" "off (tanpa kompresi)")
compression_def=""
if [ "$rerun" -eq 1 ]; then
    case "${RESTIC_COMPRESSION:-auto}" in
        auto) compression_def=1 ;;
        max) compression_def=2 ;;
        off) compression_def=3 ;;
        *) compression_def=4; compressions+=("Pertahankan: $RESTIC_COMPRESSION") ;;
    esac
fi
ask_choice_def "Level kompresi restic:" "$compression_def" "${compressions[@]}"
case "$REPLY" in 1) compression=auto ;; 2) compression=max ;; 3) compression=off ;; 4) compression="$RESTIC_COMPRESSION" ;; esac

cfg RESTIC_REPOSITORY "$repo"
cfg RESTIC_PASSWORD "$repo_pass"
cfg RESTIC_COMPRESSION "$compression"
[ -n "$repo_group" ] && cfg REPO_GROUP "$repo_group"
if [ -n "$aws_key" ]; then
    cfg AWS_ACCESS_KEY_ID "$aws_key"
    cfg AWS_SECRET_ACCESS_KEY "$aws_secret"
fi
[ -n "$aws_region" ] && cfg AWS_DEFAULT_REGION "$aws_region"

# ---------- target ----------------------------------------------------------

section "Target backup"

count=0
need_mysql=0; need_pg=0

add_db_target() { # engine defaultport defaultuser [host port user pass dbs exclude]
    local engine="$1" dport="$2" duser="$3"
    ask_required "Host" "${4:-127.0.0.1}"; local host="$REPLY"
    ask_required "Port" "${5:-$dport}"; local port="$REPLY"
    ask_required "User" "${6:-$duser}"; local user="$REPLY"
    ask_secret "Password (kosong jika tidak ada)" "${7:-}"; local pass="$REPLY"
    ask "Database (pisahkan spasi, atau * untuk semua)" "${8:-*}"; local dbs="$REPLY"
    if [ "$engine" = "mysql" ]; then
        ask_optional "Tabel yang dikecualikan (pisahkan koma, mis. logs,db1.audit; opsional)" "${9:-}"
    else
        ask_optional "Tabel yang dikecualikan (pisahkan koma, pola pg_dump mis. logs,public.audit_*; opsional)" "${9:-}"
    fi
    local excl="$REPLY"
    count=$((count + 1))
    cfg "T${count}_TYPE" "$engine"
    cfg "T${count}_HOST" "$host"
    cfg "T${count}_PORT" "$port"
    cfg "T${count}_USER" "$user"
    cfg "T${count}_PASS" "$pass"
    cfg "T${count}_DBS" "$dbs"
    cfg "T${count}_EXCLUDE" "$excl"
}

add_files_target() { # [path exclude]
    ask_required "Path folder/file (absolut)" "${1:-}"
    local path="$REPLY"
    [ -e "$path" ] || echo "  [WARN] $path belum ada di mesin ini."
    ask_optional "Pola exclude (pisahkan koma, mis. *.log,node_modules; opsional)" "${2:-}"
    count=$((count + 1))
    cfg "T${count}_TYPE" files
    cfg "T${count}_PATH" "$path"
    cfg "T${count}_EXCLUDE" "$REPLY"
}

keep_target() { # nomor_lama
    local field var
    count=$((count + 1))
    for field in TYPE HOST PORT USER PASS DBS PATH EXCLUDE; do
        var="T${1}_$field"
        [ -n "${!var+x}" ] && cfg "T${count}_$field" "${!var}"
    done
}

# Target lama: pertahankan, ubah, atau hapus
for ((i = 1; i <= ${T_COUNT:-0}; i++)); do
    t="T${i}_TYPE"; type="${!t:-}"
    h="T${i}_HOST"; p="T${i}_PORT"; u="T${i}_USER"; s="T${i}_PASS"; d="T${i}_DBS"
    f="T${i}_PATH"; x="T${i}_EXCLUDE"
    case "$type" in
        files) summary="folder ${!f:-}" ;;
        *) summary="$type ${!u:-}@${!h:-}:${!p:-} db=${!d:-}" ;;
    esac
    ask_choice_def "Target $i: $summary" 1 "Pertahankan" "Ubah" "Hapus"
    [ "$REPLY" = 3 ] && continue
    case "$type" in
        mysql) need_mysql=1 ;;
        postgres) need_pg=1 ;;
    esac
    if [ "$REPLY" = 2 ]; then
        case "$type" in
            mysql) add_db_target mysql 3306 root "${!h:-}" "${!p:-}" "${!u:-}" "${!s:-}" "${!d:-}" "${!x:-}"; continue ;;
            postgres) add_db_target postgres 5432 postgres "${!h:-}" "${!p:-}" "${!u:-}" "${!s:-}" "${!d:-}" "${!x:-}"; continue ;;
            files) add_files_target "${!f:-}" "${!x:-}"; continue ;;
        esac
    fi
    keep_target "$i"
done

while :; do
    add_def=""
    [ "$rerun" -eq 1 ] && [ "$count" -gt 0 ] && add_def=4
    ask_choice_def "Tambah target:" "$add_def" "MySQL / MariaDB" "PostgreSQL" "File / folder" "Selesai"
    case "$REPLY" in
        1) add_db_target mysql 3306 root; need_mysql=1 ;;
        2) add_db_target postgres 5432 postgres; need_pg=1 ;;
        3) add_files_target ;;
        4)
            [ "$count" -gt 0 ] && break
            echo "  Minimal satu target."
            ;;
    esac
done
cfg T_COUNT "$count"

# Cek alat DB sesuai target
missing=(); hints=()
if [ "$need_mysql" -eq 1 ]; then
    need mysqldump "apt install mariadb-client   (atau mysql-client)"
    need mysql "apt install mariadb-client   (atau mysql-client)"
fi
if [ "$need_pg" -eq 1 ]; then
    need pg_dump "apt install postgresql-client"
    need psql "apt install postgresql-client"
fi
if [ "${#missing[@]}" -gt 0 ]; then
    echo
    echo "Pasang dulu yang kurang, lalu jalankan ulang setup.sh:"
    for h in "${hints[@]}"; do echo "  $h"; done
    exit 1
fi

# ---------- retention -------------------------------------------------------

section "Retention (restic forget --prune)"
echo "Berapa snapshot yang disimpan per target. Isi - untuk melewati satu kategori."
keep_def() { # nama_variabel default_setup_pertama
    if [ "$rerun" -eq 1 ]; then echo "${!1:-}"; else echo "$2"; fi
}
ask_number "keep-daily" "$(keep_def KEEP_DAILY 7)";     cfg KEEP_DAILY "$REPLY"
ask_number "keep-weekly" "$(keep_def KEEP_WEEKLY 4)";   cfg KEEP_WEEKLY "$REPLY"
ask_number "keep-monthly" "$(keep_def KEEP_MONTHLY 6)"; cfg KEEP_MONTHLY "$REPLY"
ask_number "keep-yearly" "$(keep_def KEEP_YEARLY 1)";   cfg KEEP_YEARLY "$REPLY"

# ---------- notifikasi ------------------------------------------------------

section "Notifikasi webhook"

notify_def=y
[ "$rerun" -eq 1 ] && [ -z "${NOTIFY_WEBHOOK_URL:-}" ] && notify_def=n
if ask_yn "Aktifkan notifikasi?" "$notify_def"; then
    ask_required "URL webhook" "${NOTIFY_WEBHOOK_URL:-}"; cfg NOTIFY_WEBHOOK_URL "$REPLY"
    ask_secret "Token Bearer (kosong jika tidak perlu)" "${NOTIFY_WEBHOOK_TOKEN:-}"; cfg NOTIFY_WEBHOOK_TOKEN "$REPLY"
    ask "channel_path" "${NOTIFY_CHANNEL_PATH:-server:backup}"; cfg NOTIFY_CHANNEL_PATH "$REPLY"
else
    cfg NOTIFY_WEBHOOK_URL ""
fi

section "Webhook puller (memicu pull setelah backup sukses)"
echo "Event 'run selesai' dikirim ke URL ini setiap akhir run, terpisah dari notifikasi di atas."

pull_def=n
[ -n "${PULL_WEBHOOK_URL:-}" ] && pull_def=y
if ask_yn "Kirim event ke server puller?" "$pull_def"; then
    ask_required "URL webhook puller (mis. http://puller.example.com:8787/webhook)" "${PULL_WEBHOOK_URL:-}"; cfg PULL_WEBHOOK_URL "$REPLY"
    ask_secret "Token Bearer puller" "${PULL_WEBHOOK_TOKEN:-}"; cfg PULL_WEBHOOK_TOKEN "$REPLY"
else
    cfg PULL_WEBHOOK_URL ""
fi

# ---------- tulis config ----------------------------------------------------

[ "${#extra_lines[@]}" -gt 0 ] && CFG_LINES+=("${extra_lines[@]}")
( umask 077; printf '# Dibuat oleh setup.sh pada %s\n%s\n' "$(date '+%F %T')" "$(printf '%s\n' "${CFG_LINES[@]}")" > "$CONFIG.tmp" ) || exit 1
chmod 600 "$CONFIG.tmp"
if [ "$rerun" -eq 1 ] && ! cp -p "$CONFIG" "$CONFIG.bak"; then
    echo "[ERROR] Gagal mencadangkan ke $CONFIG.bak; config tidak diubah." >&2
    rm -f "$CONFIG.tmp"
    exit 1
fi
mv "$CONFIG.tmp" "$CONFIG" || exit 1
echo
echo "[OK] Config ditulis ke $CONFIG (permission 600)"

# ---------- inisialisasi repo ------------------------------------------------

section "Repository"

# shellcheck disable=SC1090
( source "$CONFIG"
  export RESTIC_REPOSITORY RESTIC_PASSWORD RESTIC_COMPRESSION
  [ -n "${AWS_ACCESS_KEY_ID:-}" ] && export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
  [ -n "${AWS_DEFAULT_REGION:-}" ] && export AWS_DEFAULT_REGION
  if restic cat config &> /dev/null; then
      echo "[OK] Repository sudah ada dan bisa dibuka."
      if restic cat config 2> /dev/null | grep -q '"version": *1'; then
          echo "[WARN] Repo format v1 (tanpa kompresi)."
          read -r -p "Upgrade ke v2 sekarang? [y/N]: " a || exit 1
          [[ "${a,,}" == y* ]] && restic migrate upgrade_repo_v2
      fi
  else
      echo "Repository belum ada / tidak bisa diakses."
      read -r -p "Jalankan 'restic init' sekarang? [Y/n]: " a || exit 1
      if [[ "${a,,}" != n* ]]; then
          if restic init; then
              # Repo lokal baru: langsung beri grup + rw grup (backup.sh mengulanginya tiap run)
              if [ -n "${REPO_GROUP:-}" ] && [[ "$RESTIC_REPOSITORY" == /* ]]; then
                  find "$RESTIC_REPOSITORY" -exec chgrp "$REPO_GROUP" {} + \
                      && find "$RESTIC_REPOSITORY" -type d -exec chmod g+rwxs {} + \
                      && find "$RESTIC_REPOSITORY" -type f -exec chmod g+rw {} + \
                      || echo "  [WARN] Gagal mengatur grup/permission repo ke '$REPO_GROUP'."
              fi
          else
              echo "[ERROR] restic init gagal; periksa kredensial/koneksi lalu ulangi."
          fi
      fi
  fi
)

# ---------- cron ------------------------------------------------------------

section "Jadwal (cron)"

sched_def="0 2 * * *"
if [ "$rerun" -eq 1 ] && command -v crontab &> /dev/null; then
    current="$(crontab -l 2> /dev/null | grep -m1 -e '# gcbackup$' -e '# backup-tool$' | awk '$1 ~ /^@/ { print $1; next } { print $1, $2, $3, $4, $5 }')"
    [ -n "$current" ] && sched_def="$current"
fi

while :; do
    ask "Jadwal cron (5 kolom)" "$sched_def"
    if [ "$(wc -w <<< "$REPLY")" -eq 5 ] || [[ "$REPLY" =~ ^@[a-z]+$ ]]; then sched="$REPLY"; break; fi
    echo "  Harus 5 kolom, mis. '0 2 * * *'."
done

if ! command -v crontab &> /dev/null; then
    echo "[WARN] crontab tidak ditemukan; pasang cron sendiri:"
    echo "  $sched \"$DIR/backup.sh\" >/dev/null 2>&1"
else
    entry="$sched \"$DIR/backup.sh\" >/dev/null 2>&1 # backup-tool"
    echo "Entri yang akan dipasang:"
    echo "  $entry"
    if ask_yn "Pasang ke crontab user $USER?" y; then
        { crontab -l 2> /dev/null | grep -v -e '# gcbackup$' -e '# backup-tool$'; echo "$entry"; } | crontab -
        echo "[OK] Cron terpasang."
    else
        echo "Dilewati."
    fi
fi

chmod +x "$DIR/backup.sh" "$DIR/send-notification.sh" 2> /dev/null

echo
echo "Selesai. Coba jalankan manual: $DIR/backup.sh"
