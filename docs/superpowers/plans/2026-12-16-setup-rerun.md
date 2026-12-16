# Setup Rerun Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** `setup.sh` bisa dijalankan ulang; Enter mempertahankan nilai lama.

**Architecture:** Saat `.config` ada, setup men-`source`-nya lalu memakai nilainya sebagai default wizard yang sama. Config ditulis hanya di akhir, lewat file sementara lalu `mv`.

**Tech Stack:** Bash; uji memakai skrip bash dengan perintah tiruan di `PATH`.

**Spec:** `docs/superpowers/specs/2026-12-16-setup-rerun-design.md`

## Global Constraints

- Teks prompt berbahasa Indonesia. `.config` tetap permission 600.
- Secret tidak pernah dicetak ke layar.
- Enter = tetap; `-` = kosongkan (isian opsional) atau lewati (retention).
- Setup pertama kali: urutan pertanyaan dan default tidak berubah.
- Uji tidak boleh menyentuh `.config` atau crontab asli.
- `shellcheck setup.sh tests/setup_test.sh` bersih, bila shellcheck tersedia.

## Review Focus

- `.config` diedit manual dengan backend lain (`b2:`, `rest:`): Enter tidak boleh mengubah repo atau membuang kredensial.
- Password berisi spasi, `$`, `'`, `*`: tetap sama persis setelah beberapa kali rerun.
- stdin habis / Ctrl+D di tengah: keluar non-zero, `.config` dan `.config.bak` tidak berubah, tidak loop terus.
- Jadwal cron berisi `*`: tidak boleh ter-expand jadi nama file.
- Variabel `AWS_*` dari environment shell tidak boleh masuk ke `.config`.

---

### Task 1: Wizard terisi nilai lama

**Files:**
- Modify: `setup.sh`
- Modify: `README.md` (bagian "1. Backup")
- Create: `tests/setup_test.sh`

**Interfaces (helper di `setup.sh`):**
- `ask prompt default`, `ask_required prompt default`: tidak berubah; kegagalan `read` di semua helper dan prompt langsung → `exit 1`.
- `ask_optional prompt default` → `REPLY`; `-` menghasilkan kosong.
- `ask_secret prompt [old]` → `REPLY`; bila `old` tidak kosong, hint `[Enter = tetap, - = kosongkan]`.
- `ask_choice_def prompt default_no opsi...` → `REPLY`; `default_no` kosong = tanpa default (perilaku lama).
- `ask_number prompt default`: `-` menghasilkan kosong.

- [ ] **Step 1: Tulis uji `tests/setup_test.sh`**

Harness: tiap kasus menyalin `setup.sh` ke direktori `mktemp -d`; stub di `PATH`: `restic` (`version` → `restic 0.17.0`, lainnya exit 0), `curl`, `flock`, `mysql`, `mysqldump`, `pg_dump`, `psql`, dan `crontab` (`-l` membaca `$T/cron`, `-` menulisnya). Jalankan dengan `timeout 10`, `env -u AWS_ACCESS_KEY_ID` kecuali di kasus environment.

Config awal (ditulis dengan `printf %q`): repo `s3:https://minio.example.com/bkt/pre`, password `p a$s'*w`, AWS key `AK` / secret `SK`, `T1` mysql (`T1_DBS=*`), `T2` files `/etc` exclude `*.log`, `KEEP_DAILY=3`, `KEEP_WEEKLY=` kosong, webhook notif dan puller terisi beserta token, baris manual `EXTRA_FLAG=1`. Crontab awal: `30 4 * * 1 "$T/backup.sh" >/dev/null 2>&1 # backup-tool`.

`vals FILE` = isi config tanpa baris komentar, di-`sort`.

