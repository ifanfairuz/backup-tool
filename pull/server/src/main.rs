//! backup-tool-puller: server webhook kecil.
//!
//! Menerima event "run backup selesai" dari backup.sh dan menjalankan pull
//! (pull.sh di Linux, pull.ps1 di Windows) per repo. Tiap repo punya webhook
//! (/webhook/<nama>), token, dan worker sendiri. Webhook yang datang saat pull
//! berjalan digabung menjadi satu pull lanjutan.

use std::collections::BTreeMap;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Arc, Condvar, Mutex};
use std::thread;
use std::time::{Instant, SystemTime, UNIX_EPOCH};

mod registry;
mod state;

use registry::{parse_repos, Repo};
use serde_json::{json, Value};
use state::{backup_from_event, status_json, RepoStatus};
use subtle::ConstantTimeEq;
use tiny_http::{Header, Method, Request, Response, Server};

const MAX_BODY: usize = 64 * 1024;
const DEFAULT_LISTEN: &str = "127.0.0.1:8787";
const LEGACY_NAME: &str = "default";

const HELP: &str = "\
backup-tool-puller - jalankan pull per repo saat backup selesai sukses

Pemakaian:
  backup-tool-puller [--repos <repos.json>] [--listen <addr:port>]
                     [--pull-dir <folder>] [--data-dir <folder>]
                     [--ui-token <token>]
  backup-tool-puller --token <token> ...        (mode satu repo, kompatibel)

