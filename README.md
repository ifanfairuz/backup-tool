# backup-tool

Tool backup berbasis [restic](https://restic.net) untuk **database MySQL/MariaDB**, **PostgreSQL**, dan **file/folder**. Ada juga *puller* yang menyalin hasil backup ke repo lokal secara otomatis setelah backup selesai.

## Cara kerja

```
 Server backup                                   Mesin puller (opsional)
┌──────────────────────┐   snapshot             ┌──────────────────────────┐
│ backup.sh (cron)     │ ─────────────► Repo    │ backup-tool-puller       │
│  • dump DB → restic  │               restic   │  (server webhook)        │
│  • folder → restic   │               remote   │        │                 │
│  • retention (prune) │                 │      │        ▼                 │
└─────────┬────────────┘                 │      │ pull.sh: restic copy     │
          │ webhook "run selesai"        └──────┼──► Repo restic lokal     │
          └─────────────────────────────────────►                          │
                                                └──────────────────────────┘
```

- Dump database langsung dialirkan ke restic (tanpa file sementara), satu snapshot per database.
- Restic mengompresi, mengenkripsi, dan mendeduplikasi data sendiri.
- Setelah semua target sukses, backup mengirim webhook ke puller, lalu puller menyalin snapshot baru ke repo lokal.

## Isi folder

| Path | Fungsi |
|---|---|
| `setup.sh` | Setup interaktif backup: tulis `.config`, pasang cron |
| `backup.sh` | Menjalankan backup (dipanggil cron) |
| `send-notification.sh` | Kirim notifikasi hasil backup ke webhook |
| `restore.sh`, `restore.ps1` | Restore interaktif dari repo ke file biasa (password diminta saat dijalankan) |
| `pull/setup-pull.sh [nama]`, `pull/pull.sh [nama]` | Setup dan jalankan pull per repo (Linux); `pull/notify-pull.sh` mengirim ringkasan |
| `pull/setup-pull.ps1`, `pull/pull.ps1` | Setup dan jalankan pull (Windows) |
| `pull/server/` | Server webhook puller + halaman status (Rust) |
| `pull/Dockerfile` | Image Docker puller |

## Getting started

Contoh alur lengkap: server backup menyimpan repo restic di folder lokal, lalu mesin puller menyalinnya lewat SFTP. Jika tidak memakai puller, lewati langkah 2 dan 6.

### 1. Pasang kebutuhan

Di server backup: `restic` ≥ 0.14, `curl`, `flock`, dan klien database (`mysqldump` / `pg_dump`) sesuai target.

```bash
git clone <url-repo> backup-tool && cd backup-tool
```

### 2. Buat grup dan atur anggotanya

Grup dipakai supaya puller (login SFTP sebagai user lain) bisa membaca dan menulis repo milik user backup. Lakukan di **server backup**:

```bash
# buat grup (nama bebas, default di setup.sh: backup)
sudo groupadd backup

# tambahkan user yang menjalankan cron backup
sudo usermod -aG backup <user-backup>

# tambahkan user yang dipakai puller untuk login SFTP (jika berbeda)
sudo usermod -aG backup <user-sftp>

# cek keanggotaan
getent group backup
```

Keanggotaan grup baru berlaku setelah user **login ulang**. Untuk mencoba tanpa logout: `newgrp backup`, atau `sudo -iu <user-backup>`.

Pengecekan: `id <user-backup>` harus menampilkan `backup`. Kalau user backup bukan anggota, `backup.sh` hanya menulis `[WARN] Gagal mengatur grup/permission` dan backup tetap jalan, tetapi puller tidak bisa mengakses repo.

Jika user backup dan user SFTP adalah user yang sama, cukup satu `usermod`.

### 3. Siapkan folder repo

```bash
sudo mkdir -p /mnt/backup/restic
sudo chown <user-backup>:backup /mnt/backup/restic
sudo chmod 2770 /mnt/backup/restic     # rwx untuk user+grup, setgid agar file baru ikut grup
```

### 4. Jalankan setup backup

```bash
./setup.sh
```

Jawaban penting:

| Pertanyaan | Isi |
|---|---|
| Backend repository | `Lokal / mounted disk` |
| Path repo lokal | `/mnt/backup/restic` |
| Grup pembaca repo | `backup` (nama grup dari langkah 2; `-` untuk melewati) |
| Password repository restic | Simpan di tempat aman. Kalau hilang, backup tidak bisa dibuka |
| Target | Database dan/atau folder yang dibackup |
| Retention | Jumlah snapshot harian/mingguan/bulanan/tahunan |
| Jadwal cron | Mis. `0 2 * * *` (tiap jam 02:00) |

Pada pertanyaan `Jalankan 'restic init' sekarang?` jawab `Y`. Repo langsung dibuat dan diberi grup serta permission baca-tulis grup.

### 5. Coba backup manual

```bash
./backup.sh
tail -n 20 backup.log
ls -la /mnt/backup/restic      # grup harus 'backup', mode rw untuk grup
```

Hasil yang benar: log berakhir dengan `Selesai: 0 target gagal`, dan folder repo berstatus `drwxrws---` dengan grup `backup`. Cron akan mengulangi pengaturan grup/permission ini di tiap run.

### 6. (Opsional) Puller di mesin lain

Di mesin puller, buat kunci SSH khusus **tanpa passphrase** dan daftarkan ke user SFTP di server backup:

```bash
ssh-keygen -t ed25519 -N "" -f ~/.ssh/id_restic
ssh-copy-id -i ~/.ssh/id_restic.pub <user-sftp>@<host-backup>
ssh -i ~/.ssh/id_restic <user-sftp>@<host-backup> id     # harus menampilkan grup backup
```

Lalu ikuti [bagian 4](#4-puller-otomatis-webhook): `./setup-pull.sh <nama>` (sumber `SFTP / SSH`, path `/mnt/backup/restic`), jalankan server puller, dan isi URL webhook serta token repo di `./setup.sh` sisi backup (jalankan ulang; Enter mempertahankan nilai lain).

### 7. Verifikasi restore

```bash
./restore.sh          # Linux; di Windows: .\restore.ps1
```

Skrip menanyakan repo, password (tidak ditampilkan), snapshot, dan folder tujuan.

Detail tiap bagian ada di bawah.

## 1. Backup

Kebutuhan: `restic` ≥ 0.14, `curl`, `flock`, dan klien database sesuai target (`mysqldump` untuk MySQL, `pg_dump` untuk PostgreSQL).

```bash
./setup.sh      # jawab pertanyaan; config disimpan di .config (permission 600)
./backup.sh     # coba jalankan manual
```

Jalankan `./setup.sh` lagi untuk mengubah setting: Enter mempertahankan nilai lama, `-` mengosongkan isian opsional.

`setup.sh` menanyakan:

- **Repo restic**: S3 / S3-compatible, SFTP, folder lokal, atau rclone.
- **Target**: beberapa database MySQL/PostgreSQL (atau `*` untuk semua) dan folder, semuanya ke satu repo.
- **Retention**: berapa snapshot harian/mingguan/bulanan/tahunan yang disimpan.
- **Kompresi** restic (`auto`, `max`, `off`).
- **Webhook notifikasi** (opsional) dan **webhook puller** (opsional).
- **Jadwal cron**, lalu entri cron dipasang otomatis.

**Exclude tabel.** Tiap target database punya isian "Tabel yang dikecualikan" (pisahkan koma, opsional; disimpan di `Tn_EXCLUDE` di `.config`). Tabel itu dilewati sepenuhnya (struktur dan data tidak masuk dump), cocok untuk tabel log besar:

- **MySQL/MariaDB:** `logs` berlaku di semua database target; `db1.audit` hanya di database `db1`. Dikirim ke `mysqldump --ignore-table=db.tabel`.
- **PostgreSQL:** pola `pg_dump -T`, mis. `logs`, `public.audit_*` (wildcard didukung); berlaku di semua database target.

Contoh di `.config`: `T1_EXCLUDE='m_command_result,gcnotif.audit'`. Tabel yang dikecualikan dicatat di log tiap backup.

Jika repo berupa folder lokal dan **Grup pembaca repo** diisi (default `backup`), tiap selesai backup repo di-`chgrp` ke grup itu dan diberi permission baca-tulis grup (`g+rwX`, folder juga setgid agar file baru mewarisi grup), supaya puller bisa membaca dan menulis lewat SFTP. User yang menjalankan backup harus anggota grup tersebut.

Log ada di `backup.log`.

### Restore

Cara termudah: `./restore.sh` (Linux) atau `.\restore.ps1` (Windows). Skrip meminta password repo secara interaktif, lalu memulihkan snapshot yang dipilih ke folder biasa. Bisa juga memakai argumen: `./restore.sh <repo> <folder-tujuan>` / `.\restore.ps1 -Repo <repo> -Target <folder>`.

Atau manual dengan restic:

```bash
export RESTIC_REPOSITORY=...   # sama seperti di .config
export RESTIC_PASSWORD=...

restic snapshots                                   # daftar snapshot
restic restore latest --target /tmp/pulih          # pulihkan folder
restic dump latest /db-namadb.sql | mysql namadb   # pulihkan database MySQL
restic dump latest /db-namadb.sql | psql namadb    # pulihkan database PostgreSQL
```

> Simpan password repo di tempat aman. Kalau hilang, backup tidak bisa dibuka.

## 2. Notifikasi

Jika URL webhook diisi, `backup.sh` mengumpulkan hasil semua target lalu mengirim **satu pesan ringkasan per run** lewat `send-notification.sh`, dengan token Bearer opsional. Pesan dikirim paling akhir, setelah retention dan setelah event ke puller.

Isi ringkasan: jumlah target berhasil/gagal, total data baru, total durasi, status puller, dan daftar target yang gagal beserta tahapnya (plus 5 baris log terakhir). Severity `critical` jika ada target gagal, `info` jika semua berhasil.

Status puller (`ok` / `failed` / `off`) hanya menandakan apakah pemicu ke puller terkirim, bukan hasil pull-nya. Kegagalan mengirim notifikasi **tidak** membuat backup gagal.

## 3. Pull ke repo lokal

Menyalin snapshot dari repo sumber ke repo restic lokal (`restic copy`), lalu menjalankan retention di repo lokal. Config terpisah dari backup.

Linux:

```bash
cd pull
./setup-pull.sh    # repo sumber, repo lokal, retention
./pull.sh
```

Windows (PowerShell, `restic.exe` di PATH):

```powershell
cd pull
.\setup-pull.ps1
.\pull.ps1
```

## 4. Puller otomatis (webhook)

Supaya pull jalan sendiri setelah backup sukses, jalankan server puller di mesin yang sama dengan repo lokal. Satu server bisa melayani **banyak repo**: tiap repo punya sumber, repo lokal, URL webhook, dan token sendiri, dan pull antar-repo berjalan paralel.

```bash
cd pull
./setup-pull.sh web1     # config .config-pull-web1, lalu didaftarkan di repos.json
./setup-pull.sh db       # repo kedua, dst.
# setup mencetak URL webhook (/webhook/<nama>) dan token untuk tiap repo

cd server
cargo build --release
./target/release/backup-tool-puller --listen 0.0.0.0:8787 --ui-token RAHASIA
```

`repos.json` (dibuat oleh `setup-pull`, bisa juga ditulis tangan):

```json
[{"name": "web1", "token": "…"}, {"name": "db", "token": "…"}]
```

`name` 1–32 karakter `A-Z a-z 0-9 _ -`. Di `./setup.sh` (sisi backup), isi **URL webhook puller** `http://<host-puller>:8787/webhook/<nama>` dan token repo itu. Log per repo ada di `pull-<nama>.log`.

- Pull hanya dipicu oleh event "run selesai" yang sukses.
- Webhook yang datang saat pull berjalan digabung menjadi satu pull lanjutan (per repo).
- Server memakai HTTP biasa. Pasang di jaringan privat atau di belakang reverse proxy TLS.
- Opsi lain: `--pull-dir`, `--data-dir`, `--repos`, atau env `PULLER_LISTEN`, `PULLER_PULL_DIR`, `PULL_DATA_DIR`, `PULLER_REPOS`. Lihat `--help`.
- **Mode satu repo (kompatibel):** tanpa `repos.json`, `--token RAHASIA` menjalankan satu repo `default` di `/webhook` dengan `.config-pull`, seperti versi lama.

### Halaman status

Buka `http://<host-puller>:8787/` untuk melihat status tiap repo: backup terakhir (waktu, hasil, target gagal, data baru, durasi) dan pull terakhir (mulai, selesai, durasi, exit code), lengkap dengan badge sukses/gagal/berjalan. Halaman memperbarui diri tiap 10 detik. Data sama tersedia sebagai JSON di `/api/status`. Status disimpan di `state.json` di data dir, jadi tetap ada setelah restart.

- Dengan `--ui-token` (atau `PULLER_UI_TOKEN`): buka `/?token=<token>` sekali (token disimpan di cookie), atau kirim header `Authorization: Bearer <token>`.
- Tanpa `--ui-token`: halaman hanya bisa dibuka dari localhost. Di Docker, atau di belakang reverse proxy, **wajib** isi `PULLER_UI_TOKEN`. Reverse proxy di mesin yang sama membuat semua klien terlihat sebagai localhost, jadi jangan andalkan aturan ini di sana.

### Notifikasi puller

Notifikasi puller bersifat **global**: satu pengaturan (URL, token Bearer, `channel_path`, default `server:puller`) berlaku untuk semua repo, disimpan di `.config-notify` (Windows: `.config-notify.json`) di data dir. Atur lewat `setup-pull`; pertanyaannya muncul di setiap setup repo dengan nilai global sekarang sebagai default, jadi cukup Enter untuk mempertahankannya.

Jika diaktifkan, `pull.sh` / `pull.ps1` mengirim **satu ringkasan per repo di akhir setiap run pull**: hasil copy, jumlah snapshot baru, hasil retention, durasi, dan 5 baris log terakhir jika gagal. Ringkasan dikirim juga saat tidak ada snapshot baru (severity `info`), supaya diam berarti puller bermasalah. Gagal mengirim tidak membuat pull gagal. Jawab `n` pada "Aktifkan notifikasi?" untuk mematikan.

`setup-pull` juga bisa **dijalankan ulang**: config repo yang ada dibaca sebagai default (Enter = tetap, `-` = kosongkan; password tidak ditampilkan), cadangan disimpan sebagai `.bak`, dan baris lain yang Anda tambah sendiri di config dipertahankan.

### Docker

```bash
# build (tambah --build-arg WITH_RCLONE=1 jika sumber via rclone)
docker build -t backup-tool-puller pull/

# setup tiap repo, config dan repos.json disimpan di volume /data
docker run -it --rm -v puller-data:/data \
  --entrypoint /app/setup-pull.sh backup-tool-puller web1

# jalankan server (PULLER_UI_TOKEN wajib agar halaman status bisa dibuka)
docker run -d --name puller -p 8787:8787 -v puller-data:/data \
  -e PULLER_UI_TOKEN=RAHASIA backup-tool-puller
```

### Docker Compose

```bash
cd pull
echo "PULLER_UI_TOKEN=$(openssl rand -hex 16)" > .env
docker compose run --rm setup web1   # ulangi per repo
docker compose up -d
```

Port bisa diganti dengan `PULLER_PORT` di `.env`. Untuk sumber SFTP, aktifkan mount kunci SSH di `docker-compose.yml`.

Saat setup, taruh repo lokal di bawah `/data` (mis. `/data/repo`). Image juga dipublikasikan ke `ghcr.io/<owner>/backup-tool-puller` oleh CI.

## Pengembangan

```bash
cd pull/server
cargo fmt --check && cargo clippy --all-targets -- -D warnings && cargo test
```

CI (`.github/workflows/puller.yml`) menjalankan cek Rust, `shellcheck`, dan build image. Dependabot memperbarui dependensi Rust, GitHub Actions, dan image Docker setiap minggu.

## Catatan keamanan

- `.config` dan `.config-pull*` berisi password dan kunci. File ini sudah masuk `.gitignore`, jangan di-commit.
- Token webhook dikirim lewat header, bukan lewat daftar proses.