```bash
# test_enter_keeps_all: dua kali `yes '' | run`
assert_eq "$(vals before)" "$(vals "$T/.config")"
assert_eq "$(cat cron.before)" "$(cat "$T/cron")"
assert_eq 600 "$(stat -c %a "$T/.config")"
assert_no_output 'p a$s'          # secret tidak tampil; juga SK dan token

# test_unknown_backend_kept: RESTIC_REPOSITORY=b2:bkt:dir, B2_ACCOUNT_KEY=xyz
assert_eq "$(vals before)" "$(vals "$T/.config")"

# test_env_not_leaked: config repo lokal tanpa AWS, AWS_ACCESS_KEY_ID=ENVKEY di env
assert_not_contains "$T/.config" ENVKEY

# test_eof_aborts: printf '\n\n' | run
assert_rc_nonzero_not_124
assert_eq "$(cat before)" "$(cat "$T/.config")"; assert_no_file "$T/.config.bak"

# test_edit: input baris per baris
#  - ganti backend ke lokal /mnt/r, grup dikosongkan
#  - T1 hapus, T2 pertahankan, tambah target files /srv
#  - KEEP_DAILY '-', webhook puller dimatikan
assert_not_contains "$T/.config" AWS_
assert_contains "$T/.config" 'T_COUNT=2'
assert_contains "$T/.config" 'T1_PATH=/etc'
assert_contains "$T/.config" 'T2_PATH=/srv'
assert_not_contains "$T/.config" 'T1_HOST'
assert_contains "$T/.config" "KEEP_DAILY=''"
assert_contains "$T/.config" "PULL_WEBHOOK_URL=''"
assert_not_contains "$T/.config" PULL_WEBHOOK_TOKEN
assert_contains "$T/.config" 'EXTRA_FLAG=1'
assert_file "$T/.config.bak"

# test_fresh: tanpa .config dan tanpa crontab, jawab setup dari awal (repo lokal, 1 target files)
assert_contains "$T/.config" 'T_COUNT=1'
assert_contains "$T/cron" '0 2 * * *'
```

- [ ] **Step 2: Jalankan dan pastikan gagal**

Run: `bash tests/setup_test.sh`
Expected: `test_fresh` lulus; kasus rerun gagal.

- [ ] **Step 3: Implementasi di `setup.sh`**

- **Muat:** bila `.config` ada, `unset` semua variabel yang dikenal setup (termasuk `AWS_*`) lalu `source`. Bila tidak ada, `unset` juga, supaya environment tidak bocor. Simpan baris yang bukan komentar/kosong dan bukan kunci dikenal (`RESTIC_*` tiga itu, `REPO_GROUP`, `AWS_*` tiga itu, `T_COUNT`, `T<n>_*`, `KEEP_*`, `NOTIFY_*`, `PULL_WEBHOOK_*`) untuk ditulis ulang apa adanya.
- **Tanpa "Timpa?"**: cetak satu baris "Config ditemukan, Enter untuk mempertahankan nilai."
- **Backend:** default dari awalan repo (`s3:`, `sftp:`, `/`, `rclone:`), lalu urai jadi default tiap isian; skema S3 boleh tidak ada. Bila isian tidak berubah, pakai string repo lama persis. Awalan lain: tambah opsi 5 "Pertahankan: <repo>" sebagai default; `AWS_*` ikut dipertahankan. Grup repo default `backup` hanya bila sebelumnya bukan repo lokal.
- **Password:** Enter = tetap tanpa konfirmasi; bila diganti, cetak peringatan bahwa password repository restic tidak ikut berubah.
- **Target:** untuk tiap target lama cetak ringkasan (tanpa password) lalu `ask_choice_def` "Pertahankan" (default) / "Ubah" / "Hapus". `add_db_target` menerima nilai lama sebagai default; tipe tidak bisa diubah (hapus lalu tambah). Nomor diurutkan ulang lewat `count`. Menu tambah default "Selesai" bila `count > 0`.
- **Retention & webhook:** default dari nilai lama (kosong tetap kosong bila config ada); default ya/tidak webhook = URL lama tidak kosong. `channel_path` default lama.
- **Tulis:** ke `$CONFIG.tmp` (umask 077), lalu `cp -p` config lama ke `.config.bak`, lalu `mv`.
- **Cron:** default = 5 kolom pertama entri `# backup-tool` / `# gcbackup` yang ada (ambil dengan `awk`, selalu dikutip), kalau tidak ada `0 2 * * *`.

README, sesudah blok `./setup.sh`: "Jalankan `./setup.sh` lagi untuk mengubah setting: Enter mempertahankan nilai lama, `-` mengosongkan isian opsional."

- [ ] **Step 4: Jalankan uji**

Run: `bash tests/setup_test.sh && { ! command -v shellcheck >/dev/null || shellcheck setup.sh tests/setup_test.sh; }`
Expected: semua kasus PASS, exit 0.

- [ ] **Step 5: Commit**

```bash
git add setup.sh README.md tests/setup_test.sh docs/superpowers/plans/2026-12-16-setup-rerun.md
git commit -m "feat(setup): bisa dijalankan ulang dengan nilai lama sebagai default"
```
