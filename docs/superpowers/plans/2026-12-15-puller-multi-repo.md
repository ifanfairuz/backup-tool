# Puller multi-repo + UI status Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Puller melayani banyak repo (1 repo = 1 sumber + 1 target lokal + 1 webhook) dan menyediakan halaman UI baca-saja berisi status backup dan pull.

**Architecture:** Server Rust (tiny_http) membaca `repos.json`, menjalankan satu worker thread per repo yang memanggil `pull.sh <name>` / `pull.ps1 -Name <name>`, dan menyimpan status ke `state.json`. `GET /` menyajikan HTML ter-embed yang memanggil `GET /api/status`.

**Tech Stack:** Rust (tiny_http 0.12, serde_json 1, subtle 2 — tanpa dependensi baru; serde derive tidak dipakai, JSON dibangun dengan `serde_json::json!`), bash, PowerShell.

**Spec:** `docs/superpowers/specs/2026-12-15-puller-multi-repo-design.md`

## Deviasi dari spec (keputusan saat menulis plan)
- Field `config` di `repos.json` dihapus: skrip menurunkan path config dari `name` (`.config-pull-<name>`; Windows `.config-pull-<name>.json`). Satu sumber kebenaran, tidak ada path yang bisa salah.
- Status backup hanya mencatat event **"run"** terakhir per repo (pengirim `backup.sh` hanya mengirim event ringkasan run ke puller). Daftar 20 event per-target dibuang (YAGNI).

## Global Constraints
- `name` repo: `[A-Za-z0-9_-]{1,32}`, unik; error validasi saat start → exit 2.
- Bearer token dibandingkan constant-time (`subtle`), token per repo; `MAX_BODY` 64 KiB tetap.
- Trigger pull tetap: `metadata.target == "run"` dan `severity == "info"`; dedup `idempotency_key` dan penggabungan `pending` tetap, kini per repo.
- Mode kompatibilitas: tanpa `repos.json` tetapi ada `--token`/`PULLER_TOKEN` → satu repo `default`, config `.config-pull`, endpoint `/webhook` tetap hidup.
- UI: `--ui-token`/`PULLER_UI_TOKEN`; tanpa token → hanya peer loopback (selain itu 403). Cookie `HttpOnly; SameSite=Strict`. Teks payload di UI hanya lewat `textContent`.
- `/api/status` tidak pernah memuat token atau password.
- `state.json` ditulis atomik (tulis file `.tmp` lalu `rename`); korup/tak ada → state kosong + log.
- Komentar dan pesan dalam bahasa Indonesia (gaya repo). CI: `cargo fmt --check`, `cargo clippy --all-targets --locked -- -D warnings`, `cargo test --locked`, `shellcheck`.

## Review Focus
- Dua webhook ke repo berbeda bersamaan: keduanya pull paralel, tidak saling memblokir (test di Task 3).
- Token repo A dipakai di `/webhook/B`: 401, dan tidak memicu pull (Task 3).
- `repos.json` berisi nama duplikat / nama dengan `../` / token kosong: server menolak start (Task 1).
- `state.json` korup atau terpotong: server tetap start dengan state kosong (Task 2).
- Payload dengan `<script>` di `title`: tampil sebagai teks, bukan HTML (Task 4).
- Akses UI di Docker: peer bukan loopback → 403 tanpa `PULLER_UI_TOKEN`; pesan error menyebut cara memperbaikinya (Task 4).
- Pull gagal (exit ≠ 0) atau skrip tak bisa dijalankan: status `pull.ok=false` tercatat, worker tetap hidup (Task 3).

---

### Task 1: Registry repo (`registry.rs`)

**Files:**
- Create: `pull/server/src/registry.rs`
- Modify: `pull/server/src/main.rs` (hanya `mod registry;`)

**Interfaces:**
- Produces:
  - `pub struct Repo { pub name: String, pub token: String }`
  - `pub fn parse_repos(json: &str) -> Result<Vec<Repo>, String>` — array `[{"name","token"}]`; error untuk JSON salah, nama tidak valid, nama duplikat, token kosong, daftar kosong.
  - `pub fn valid_name(s: &str) -> bool`

