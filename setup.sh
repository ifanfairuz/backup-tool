#!/usr/bin/env bash

# ==============================================================================
# Setup interaktif backup-tool: menulis .config dan memasang cron.
#
# Dijalankan sebagai root, setup membuat user `backup` (bila belum ada), menyerahkan
# kepemilikan folder ini ke user itu, lalu menjalankan sisa setup SEBAGAI user itu,
# sehingga .config, repo lokal, kunci SSH, dan cron semuanya milik `backup`.
# Nama user bisa diganti: ./setup.sh --user <nama>. Sebagai non-root, setup
# berjalan untuk user yang sedang login seperti biasa.
# ==============================================================================

set -uo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG="$DIR/.config"

BACKUP_USER="backup"
if [ "${1:-}" = "--user" ]; then
    BACKUP_USER="${2:-}"
    shift 2 2> /dev/null || { echo "[ERROR] --user butuh nama user." >&2; exit 2; }
fi
if ! [[ "$BACKUP_USER" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; then
    echo "[ERROR] Nama user tidak valid: $BACKUP_USER" >&2
    exit 2
fi

if [ "$(id -u)" -eq 0 ] && [ "$BACKUP_USER" != "root" ]; then
    if ! id "$BACKUP_USER" &> /dev/null; then
        echo "User '$BACKUP_USER' belum ada; membuat (home /home/$BACKUP_USER)."
        useradd --create-home --shell /bin/bash "$BACKUP_USER" \
            || { echo "[ERROR] useradd gagal." >&2; exit 1; }
    fi
    if ! command -v runuser &> /dev/null; then
        echo "[ERROR] runuser tidak ditemukan; jalankan manual: sudo -u $BACKUP_USER $DIR/setup.sh" >&2
        exit 1
    fi
    chown -R "$BACKUP_USER": "$DIR" || exit 1
    echo "Folder $DIR kini milik '$BACKUP_USER'; melanjutkan setup sebagai '$BACKUP_USER'."
    exec runuser -u "$BACKUP_USER" -- bash "$DIR/setup.sh" --user "$BACKUP_USER" "$@"
fi

# ---------- helper ----------------------------------------------------------

ask() { # prompt default -> REPLY
    local prompt="$1" def="${2:-}"
    if [ -n "$def" ]; then read -r -p "$prompt [$def]: " REPLY; else read -r -p "$prompt: " REPLY; fi
    REPLY="${REPLY:-$def}"
}

ask_required() { # prompt default
    while :; do
        ask "$1" "${2:-}"
        [ -n "$REPLY" ] && return
        echo "  Wajib diisi."
    done
}

ask_secret() { # prompt -> REPLY
    read -r -s -p "$1: " REPLY
    echo
}

ask_yn() { # prompt default(y|n) -> return 0 jika ya
    local def="${2:-y}" hint
    [ "$def" = "y" ] && hint="Y/n" || hint="y/N"
    while :; do
        read -r -p "$1 [$hint]: " REPLY
        REPLY="${REPLY:-$def}"
        case "${REPLY,,}" in
            y | yes | ya) return 0 ;;
            n | no | tidak) return 1 ;;
        esac
    done
}

ask_choice() { # prompt opsi... -> REPLY (nomor terpilih)
    local prompt="$1"; shift
    local i=1 o
    echo "$prompt"
    for o in "$@"; do echo "  $i) $o"; i=$((i + 1)); done
    while :; do
        read -r -p "Pilihan [1-$#]: " REPLY
        [[ "$REPLY" =~ ^[0-9]+$ ]] && [ "$REPLY" -ge 1 ] && [ "$REPLY" -le "$#" ] && return
    done
}

ask_number() { # prompt default(boleh kosong) -> REPLY (angka atau kosong)
    while :; do
        ask "$1" "${2:-}"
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

if [ -f "$CONFIG" ]; then
    echo
    ask_yn ".config sudah ada. Timpa? (cadangan disimpan sebagai .config.bak)" n || { echo "Dibatalkan."; exit 0; }
    cp -p "$CONFIG" "$CONFIG.bak"
fi

# ---------- repo restic -----------------------------------------------------

section "Repository restic"

ask_choice "Backend repository:" "S3 / S3-compatible" "SFTP / SSH" "Lokal / mounted disk" "rclone"
case "$REPLY" in
    1)
        ask_required "Endpoint (mis. https://s3.amazonaws.com atau https://minio.example.com)"
        endpoint="${REPLY#https://}"; endpoint="${endpoint#http://}"; endpoint="${endpoint%/}"
        scheme="https"; [[ "$REPLY" == http://* ]] && scheme="http"
        ask_required "Bucket"; bucket="$REPLY"
        ask "Prefix/folder di dalam bucket (opsional)" ""; prefix="${REPLY#/}"
        repo="s3:$scheme://$endpoint/$bucket${prefix:+/$prefix}"
        ask_required "AWS_ACCESS_KEY_ID"; aws_key="$REPLY"
        ask_secret "AWS_SECRET_ACCESS_KEY"; aws_secret="$REPLY"
        ask "Region (opsional)" ""; aws_region="$REPLY"
        ;;
    2)
        ask_required "Host SFTP"; sftp_host="$REPLY"
        ask_required "User" "$USER"; sftp_user="$REPLY"
        ask_required "Path repo di server (mis. /backups/restic)"; sftp_path="$REPLY"
        repo="sftp:$sftp_user@$sftp_host:$sftp_path"
        echo "  Catatan: SFTP memakai autentikasi kunci SSH. Pastikan login tanpa password sudah jalan"
        echo "  untuk user yang menjalankan cron (ssh $sftp_user@$sftp_host)."
        ;;
    3)
        ask_required "Path repo lokal (mis. /mnt/backup/restic)"; repo="$REPLY"
        ;;
    4)
        command -v rclone &> /dev/null || echo "  [WARN] rclone belum terpasang; pasang sebelum backup pertama."
        ask_required "Remote rclone dan path (mis. b2:bucket/restic)"; repo="rclone:$REPLY"
        ;;
