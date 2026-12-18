# Notifikasi Ringkasan Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Satu notifikasi ringkasan per run backup, dikirim paling akhir setelah retention, grup repo, dan pemicu puller.

**Architecture:** `backup.sh` mencatat hasil tiap target ke file TSV sementara alih-alih mengirim. `send-notification.sh` mendapat mode `summary` yang membaca file itu dan mengirim satu POST. Event `run` ke puller tidak berubah.

**Tech Stack:** bash, curl, restic (di tes: tiruan).

**Spec:** `docs/superpowers/specs/2026-12-18-notifikasi-ringkasan-design.md`

## Global Constraints

- Notifikasi tidak pernah menggagalkan backup (exit 0, gagal kirim = `[WARN]`).
- Severity `critical` bila ada target gagal, `info` bila tidak.
- `idempotency_key` = `backup-<host>-summary-<run_ts>`.
- Metadata: `backup_host, total, succeeded, failed, size_bytes, duration_seconds, puller, failed_targets`.
- Mode lama (8-10 argumen, termasuk `run` ke puller) tetap bekerja tanpa perubahan.
- Gaya tes: seperti `tests/setup_test.sh` (tiruan di `$T/bin`, `fail`/`ok`).

## Review Focus

- Semua target sukses: tidak ada bagian "target gagal", severity `info`.
- File hasil kosong (tidak ada target): tetap kirim ringkasan 0/0, tidak error.
- Nama target / log berisi tanda kutip, `\`, atau newline: JSON tetap valid.
- `NOTIFY_WEBHOOK_URL` kosong: tidak ada curl dipanggil.
- Puller tidak dikonfigurasi vs gagal terkirim: status berbeda (`off` / `failed`).

---

### Task 1: Mode `summary` di send-notification.sh

**Files:**
- Modify: `send-notification.sh`
- Create: `tests/notify_test.sh`

**Interfaces:**
- Produces: `send-notification.sh summary <results_file> <run_ts> <log_file> <puller_status>`; `puller_status` ∈ `ok|failed|off`. `results_file` berisi baris TSV: `status<TAB>stage<TAB>name<TAB>source<TAB>snapshot<TAB>size_bytes<TAB>duration`.

- [ ] **Step 1: Tulis `tests/notify_test.sh`** dengan `curl` tiruan yang menyimpan stdin body ke `$T/body` dan menghitung panggilan ke `$T/calls`. Kasus (nama fungsi tes → assertion pada isi `$T/body`, divalidasi dengan `python3 -c 'import json,sys;json.load(...)'`):
  - `summary_all_ok`: 2 baris success → `"severity":"info"`, `"failed":0`, `"succeeded":2`, tidak memuat `Target gagal`.
  - `summary_with_failure`: 1 success + 1 failed (`failed dump mysql:app`) → `"severity":"critical"`, `"failed":1`, pesan memuat `mysql:app` dan `dump`, `"failed_targets":"mysql:app"`.
  - `summary_empty`: file kosong → `"total":0`, JSON valid.
  - `summary_special_chars`: nama target `a"b\c` dan log berisi newline → JSON valid.
  - `summary_puller_status`: `ok`/`failed`/`off` masing-masing muncul sebagai `"puller":"<nilai>"`.
  - `summary_url_empty`: `NOTIFY_WEBHOOK_URL=""` → `$T/calls` tidak ada.
  - `legacy_mode_unchanged`: panggilan 9 argumen lama tetap menghasilkan `"target":"<name>"`.

- [ ] **Step 2: Jalankan** `bash tests/notify_test.sh` — Expected: FAIL (mode summary belum ada).

- [ ] **Step 3: Implementasi** di `send-notification.sh`: cabang awal `if [ "${1:-}" = summary ]` sebelum parsing lama. Pakai ulang `json_str`, `human_size`, `curl_cfg`, dan blok POST (pindahkan ke fungsi `post_json <body> <label>` yang dipakai kedua mode). Hitung total/succeeded/failed/size/durasi dengan `awk -F'\t'`. Pesan: baris jumlah, total data baru, durasi, status puller, lalu per target gagal `- <name> (tahap: <stage>)`; bila ada gagal, tambahkan 5 baris terakhir `log_file`. Tambahkan `summary` ke komentar pemakaian di header.