- [ ] **Step 1: Tulis test gagal** di `registry.rs` (`#[cfg(test)]`): `parses_valid_list` (2 repo → nama & token benar), `rejects_duplicate_name`, `rejects_bad_names` (`""`, `"../x"`, `"a b"`, 33 karakter), `rejects_empty_token`, `rejects_empty_list`, `rejects_invalid_json`.
- [ ] **Step 2:** `cd pull/server && cargo test registry` — Expected: gagal kompilasi/FAIL.
- [ ] **Step 3: Implement** fungsi di atas memakai `serde_json::Value`; pesan error menyebut indeks/nama entri.
- [ ] **Step 4:** `cargo test registry` — Expected: PASS.
- [ ] **Step 5: Commit** — `git add pull/server/src && git commit -m "feat(puller): registry repo"`

### Task 2: State status (`state.rs`)

**Files:**
- Create: `pull/server/src/state.rs`
- Modify: `pull/server/src/main.rs` (`mod state;`)

**Interfaces:**
- Consumes: `Repo` dari Task 1 (nama saja).
- Produces:
  - `#[derive(Default, Clone)] pub struct BackupStatus { pub at: u64, pub severity: String, pub title: String, pub message: String, pub failures: u64, pub size_bytes: u64, pub duration_seconds: u64, pub backup_host: String }`
  - `#[derive(Default, Clone)] pub struct PullStatus { pub running: bool, pub pending: bool, pub started_at: u64, pub finished_at: u64, pub duration_secs: f64, pub exit_code: Option<i32>, pub ok: Option<bool> }`
  - `#[derive(Default, Clone)] pub struct RepoStatus { pub backup: Option<BackupStatus>, pub pull: PullStatus }`
  - `pub fn backup_from_event(v: &Value, now: u64) -> BackupStatus` — string dipotong (`title` 200, `message` 1000), angka non-angka → 0.
  - `pub fn status_json(name: &str, s: &RepoStatus) -> Value`
  - `pub fn save(path: &Path, all: &BTreeMap<String, RepoStatus>) -> io::Result<()>` (atomik) dan `pub fn load(path: &Path) -> BTreeMap<String, RepoStatus>` (korup/tak ada → kosong; `running`/`pending` selalu `false` setelah load).

- [ ] **Step 1: Tulis test gagal:** `backup_from_event_maps_fields` (payload bentuk `send-notification.sh`: `metadata.failures`, `size_bytes`, `duration_seconds`, `backup_host`), `backup_from_event_truncates_and_tolerates_missing`, `save_load_roundtrip` (tempdir di `std::env::temp_dir()` dengan nama unik), `load_corrupt_returns_empty` (isi `{"web1":`), `load_resets_running`, `status_json_has_no_token_keys` (tidak ada key `token`).
- [ ] **Step 2:** `cargo test state` — Expected: FAIL.
- [ ] **Step 3: Implement.** Format file: objek `{name: status_json}`; `load` mem-parse balik field yang sama. Tulis ke `<path>.tmp` lalu `fs::rename`.
- [ ] **Step 4:** `cargo test state` — Expected: PASS.
- [ ] **Step 5: Commit** — `git commit -m "feat(puller): state status + persistensi"`

### Task 3: Worker per repo & routing webhook (refactor `main.rs`)

**Files:**
- Modify: `pull/server/src/main.rs`
- Test: `#[cfg(test)]` di `main.rs` (route diuji lewat fungsi murni, bukan socket)

**Interfaces:**
- Consumes: `Repo`, `parse_repos`, `valid_name` (T1); `RepoStatus`, `backup_from_event`, `save`, `load` (T2).
- Produces:
  - `struct RepoCtx { name: String, token: String, state: Mutex<Ctl>, cv: Condvar }` dengan `Ctl { pending: bool, last_key: Option<String>, status: RepoStatus }`.
  - `struct App { repos: Vec<Arc<RepoCtx>>, pull_dir: PathBuf, data_dir: PathBuf, ui_token: Option<String>, legacy: bool }`
  - `fn webhook_repo<'a>(app: &'a App, path: &str) -> Option<&'a Arc<RepoCtx>>` — `/webhook/<name>`; `/webhook` hanya cocok bila `app.legacy`.
  - `fn handle_webhook(repo: &RepoCtx, auth: Option<&str>, body: &[u8]) -> (u16, &'static str)` — urutan: auth (401) → JSON (400) → trigger (202 ignored) → idempotency → pending. Selalu menyimpan `status.backup` untuk event `target=="run"` (sukses maupun gagal), tapi hanya memicu pull untuk `info`.
  - `fn run_pull(dir: &Path, data_dir: &Path, name: &str) -> (Option<i32>, f64)` — bash `pull.sh <name>` / PowerShell `-File pull.ps1 -Name <name>`; mode legacy memanggil tanpa argumen.
  - Config CLI baru: `--repos`/`PULLER_REPOS` (default `<data_dir>/repos.json`), `--data-dir`/`PULL_DATA_DIR` (default = `pull_dir`), `--ui-token`/`PULLER_UI_TOKEN`; `--token` hanya dipakai mode legacy. Update `HELP`.

