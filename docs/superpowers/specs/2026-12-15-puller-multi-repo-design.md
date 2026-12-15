# Puller multi-repo + UI status — design

## Tujuan
Puller saat ini melayani satu repo (satu `.config-pull`, satu `/webhook`, satu worker). Ubah agar:
1. Banyak repo; tiap repo = 1 sumber, 1 target lokal, 1 webhook (path + token sendiri).
2. Halaman UI sederhana (baca-saja) untuk melihat status backup dan pull tiap repo.

Non-goals: tombol "pull sekarang", edit config lewat UI, riwayat panjang (hanya status terakhir), perubahan sisi `backup.sh`.
Anti-goal: token webhook bocor ke UI/`/api/status`; satu repo yang macet menghambat repo lain.

## Pendekatan (dipilih: Cara 1)
- **Cara 1 (dipilih):** `repos.json` eksplisit + `.config-pull-<name>` bash per repo. Tidak perlu mem-parse bash di Rust.
- Cara 2 (ditolak): server memindai `.config-pull-*` dan mem-parse `KEY=value`; rawan salah (quoting), repo baru tak terlihat sebelum restart.

## Desain
**Registry** `repos.json` (default `$PULL_DATA_DIR/repos.json`, opsi `--repos`/`PULLER_REPOS`):
`[{"name":"web1","token":"...","config":".config-pull-web1"}]`
- `name`: `[A-Za-z0-9_-]{1,32}`, unik. `config` relatif terhadap data dir. Validasi saat start; error → exit 2.
- Kompatibilitas: bila `repos.json` tidak ada tapi `--token`/`PULLER_TOKEN` ada, jalan mode lama: satu repo `default` memakai `.config-pull`, endpoint `/webhook` tetap hidup.

**Webhook:** `POST /webhook/<name>`, Bearer token milik repo itu (constant-time). Nama tak dikenal → 404. Aturan trigger, idempotency key, dan penggabungan pending sama seperti sekarang, tetapi per repo.

**Worker:** satu thread + `pending`/`last_key` per repo. Pull berjalan paralel antar repo. Menjalankan `pull.sh <name>` / `pull.ps1 -Name <name>`.

**Skrip pull:** terima argumen nama repo; config `.config-pull-<name>`, lock `.pull-<name>.lock`, log `pull-<name>.log` di data dir. Tanpa argumen = perilaku lama. `setup-pull.sh|ps1 <name>` menulis config per nama dan (opsional) menambah entri ke `repos.json`.

**Status** (disimpan di `state.json`, ditulis atomik via rename, dimuat saat start). Per repo:
- `backup`: waktu terima, severity run terakhir (dari webhook "run"), jumlah target gagal bila ada di payload, ringkasan dari `title`/`message` dipotong. Event non-run sukses/gagal per target juga dicatat di daftar ringkas bila datang ke endpoint ini (dibatasi 20 terakhir).
- `pull`: `running`, waktu mulai/selesai terakhir, durasi, exit code, hasil (sukses/gagal), `pending`.
- Jumlah snapshot lokal: **tidak** di v1 (butuh menjalankan restic dari server); catatan sebagai kemungkinan lanjutan.

**UI:** `GET /` mengembalikan HTML statis yang di-embed (`include_str!`), tanpa dependensi/CDN. Memanggil `GET /api/status` (JSON, tanpa token webhook) tiap 10 detik. Satu baris/kartu per repo: nama, badge (hijau sukses, merah gagal, biru berjalan, abu belum pernah), backup terakhir, pull terakhir, durasi. Waktu ditampilkan lokal browser.
- Auth: `--ui-token`/`PULLER_UI_TOKEN`, dikirim sebagai Bearer atau `?token=` lalu disimpan cookie `HttpOnly`/`SameSite=Strict`. Bila tidak diisi, UI dan `/api/status` hanya menjawab klien dari loopback (cek alamat peer); selain itu 403.
- Escape semua teks dari payload di UI (`textContent`, bukan `innerHTML`).

**Docker/CI/README:** Dockerfile menyalin skrip sama; README bagian 4 diperbarui (multi-repo, UI, `repos.json`). Test Rust: parsing/validasi registry, routing per nama + token, trigger, state save/load, format JSON status. `shellcheck` tetap lulus.

## Keputusan saya (bukan dari Anda)
Mode kompatibilitas satu-repo; `state.json`; polling 10 dtk; token UI terpisah + loopback-only default; tanpa jumlah snapshot di v1.

## Diserahkan ke pelaksana
Nama struct/modul, tata letak CSS, format persis tanggal, penanganan `state.json` korup (anggap kosong + log).