Opsi (env sebagai cadangan):
  --repos     / PULLER_REPOS      Daftar repo [{\"name\":..,\"token\":..}]
                                  (default <data-dir>/repos.json)
  --listen    / PULLER_LISTEN     Alamat dengar (default 127.0.0.1:8787)
  --pull-dir  / PULLER_PULL_DIR   Folder berisi pull.sh / pull.ps1
                                  (default: folder induk dari folder server ini)
  --data-dir  / PULL_DATA_DIR     Folder config/log/state (default = pull-dir)
  --ui-token  / PULLER_UI_TOKEN   Token halaman status. Tanpa ini, halaman
                                  hanya bisa dibuka dari localhost.
  --token     / PULLER_TOKEN      Mode satu repo: tanpa repos.json, satu repo
                                  \"default\" di /webhook memakai .config-pull

Endpoint:
  POST /webhook/<nama>   Authorization: Bearer <token repo>; memicu pull untuk
                         event metadata.target == \"run\" dengan severity == \"info\"
  POST /webhook          hanya di mode satu repo
  GET  /healthz          cek hidup

Di backup, isi PULL_WEBHOOK_URL (http://<host>:<port>/webhook/<nama>) dan
PULL_WEBHOOK_TOKEN lewat setup.sh. HTTP biasa: pasang di jaringan privat atau
di belakang reverse proxy TLS.
";

struct Config {
    listen: String,
    pull_dir: PathBuf,
    data_dir: PathBuf,
    repos: Vec<Repo>,
    legacy: bool,
    ui_token: Option<String>,
}

#[derive(Default)]
struct Ctl {
    pending: bool,
    last_key: Option<String>,
    status: RepoStatus,
}

struct RepoCtx {
    name: String,
    token: String,
    ctl: Mutex<Ctl>,
    cv: Condvar,
}

impl RepoCtx {
    fn new(name: &str, token: &str, status: RepoStatus) -> Arc<Self> {
        Arc::new(RepoCtx {
            name: name.to_string(),
            token: token.to_string(),
            ctl: Mutex::new(Ctl {
                status,
                ..Ctl::default()
            }),
            cv: Condvar::new(),
        })
    }
}

struct App {
    repos: Vec<Arc<RepoCtx>>,
    pull_dir: PathBuf,
    data_dir: PathBuf,
    ui_token: Option<String>,
    legacy: bool,
    save_lock: Mutex<()>,
}

fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn log(msg: &str) {
    let secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    println!("[{}] {}", format_utc(secs), msg);
}

/// Format detik epoch ke "YYYY-MM-DD HH:MM:SS" (UTC), tanpa dependensi.
fn format_utc(secs: u64) -> String {
    let days = (secs / 86_400) as i64;
    let rem = secs % 86_400;
    // Algoritma civil-from-days (Howard Hinnant)
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = if m <= 2 { y + 1 } else { y };
    format!(
        "{:04}-{:02}-{:02} {:02}:{:02}:{:02} UTC",
        y,
        m,
        d,
        rem / 3600,
        (rem % 3600) / 60,
        rem % 60
    )
}

fn parse_config() -> Result<Config, String> {
    let mut listen = std::env::var("PULLER_LISTEN").ok();
    let mut token = std::env::var("PULLER_TOKEN").ok().filter(|t| !t.is_empty());
    let mut pull_dir = std::env::var("PULLER_PULL_DIR").ok().map(PathBuf::from);
    let mut data_dir = std::env::var("PULL_DATA_DIR").ok().map(PathBuf::from);
    let mut repos_path = std::env::var("PULLER_REPOS").ok().map(PathBuf::from);
    let mut ui_token = std::env::var("PULLER_UI_TOKEN")
        .ok()
        .filter(|t| !t.is_empty());

    let mut args = std::env::args().skip(1);
    while let Some(a) = args.next() {
        let mut value = |name: &str| args.next().ok_or_else(|| format!("{name} butuh nilai"));
        match a.as_str() {
            "-h" | "--help" => {
                print!("{HELP}");
                std::process::exit(0);
            }
            "--listen" => listen = Some(value("--listen")?),
            "--token" => token = Some(value("--token")?).filter(|t| !t.is_empty()),
            "--pull-dir" => pull_dir = Some(PathBuf::from(value("--pull-dir")?)),
            "--data-dir" => data_dir = Some(PathBuf::from(value("--data-dir")?)),
            "--repos" => repos_path = Some(PathBuf::from(value("--repos")?)),
            "--ui-token" => ui_token = Some(value("--ui-token")?).filter(|t| !t.is_empty()),
            other => return Err(format!("opsi tidak dikenal: {other}")),
        }
    }

    let pull_dir = match pull_dir {
        Some(p) => p,
        None => std::env::current_dir()
            .map_err(|e| e.to_string())?
            .parent()
            .map(Path::to_path_buf)
            .ok_or("tidak bisa menentukan --pull-dir")?,
    };
    let data_dir = data_dir.unwrap_or_else(|| pull_dir.clone());

    let script = pull_script(&pull_dir);
    if !script.is_file() {
        return Err(format!("skrip pull tidak ditemukan: {}", script.display()));
    }

    let repos_path = repos_path.unwrap_or_else(|| data_dir.join("repos.json"));
    let (repos, legacy) = if repos_path.is_file() {
        let text = std::fs::read_to_string(&repos_path)
            .map_err(|e| format!("{}: {e}", repos_path.display()))?;
        (parse_repos(&text)?, false)
    } else if let Some(t) = token {
        (
            vec![Repo {
                name: LEGACY_NAME.to_string(),
                token: t,
            }],
            true,
        )
    } else {
        return Err(format!(
            "tidak ada {} dan tidak ada --token/PULLER_TOKEN",
            repos_path.display()
        ));
    };

    Ok(Config {
        listen: listen.unwrap_or_else(|| DEFAULT_LISTEN.to_string()),
        pull_dir,
        data_dir,
        repos,
        legacy,
        ui_token,
    })
}

fn pull_script(dir: &Path) -> PathBuf {
    dir.join(if cfg!(windows) { "pull.ps1" } else { "pull.sh" })
}

fn authorized(header: Option<&str>, token: &str) -> bool {
    let Some(h) = header else { return false };
    let Some(provided) = h.strip_prefix("Bearer ") else {
        return false;
    };
    provided.as_bytes().ct_eq(token.as_bytes()).into()
}

/// Event yang memicu pull: ringkasan run (target "run") dengan status sukses.
fn should_trigger(v: &Value) -> bool {
    v["metadata"]["target"] == "run" && v["severity"] == "info"
}

/// Jalankan skrip pull untuk satu repo; `name` None = mode satu repo (tanpa argumen).
/// Mengembalikan (exit code, durasi detik).
fn run_pull(dir: &Path, name: Option<&str>) -> (Option<i32>, f64) {
    let script = pull_script(dir);
    let mut cmd = if cfg!(windows) {
        let mut c = Command::new("powershell");
        c.args(["-NoProfile", "-ExecutionPolicy", "Bypass", "-File"])
            .arg(&script);
        if let Some(n) = name {
            c.args(["-Name", n]);
        }
        c
    } else {
        let mut c = Command::new("bash");
        c.arg(&script);
        if let Some(n) = name {
            c.arg(n);
        }
        c
    };
    cmd.current_dir(dir);

    let label = name.unwrap_or(LEGACY_NAME);
    log(&format!("[{label}] pull dimulai: {}", script.display()));
    let start = Instant::now();
    let result = cmd.status();
    let secs = start.elapsed().as_secs_f32();
    match result {
        Ok(s) if s.success() => {
            log(&format!("[{label}] pull selesai sukses ({secs:.1}s)"));
            (Some(0), secs as f64)
        }
        Ok(s) => {
            log(&format!(
                "[{label}] pull GAGAL, exit {} ({secs:.1}s)",
                s.code().map_or("sinyal".to_string(), |c| c.to_string())
            ));
            (s.code(), secs as f64)
        }
        Err(e) => {
            log(&format!("[{label}] pull tidak bisa dijalankan: {e}"));
            (None, secs as f64)
        }
    }
}

fn persist(app: &App) {
    let _g = app.save_lock.lock().unwrap();
    let all: BTreeMap<String, RepoStatus> = app
        .repos
        .iter()
        .map(|r| (r.name.clone(), r.ctl.lock().unwrap().status.clone()))
        .collect();
    if let Err(e) = state::save(&app.data_dir.join("state.json"), &all) {
        log(&format!("gagal menyimpan state.json: {e}"));
    }
}

fn worker(app: Arc<App>, repo: Arc<RepoCtx>) {
    loop {
        {
            let mut c = repo.ctl.lock().unwrap();
            while !c.pending {
                c = repo.cv.wait(c).unwrap();
            }
            c.pending = false;
            c.status.pull.pending = false;
            c.status.pull.running = true;
            c.status.pull.started_at = now();
        }
        let name = (!app.legacy).then_some(repo.name.as_str());
        let (code, secs) = run_pull(&app.pull_dir, name);
        {
            let mut c = repo.ctl.lock().unwrap();
            let p = &mut c.status.pull;
            p.running = false;
            p.finished_at = now();
            p.duration_secs = secs;
            p.exit_code = code;
            p.ok = Some(code == Some(0));
        }
        persist(&app);
    }
}

/// Cari repo dari path `/webhook/<nama>`; `/webhook` hanya di mode satu repo.
fn webhook_repo<'a>(app: &'a App, path: &str) -> Option<&'a Arc<RepoCtx>> {
    let name = if path == "/webhook" {
        if !app.legacy {
            return None;
        }
        LEGACY_NAME
    } else {
        path.strip_prefix("/webhook/")?
    };
    app.repos.iter().find(|r| r.name == name)
}

fn handle_webhook(repo: &RepoCtx, auth: Option<&str>, body: &[u8]) -> (u16, &'static str) {
    if !authorized(auth, &repo.token) {
        return (401, "unauthorized\n");
    }
    let Ok(v) = serde_json::from_slice::<Value>(body) else {
        return (400, "invalid json\n");
    };
    let is_run = v["metadata"]["target"] == "run";

    let key = v["idempotency_key"].as_str().map(str::to_string);
    let mut c = repo.ctl.lock().unwrap();
    if is_run {
        // Status backup dicatat untuk run sukses maupun gagal
        if key.is_none() || c.last_key != key {
            c.status.backup = Some(backup_from_event(&v, now()));
        }
    }
    if !should_trigger(&v) {
        log(&format!(
            "[{}] event diterima, bukan run sukses: tidak memicu pull",
            repo.name
        ));
        return (202, "ignored\n");
    }
    if key.is_some() && c.last_key == key {
        log(&format!(
            "[{}] event duplikat (idempotency_key sama): diabaikan",
            repo.name
        ));
        return (202, "duplicate\n");
    }
    c.last_key = key;
    let merged = c.pending;
    c.pending = true;
    c.status.pull.pending = true;
    repo.cv.notify_one();
    log(&format!(
        "[{}] {}",
        repo.name,
        if merged {
            "event run sukses diterima: digabung dengan pull yang menunggu"
        } else {
            "event run sukses diterima: pull dijadwalkan"
        }
    ));
    (202, "accepted\n")
}

struct Reply {
    code: u16,
    body: String,
    ctype: &'static str,
    headers: Vec<(&'static str, String)>,
}

impl Reply {
    fn text(code: u16, body: &str) -> Reply {
        Reply {
            code,
            body: body.to_string(),
            ctype: "text/plain; charset=utf-8",
            headers: Vec::new(),
        }
    }
}

#[derive(Debug, PartialEq)]
enum UiAuth {
    Ok,
    /// Token benar via query: set cookie lalu redirect ke "/"
    SetCookie,
    Denied,
}

fn ct_eq(a: &str, b: &str) -> bool {
    a.as_bytes().ct_eq(b.as_bytes()).into()
}

/// Izin akses UI: dengan ui_token -> Bearer/cookie/query; tanpa -> hanya loopback.
fn ui_allowed(
    ui_token: Option<&str>,
    peer_is_loopback: bool,
    auth_header: Option<&str>,
    cookie: Option<&str>,
    query_token: Option<&str>,
) -> UiAuth {
    let Some(t) = ui_token else {
        return if peer_is_loopback {
            UiAuth::Ok
        } else {
            UiAuth::Denied
        };
    };
    if authorized(auth_header, t) {
        return UiAuth::Ok;
    }
    let from_cookie = cookie.and_then(|c| {
        c.split(';')
            .filter_map(|kv| kv.trim().strip_prefix("puller_ui="))
            .next()
    });
    if from_cookie.is_some_and(|v| ct_eq(v, t)) {
        return UiAuth::Ok;
    }
    if query_token.is_some_and(|v| ct_eq(v, t)) {
        return UiAuth::SetCookie;
    }
    UiAuth::Denied
}

fn cookie_safe(t: &str) -> bool {
    t.bytes()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~'))
}

fn api_status(app: &App) -> Value {
    let mut repos: Vec<Value> = app
        .repos
        .iter()
        .map(|r| status_json(&r.name, &r.ctl.lock().unwrap().status))
        .collect();
    repos.sort_by(|a, b| a["name"].as_str().cmp(&b["name"].as_str()));
    json!({ "repos": repos })
}

const UI_HTML: &str = include_str!("ui.html");

fn header_value(req: &Request, name: &'static str) -> Option<String> {
    req.headers()
        .iter()
        .find(|h| h.field.equiv(name))
        .map(|h| h.value.as_str().to_string())
}

fn query_param(url: &str, key: &str) -> Option<String> {
    url.split_once('?')?.1.split('&').find_map(|kv| {
        kv.strip_prefix(key)
            .and_then(|r| r.strip_prefix('='))
            .map(str::to_string)
    })
}

fn ui_route(req: &Request, app: &App, path: &str) -> Reply {
    let auth = ui_allowed(
        app.ui_token.as_deref(),
        req.remote_addr().is_some_and(|a| a.ip().is_loopback()),
        header_value(req, "Authorization").as_deref(),
        header_value(req, "Cookie").as_deref(),
        query_param(req.url(), "token").as_deref(),
    );
    match auth {
        UiAuth::Denied => {
            return Reply::text(
                403,
                if app.ui_token.is_some() {
                    "forbidden: token UI diperlukan\n"
                } else {
                    "forbidden: UI hanya untuk localhost; set PULLER_UI_TOKEN (--ui-token) untuk akses dari host lain\n"
                },
            )
        }
        UiAuth::SetCookie if path == "/" => {
            let t = app.ui_token.as_deref().unwrap_or("");
            let mut r = Reply::text(303, "");
            r.headers.push(("Location", "/".to_string()));
            if cookie_safe(t) {
                r.headers.push((
                    "Set-Cookie",
                    format!("puller_ui={t}; HttpOnly; SameSite=Strict; Path=/"),
                ));
            }
            return r;
        }
        _ => {}
    }
    if path == "/" {
        Reply {
            code: 200,
            body: UI_HTML.to_string(),
            ctype: "text/html; charset=utf-8",
            headers: vec![("Cache-Control", "no-store".to_string())],
        }
    } else {
        Reply {
            code: 200,
            body: api_status(app).to_string(),
            ctype: "application/json",
            headers: vec![("Cache-Control", "no-store".to_string())],
        }
    }
}

fn route(req: &mut Request, app: &Arc<App>) -> Reply {
    let method = req.method().clone();
    let path = req.url().split('?').next().unwrap_or("").to_string();

    if path == "/healthz" {
        return if method == Method::Get {
            Reply::text(200, "ok\n")
        } else {
            Reply::text(405, "method not allowed\n")
        };
    }
    if path == "/" || path == "/api/status" {
        return if method == Method::Get {
            ui_route(req, app, &path)
        } else {
            Reply::text(405, "method not allowed\n")
        };
    }
    if !(path == "/webhook" || path.starts_with("/webhook/")) {
        return Reply::text(404, "not found\n");
    }
    let Some(repo) = webhook_repo(app, &path) else {
        return Reply::text(404, "not found\n");
    };
    if method != Method::Post {
        return Reply::text(405, "method not allowed\n");
    }

    let auth = req
        .headers()
        .iter()
        .find(|h| h.field.equiv("Authorization"))
        .map(|h| h.value.as_str().to_string());
    // Cek token sebelum membaca body agar klien tanpa token tidak memakai memori
    if !authorized(auth.as_deref(), &repo.token) {
        return Reply::text(401, "unauthorized\n");
    }

    if req.body_length().is_some_and(|n| n > MAX_BODY) {
        return Reply::text(413, "payload too large\n");
    }
    let mut body = Vec::new();
    if req
        .as_reader()
        .take(MAX_BODY as u64 + 1)
        .read_to_end(&mut body)
        .is_err()
    {
        return Reply::text(400, "cannot read body\n");
    }
    if body.len() > MAX_BODY {
        return Reply::text(413, "payload too large\n");
    }

    let (code, msg) = handle_webhook(repo, auth.as_deref(), &body);
    if code == 202 {
        persist(app);
    }
    Reply::text(code, msg)
}

fn main() {
    let cfg = match parse_config() {
        Ok(c) => c,
        Err(e) => {
            eprintln!("error: {e}\n\n{HELP}");
            std::process::exit(2);
        }
    };

    let server = match Server::http(&cfg.listen) {
        Ok(s) => s,
        Err(e) => {
            eprintln!("error: tidak bisa listen di {}: {e}", cfg.listen);
            std::process::exit(1);
        }
    };

    let mut saved = state::load(&cfg.data_dir.join("state.json"));
    let repos: Vec<Arc<RepoCtx>> = cfg
        .repos
        .iter()
        .map(|r| RepoCtx::new(&r.name, &r.token, saved.remove(&r.name).unwrap_or_default()))
        .collect();
    let app = Arc::new(App {
        repos,
        pull_dir: cfg.pull_dir,
        data_dir: cfg.data_dir,
        ui_token: cfg.ui_token,
        legacy: cfg.legacy,
        save_lock: Mutex::new(()),
    });
    for repo in &app.repos {
        let (app, repo) = (Arc::clone(&app), Arc::clone(repo));
        thread::spawn(move || worker(app, repo));
    }

    log(&format!(
        "backup-tool-puller aktif di http://{} ({} repo, pull-dir: {})",
        cfg.listen,
        app.repos.len(),
        app.pull_dir.display()
    ));

    for mut req in server.incoming_requests() {
        let app = Arc::clone(&app);
        // Satu thread per request agar klien lambat tidak memblokir yang lain
        thread::spawn(move || {
            let r = route(&mut req, &app);
            let mut resp = Response::from_string(r.body).with_status_code(r.code);
            if let Ok(h) = Header::from_bytes("Content-Type", r.ctype) {
                resp.add_header(h);
            }
            for (k, v) in r.headers {
                if let Ok(h) = Header::from_bytes(k, v) {
                    resp.add_header(h);
                }
            }
            let _ = req.respond(resp);
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn auth_ok_and_fail() {
        assert!(authorized(Some("Bearer abc"), "abc"));
        assert!(!authorized(Some("Bearer abd"), "abc"));
        assert!(!authorized(Some("Bearer abcd"), "abc"));
        assert!(!authorized(Some("abc"), "abc"));
        assert!(!authorized(None, "abc"));
    }

    #[test]
    fn trigger_only_on_run_info() {
        let ok: Value =
            serde_json::from_str(r#"{"severity":"info","metadata":{"target":"run"}}"#).unwrap();
        let crit: Value =
            serde_json::from_str(r#"{"severity":"critical","metadata":{"target":"run"}}"#).unwrap();
        let other: Value =
            serde_json::from_str(r#"{"severity":"info","metadata":{"target":"mysql:app"}}"#)
                .unwrap();
        assert!(should_trigger(&ok));
        assert!(!should_trigger(&crit));
        assert!(!should_trigger(&other));
        assert!(!should_trigger(&Value::Null));
    }

    fn app_with(names: &[(&str, &str)], legacy: bool) -> App {
        App {
            repos: names
                .iter()
                .map(|(n, t)| RepoCtx::new(n, t, RepoStatus::default()))
                .collect(),
            pull_dir: PathBuf::new(),
            data_dir: PathBuf::new(),
            ui_token: None,
            legacy,
            save_lock: Mutex::new(()),
        }
    }

    const RUN_OK: &[u8] =
        br#"{"idempotency_key":"k1","severity":"info","title":"ok","metadata":{"target":"run","failures":0}}"#;

    fn pending(r: &RepoCtx) -> bool {
        r.ctl.lock().unwrap().pending
    }

    #[test]
    fn webhook_wrong_token_401() {
        let r = RepoCtx::new("a", "tok", RepoStatus::default());
        assert_eq!(handle_webhook(&r, Some("Bearer x"), RUN_OK).0, 401);
        assert_eq!(handle_webhook(&r, None, RUN_OK).0, 401);
        assert!(!pending(&r));
    }

    #[test]
    fn token_of_other_repo_401_and_no_pull() {
        let app = app_with(&[("a", "ta"), ("b", "tb")], false);
        let b = webhook_repo(&app, "/webhook/b").unwrap();
        assert_eq!(handle_webhook(b, Some("Bearer ta"), RUN_OK).0, 401);
        assert!(!pending(b));
    }

    #[test]
    fn repos_are_independent() {
        let app = app_with(&[("a", "ta"), ("b", "tb")], false);
        let a = webhook_repo(&app, "/webhook/a").unwrap();
        let b = webhook_repo(&app, "/webhook/b").unwrap();
        assert_eq!(handle_webhook(a, Some("Bearer ta"), RUN_OK).0, 202);
        assert!(pending(a));
        assert!(!pending(b));
        // key sama di repo lain bukan duplikat
        assert_eq!(handle_webhook(b, Some("Bearer tb"), RUN_OK).1, "accepted\n");
        assert!(pending(b));
    }

    #[test]
    fn unknown_repo_and_legacy_routes() {
        let app = app_with(&[("a", "ta")], false);
        assert!(webhook_repo(&app, "/webhook/zzz").is_none());
        assert!(webhook_repo(&app, "/webhook").is_none());
        assert!(webhook_repo(&app, "/webhook/a").is_some());
        let legacy = app_with(&[(LEGACY_NAME, "t")], true);
        assert!(webhook_repo(&legacy, "/webhook").is_some());
    }

    #[test]
    fn run_info_triggers_and_records_backup() {
        let r = RepoCtx::new("a", "t", RepoStatus::default());
        assert_eq!(
            handle_webhook(&r, Some("Bearer t"), RUN_OK),
            (202, "accepted\n")
        );
        let c = r.ctl.lock().unwrap();
        assert!(c.pending && c.status.pull.pending);
        assert_eq!(c.status.backup.as_ref().unwrap().title, "ok");
    }

    #[test]
    fn run_critical_records_backup_but_no_pull() {
        let r = RepoCtx::new("a", "t", RepoStatus::default());
        let body =
            br#"{"severity":"critical","title":"gagal","metadata":{"target":"run","failures":2}}"#;
        assert_eq!(
            handle_webhook(&r, Some("Bearer t"), body),
            (202, "ignored\n")
        );
        let c = r.ctl.lock().unwrap();
        assert!(!c.pending);
        let b = c.status.backup.as_ref().unwrap();
        assert_eq!((b.severity.as_str(), b.failures), ("critical", 2));
    }

    #[test]
    fn non_run_event_ignored() {
        let r = RepoCtx::new("a", "t", RepoStatus::default());
        let body = br#"{"severity":"info","metadata":{"target":"mysql:app"}}"#;
        assert_eq!(handle_webhook(&r, Some("Bearer t"), body).1, "ignored\n");
        assert!(r.ctl.lock().unwrap().status.backup.is_none());
    }

    #[test]
    fn duplicate_key_ignored_and_pending_merges() {
        let r = RepoCtx::new("a", "t", RepoStatus::default());
        assert_eq!(handle_webhook(&r, Some("Bearer t"), RUN_OK).1, "accepted\n");
        assert_eq!(
            handle_webhook(&r, Some("Bearer t"), RUN_OK).1,
            "duplicate\n"
        );
        let k2 = br#"{"idempotency_key":"k2","severity":"info","metadata":{"target":"run"}}"#;
        assert_eq!(handle_webhook(&r, Some("Bearer t"), k2).1, "accepted\n");
        assert!(pending(&r));
    }

    #[test]
    fn invalid_json_400() {
        let r = RepoCtx::new("a", "t", RepoStatus::default());
        assert_eq!(handle_webhook(&r, Some("Bearer t"), b"{").0, 400);
    }

    #[test]
    fn ui_loopback_ok_without_token() {
        assert_eq!(ui_allowed(None, true, None, None, None), UiAuth::Ok);
        assert_eq!(ui_allowed(None, false, None, None, None), UiAuth::Denied);
    }

    #[test]
    fn ui_token_modes() {
        let t = Some("sek");
        assert_eq!(
            ui_allowed(t, false, Some("Bearer sek"), None, None),
            UiAuth::Ok
        );
        assert_eq!(
            ui_allowed(t, false, None, Some("a=b; puller_ui=sek"), None),
            UiAuth::Ok
        );
        assert_eq!(
            ui_allowed(t, false, None, None, Some("sek")),
            UiAuth::SetCookie
        );
        assert_eq!(
            ui_allowed(t, true, None, None, Some("salah")),
            UiAuth::Denied
        );
        assert_eq!(
            ui_allowed(t, true, None, Some("puller_ui=x"), None),
            UiAuth::Denied
        );
        // dengan ui_token, loopback saja tidak cukup
        assert_eq!(ui_allowed(t, true, None, None, None), UiAuth::Denied);
    }

    #[test]
    fn api_status_sorted_and_no_tokens() {
        let app = app_with(&[("zeta", "TOKEN-Z"), ("alpha", "TOKEN-A")], false);
        let s = api_status(&app);
        let names: Vec<&str> = s["repos"]
            .as_array()
            .unwrap()
            .iter()
            .map(|r| r["name"].as_str().unwrap())
            .collect();
        assert_eq!(names, ["alpha", "zeta"]);
        assert!(!s.to_string().contains("TOKEN"));
    }

    #[test]
    fn ui_html_never_uses_innerhtml() {
        assert!(!UI_HTML.contains("innerHTML"));
        assert!(UI_HTML.contains("textContent"));
    }

    #[test]
    fn query_param_and_cookie_safe() {
        assert_eq!(
            query_param("/?a=1&token=xyz", "token").as_deref(),
            Some("xyz")
        );
        assert_eq!(query_param("/", "token"), None);
        assert!(cookie_safe("abc-1_2.~"));
        assert!(!cookie_safe("a;b"));
    }

    #[test]
    fn utc_format() {
        assert_eq!(format_utc(0), "1970-01-01 00:00:00 UTC");
        assert_eq!(format_utc(1_781_000_000), "2026-06-09 10:13:20 UTC");
    }
}