- [ ] **Step 1: Tulis test gagal:** `webhook_wrong_token_401`, `token_of_other_repo_401`, `unknown_repo_404` (via `webhook_repo`), `legacy_route_only_when_legacy`, `run_info_triggers_pending_and_records_backup`, `run_critical_records_backup_but_no_pending`, `non_run_event_ignored_202`, `duplicate_key_ignored`, `second_event_merges_pending`, `invalid_json_400`. Tes lama `auth_ok_and_fail`, `trigger_only_on_run_info`, `utc_format` dipertahankan.
- [ ] **Step 2:** `cargo test` — Expected: FAIL.
- [ ] **Step 3: Refactor** `State/Shared/route/worker/main` sesuai Interfaces. Worker: tunggu `pending`, set `running=true`/`started_at`, jalankan, tulis `finished_at/duration/exit_code/ok`, `running=false`, lalu `state::save` (bungkus semua repo; kunci diambil satu per satu, tidak ada kunci bersarang). Gagal start skrip → `ok=false`, `exit_code=None`, worker lanjut. Saat start: `state::load` mengisi status awal. Dokumentasikan mode legacy di `HELP`.
- [ ] **Step 4:** `cargo test && cargo clippy --all-targets --locked -- -D warnings && cargo fmt --check` — Expected: semua PASS.
- [ ] **Step 5: Commit** — `git commit -m "feat(puller): banyak repo, worker per repo, webhook per nama"`

### Task 4: UI dan `/api/status`

**Files:**
- Create: `pull/server/src/ui.html`
- Modify: `pull/server/src/main.rs` (route `GET /`, `GET /api/status`, `GET /healthz` tetap tanpa auth)
- Test: `#[cfg(test)]` di `main.rs`

**Interfaces:**
- Consumes: `App`, `status_json` (T2/T3).
- Produces:
  - `fn ui_allowed(ui_token: Option<&str>, peer_is_loopback: bool, auth_header: Option<&str>, cookie: Option<&str>, query_token: Option<&str>) -> UiAuth` dengan `enum UiAuth { Ok, SetCookie, Denied }` — `SetCookie` bila token benar datang via query (respons menyetel `Set-Cookie: puller_ui=<token>; HttpOnly; SameSite=Strict; Path=/` lalu redirect ke `/`); tanpa `ui_token` → `Ok` hanya jika loopback.
  - `fn api_status(app: &App) -> Value` — `{"repos":[status_json(...)...]}` terurut nama.
  - Respons 403 tanpa token menyebut: "set PULLER_UI_TOKEN untuk akses non-localhost".

- [ ] **Step 1: Tulis test gagal:** `ui_loopback_ok_without_token`, `ui_remote_denied_without_token`, `ui_bearer_ok`, `ui_cookie_ok`, `ui_query_sets_cookie`, `ui_wrong_token_denied`, `api_status_sorted_and_no_tokens` (serialisasi string tidak memuat token repo), `ui_html_has_no_innerhtml_of_data` (assert `include_str!("ui.html")` tidak mengandung `innerHTML`).
- [ ] **Step 2:** `cargo test ui` — Expected: FAIL.
- [ ] **Step 3: Implement** fungsi dan `ui.html`: satu halaman, CSS inline (mendukung light/dark via `prefers-color-scheme`), `fetch('/api/status')` tiap 10 detik, satu kartu per repo: nama, badge (hijau = pull ok, merah = pull gagal atau backup `critical`, biru = `running`, abu = belum ada data), blok "Backup terakhir" (waktu lokal, severity, failures, ukuran, durasi, title), blok "Pull terakhir" (waktu, durasi, exit code). Semua teks dari data lewat `textContent`; kegagalan fetch menampilkan banner "tidak bisa memuat status".
- [ ] **Step 4:** `cargo test && cargo clippy --all-targets --locked -- -D warnings && cargo fmt --check` — Expected: PASS. Lalu cek manual: jalankan server dengan `repos.json` dua repo + skrip palsu, `curl -s localhost:8787/api/status`, buka `/` di browser, kirim webhook dengan `curl -H 'Authorization: Bearer …' -d '{"severity":"info","metadata":{"target":"run"}}' …/webhook/<name>`; kartu berubah biru lalu hijau/merah.
- [ ] **Step 5: Commit** — `git commit -m "feat(puller): UI status dan /api/status"`