esac

while :; do
    ask_secret "Password repository restic (hilang = backup tidak bisa dibuka!)"; repo_pass="$REPLY"
    ask_secret "Ulangi password"
    [ -n "$repo_pass" ] && [ "$REPLY" = "$repo_pass" ] && break
    echo "  Kosong atau tidak sama, ulangi."
done

ask_choice "Level kompresi restic:" "auto (seimbang, disarankan)" "max (terkecil, lebih lambat)" "off (tanpa kompresi)"
case "$REPLY" in 1) compression=auto ;; 2) compression=max ;; 3) compression=off ;; esac

cfg RESTIC_REPOSITORY "$repo"
cfg RESTIC_PASSWORD "$repo_pass"
cfg RESTIC_COMPRESSION "$compression"
if [ -n "${aws_key:-}" ]; then
    cfg AWS_ACCESS_KEY_ID "$aws_key"
    cfg AWS_SECRET_ACCESS_KEY "$aws_secret"
    [ -n "$aws_region" ] && cfg AWS_DEFAULT_REGION "$aws_region"
fi

# ---------- target ----------------------------------------------------------

section "Target backup"

count=0
need_mysql=0; need_pg=0

add_db_target() { # engine defaultport defaultuser
    local engine="$1" dport="$2" duser="$3"
    ask_required "Host" "127.0.0.1"; local host="$REPLY"
    ask_required "Port" "$dport"; local port="$REPLY"
    ask_required "User" "$duser"; local user="$REPLY"
    ask_secret "Password (kosong jika tidak ada)"; local pass="$REPLY"
    ask "Database (pisahkan spasi, atau * untuk semua)" "*"; local dbs="$REPLY"
    count=$((count + 1))
    cfg "T${count}_TYPE" "$engine"
    cfg "T${count}_HOST" "$host"
    cfg "T${count}_PORT" "$port"
    cfg "T${count}_USER" "$user"
    cfg "T${count}_PASS" "$pass"
    cfg "T${count}_DBS" "$dbs"
}

while :; do
    ask_choice "Tambah target:" "MySQL / MariaDB" "PostgreSQL" "File / folder" "Selesai"
    case "$REPLY" in
        1) add_db_target mysql 3306 root; need_mysql=1 ;;
        2) add_db_target postgres 5432 postgres; need_pg=1 ;;
        3)
            ask_required "Path folder/file (absolut)"
            path="$REPLY"
            [ -e "$path" ] || echo "  [WARN] $path belum ada di mesin ini."
            ask "Pola exclude (pisahkan koma, mis. *.log,node_modules; opsional)" ""
            count=$((count + 1))
            cfg "T${count}_TYPE" files
            cfg "T${count}_PATH" "$path"
            cfg "T${count}_EXCLUDE" "$REPLY"
            ;;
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
echo "Berapa snapshot yang disimpan per target. Kosongkan untuk melewati satu kategori."
ask_number "keep-daily" 7;    cfg KEEP_DAILY "$REPLY"
ask_number "keep-weekly" 4;   cfg KEEP_WEEKLY "$REPLY"
ask_number "keep-monthly" 6;  cfg KEEP_MONTHLY "$REPLY"
ask_number "keep-yearly" 1;   cfg KEEP_YEARLY "$REPLY"

# ---------- notifikasi ------------------------------------------------------

section "Notifikasi webhook"

if ask_yn "Aktifkan notifikasi?" y; then
    ask_required "URL webhook"; cfg NOTIFY_WEBHOOK_URL "$REPLY"
    ask_secret "Token Bearer (kosong jika tidak perlu)"; cfg NOTIFY_WEBHOOK_TOKEN "$REPLY"
    ask "channel_path" "server:backup"; cfg NOTIFY_CHANNEL_PATH "$REPLY"
else
    cfg NOTIFY_WEBHOOK_URL ""
fi

section "Webhook puller (memicu pull setelah backup sukses)"
echo "Event 'run selesai' dikirim ke URL ini setiap akhir run, terpisah dari notifikasi di atas."

if ask_yn "Kirim event ke server puller?" n; then
    ask_required "URL webhook puller (mis. http://puller.example.com:8787/webhook)"; cfg PULL_WEBHOOK_URL "$REPLY"
    ask_secret "Token Bearer puller"; cfg PULL_WEBHOOK_TOKEN "$REPLY"
else
    cfg PULL_WEBHOOK_URL ""
fi

# ---------- tulis config ----------------------------------------------------

( umask 077; printf '# Dibuat oleh setup.sh pada %s\n%s\n' "$(date '+%F %T')" "$(printf '%s\n' "${CFG_LINES[@]}")" > "$CONFIG" )
chmod 600 "$CONFIG"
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
          read -r -p "Upgrade ke v2 sekarang? [y/N]: " a
          [[ "${a,,}" == y* ]] && restic migrate upgrade_repo_v2
      fi
  else
      echo "Repository belum ada / tidak bisa diakses."
      read -r -p "Jalankan 'restic init' sekarang? [Y/n]: " a
      if [[ "${a,,}" != n* ]]; then
          restic init || echo "[ERROR] restic init gagal; periksa kredensial/koneksi lalu ulangi."
      fi
  fi
)

# ---------- cron ------------------------------------------------------------

section "Jadwal (cron)"

while :; do
    ask "Jadwal cron (5 kolom)" "0 2 * * *"
    [ "$(wc -w <<< "$REPLY")" -eq 5 ] && { sched="$REPLY"; break; }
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
