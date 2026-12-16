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
| `pull/setup-pull.sh [nama]`, `pull/pull.sh [nama]` | Setup dan jalankan pull per repo (Linux) |
| `pull/setup-pull.ps1`, `pull/pull.ps1` | Setup dan jalankan pull (Windows) |
| `pull/server/` | Server webhook puller + halaman status (Rust) |
| `pull/Dockerfile` | Image Docker puller |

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

Jika repo berupa folder lokal dan **Grup pembaca repo** diisi (default `backup`), tiap selesai backup repo di-`chgrp` ke grup itu dan diberi permission baca grup (`g+rX`), supaya puller bisa membacanya lewat SFTP. User yang menjalankan backup harus anggota grup tersebut. Karena puller hanya punya akses baca, jalankan `restic copy` dengan `--no-lock` bila restic mengeluh tidak bisa menulis lock di repo sumber.

Log ada di `backup.log`.

### Restore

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

Jika URL webhook diisi, `send-notification.sh` mengirim satu pesan JSON per target (berhasil atau gagal) dengan token Bearer opsional. Kegagalan mengirim notifikasi **tidak** membuat backup gagal.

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