### Task 5: Skrip pull per repo

**Files:**
- Modify: `pull/pull.sh`, `pull/pull.ps1`, `pull/setup-pull.sh`, `pull/setup-pull.ps1`

**Interfaces:**
- Consumes: konvensi dari Task 3: `pull.sh <name>`; `pull.ps1 -Name <name>`; tanpa argumen = perilaku lama (`.config-pull`, `pull.log`, `.pull.lock`).
- Produces: dengan nama → config `.config-pull-<name>` (PS: `.config-pull-<name>.json`), log `pull-<name>.log`, lock `.pull-<name>.lock` (PS: mutex memasukkan nama). Nama divalidasi `^[A-Za-z0-9_-]{1,32}$` (exit 2 bila salah). `setup-pull.sh|ps1 [name]` menulis config bernama; bila nama diberikan dan `repos.json` ada/dibuat di data dir, menawarkan menambah entri (nama + token acak 32 hex dari `openssl rand -hex 16` / `RandomNumberGenerator`) dan mencetak URL `/webhook/<name>` serta token sekali.

- [ ] **Step 1:** Edit `pull.sh`: `NAME="${1:-}"`; validasi; turunkan `CONFIG/LOG_FILE/lock` dari `NAME`. `pull.ps1`: `param([string]$Name)` di atas blok skrip, turunan sama.
- [ ] **Step 2:** Edit kedua `setup-pull`: argumen nama, path config, penulisan entri `repos.json` (hindari menimpa; bila nama sudah ada, tolak). Penulisan JSON di bash tanpa `jq`: bila `repos.json` belum ada tulis `[{"name":…,"token":…}]`, bila ada dan `jq` tersedia gunakan `jq`, bila tidak cetak entri untuk ditambahkan manual.
- [ ] **Step 3: Verifikasi:** `shellcheck pull/*.sh` — Expected: tanpa temuan. Uji manual `pull.sh ../x` → exit 2; `pull.sh nama_tak_ada` → exit 2 dengan pesan "Config tidak ditemukan: …/.config-pull-nama_tak_ada"; `pull.sh` tanpa argumen mencari `.config-pull` seperti semula. (Skrip PS diuji manual bila PowerShell tersedia; kalau tidak, laporkan sebagai tidak teruji.)
- [ ] **Step 4: Commit** — `git commit -m "feat(pull): skrip pull dan setup per repo"`

### Task 6: Dokumentasi dan Docker

**Files:**
- Modify: `README.md` (bagian 3, 4, tabel isi folder), `pull/Dockerfile` (komentar penggunaan `repos.json`, tambahan `ENV PULLER_REPOS=/data/repos.json`)

- [ ] **Step 1:** README: format `repos.json`, `setup-pull.sh <nama>`, URL webhook per repo (`/webhook/<nama>`; isi `PULL_WEBHOOK_URL` di `setup.sh` dengan URL itu), halaman UI (`/`, `--ui-token`, aturan loopback, catatan Docker wajib `PULLER_UI_TOKEN`), mode kompatibilitas satu repo.
- [ ] **Step 2:** Dockerfile: tambahkan `ENV PULLER_REPOS=/data/repos.json`; contoh di komentar header.
- [ ] **Step 3: Verifikasi:** `docker build` bila Docker tersedia (jika tidak, laporkan tidak teruji); `cargo test --locked` penuh.
- [ ] **Step 4: Commit** — `git commit -m "docs(puller): multi-repo dan UI"`

---

## Self-review
- Cakupan spec: registry (T1), state/persistensi (T2), worker/webhook per repo + kompatibilitas (T3), UI/auth/api (T4), skrip + setup (T5), README/Docker (T6). Jumlah snapshot sengaja di luar scope sesuai spec.
- Konsistensi tipe: `RepoStatus/BackupStatus/PullStatus` dan `status_json` didefinisikan di T2 dan dipakai apa adanya di T3/T4. Path config diturunkan oleh skrip, bukan server.