- [ ] **Step 4: Jalankan** `bash tests/notify_test.sh` — Expected: semua PASS; `shellcheck send-notification.sh` bersih.

- [ ] **Step 5: Commit** `git add send-notification.sh tests/notify_test.sh && git commit -m "feat(notify): mode summary untuk satu notifikasi per run"`

### Task 2: backup.sh mengumpulkan hasil dan mengirim di akhir

**Files:**
- Modify: `backup.sh`
- Create: `tests/backup_summary_test.sh`

**Interfaces:**
- Consumes: mode `summary` dari Task 1.
- Produces: `notify()` di `backup.sh` kini hanya menambah baris TSV ke `$results_file` (argumen tetap: `status stage name source snapshot size duration`).

- [ ] **Step 1: Tulis `tests/backup_summary_test.sh`** dengan lingkungan sementara: salin `backup.sh` dan `send-notification.sh`, `.config` berisi satu target `files` + `NOTIFY_WEBHOOK_URL` + `PULL_WEBHOOK_URL`, `restic` tiruan (keluarkan `{"message_type":"summary","snapshot_id":"abc","data_added":10}`; exit code diatur env), `curl` tiruan yang menambahkan setiap body ke `$T/bodies` beserta URL. Tes:
  - `one_summary_per_run`: dua target files sukses → tepat 1 body ke URL notifikasi dengan `"succeeded":2`, dan 1 body `run` ke URL puller.
  - `puller_before_summary`: urutan di `$T/bodies`: puller dulu, notifikasi ringkasan terakhir.
  - `failure_in_summary`: restic tiruan gagal (exit 1) untuk satu target → body ringkasan `critical`, memuat nama target, tetap hanya 1 pesan ke URL notifikasi.
  - `puller_failed_status`: `curl` tiruan gagal untuk URL puller → ringkasan memuat `"puller":"failed"`; tanpa `PULL_WEBHOOK_URL` → `"puller":"off"`.

- [ ] **Step 2: Jalankan** `bash tests/backup_summary_test.sh` — Expected: FAIL.

- [ ] **Step 3: Implementasi** di `backup.sh`: `results_file="$(mktemp)"` (tambahkan ke `trap`); `notify()` menulis `printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$@" >> "$results_file"`. Di akhir (setelah blok grup repo): kirim event `run` ke puller seperti sekarang tetapi tangkap exit status curl-nya menjadi `puller_status` (`off` bila `PULL_WEBHOOK_URL` kosong). Agar status terkirim terbaca, `send-notification.sh` mode lama keluar 0 selalu — buat ia mencetak/ber-exit `0` tetap, dan tentukan status dari baris `[INFO] Notifikasi terkirim` pada keluarannya (tangkap output, `grep -q terkirim`). Terakhir panggil `bash "$NOTIFY" summary "$results_file" "$run_ts" "$LOG_FILE" "$puller_status"`, sebelum baris `Selesai`. Kegagalan retention dan daftar database tetap memanggil `notify` (kini hanya mencatat).

- [ ] **Step 4: Jalankan** kedua tes + `shellcheck backup.sh send-notification.sh` — Expected: PASS, bersih. `bash -n backup.sh` ok.

- [ ] **Step 5: Commit** `git add backup.sh tests/backup_summary_test.sh && git commit -m "feat(backup): kirim satu notifikasi ringkasan di akhir run"`

### Task 3: Dokumentasi

**Files:**
- Modify: `README.md` (bagian `## 2. Notifikasi`, baris 175-177), komentar header `send-notification.sh` jika belum.

- [ ] **Step 1:** Ganti deskripsi "satu pesan JSON per target" dengan: satu pesan ringkasan per run, dikirim setelah retention dan pemicu puller; isi (jumlah sukses/gagal, data baru, durasi, status puller, daftar target gagal); severity; catatan bahwa status puller = terkirimnya pemicu, bukan hasil pull.
- [ ] **Step 2: Commit** `git add README.md && git commit -m "docs(readme): jelaskan notifikasi ringkasan"`
