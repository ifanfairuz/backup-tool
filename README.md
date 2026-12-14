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
| `pull/setup-pull.sh`, `pull/pull.sh` | Setup dan jalankan pull (Linux) |
| `pull/setup-pull.ps1`, `pull/pull.ps1` | Setup dan jalankan pull (Windows) |
| `pull/server/` | Server webhook puller (Rust) |
| `pull/Dockerfile` | Image Docker puller |

## 1. Backup

Kebutuhan: `restic` ≥ 0.14, `curl`, `flock`, dan klien database sesuai target (`mysqldump` untuk MySQL, `pg_dump` untuk PostgreSQL).

```bash
./setup.sh      # jawab pertanyaan; config disimpan di .config (permission 600)
./backup.sh     # coba jalankan manual
```

`setup.sh` menanyakan:

- **Repo restic**: S3 / S3-compatible, SFTP, folder lokal, atau rclone.
- **Target**: beberapa database MySQL/PostgreSQL (atau `*` untuk semua) dan folder, semuanya ke satu repo.
- **Retention**: berapa snapshot harian/mingguan/bulanan/tahunan yang disimpan.
- **Kompresi** restic (`auto`, `max`, `off`).
- **Webhook notifikasi** (opsional) dan **webhook puller** (opsional).
- **Jadwal cron**, lalu entri cron dipasang otomatis.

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

Supaya pull jalan sendiri setelah backup sukses, jalankan server puller di mesin yang sama dengan repo lokal:

```bash
cd pull/server
cargo build --release
./target/release/backup-tool-puller --token RAHASIA --listen 0.0.0.0:8787
```

Lalu di `./setup.sh` (sisi backup), isi **URL webhook puller** `http://<host-puller>:8787/webhook` dan token yang sama.

- Pull hanya dipicu oleh event "run selesai" yang sukses.
- Webhook yang datang saat pull berjalan digabung menjadi satu pull lanjutan.
- Server memakai HTTP biasa. Pasang di jaringan privat atau di belakang reverse proxy TLS.
- Opsi lain: `--pull-dir`, atau env `PULLER_TOKEN`, `PULLER_LISTEN`, `PULLER_PULL_DIR`. Lihat `--help`.

### Docker

```bash
# build (tambah --build-arg WITH_RCLONE=1 jika sumber via rclone)
docker build -t backup-tool-puller pull/

# setup awal, config disimpan di volume /data
docker run -it --rm -v puller-data:/data \
  --entrypoint /app/setup-pull.sh backup-tool-puller

# jalankan server
docker run -d --name puller -p 8787:8787 -v puller-data:/data \
  -e PULLER_TOKEN=RAHASIA backup-tool-puller
```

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
