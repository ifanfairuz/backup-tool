//! backup-tool-puller: server webhook kecil.
//!
//! Menerima event "run backup selesai" dari backup.sh dan menjalankan pull
//! (pull.sh di Linux, pull.ps1 di Windows). Webhook yang datang saat pull
//! berjalan digabung menjadi satu pull lanjutan.

use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Arc, Condvar, Mutex};
use std::thread;
use std::time::{Instant, SystemTime, UNIX_EPOCH};

mod registry;
mod state;

use serde_json::Value;
use subtle::ConstantTimeEq;
use tiny_http::{Method, Request, Response, Server};

const MAX_BODY: usize = 64 * 1024;
const DEFAULT_LISTEN: &str = "127.0.0.1:8787";

const HELP: &str = "\
backup-tool-puller - jalankan pull saat backup selesai sukses

Pemakaian:
  backup-tool-puller --token <token> [--listen <addr:port>] [--pull-dir <folder>]

Opsi (env sebagai cadangan):
  --token     / PULLER_TOKEN      Token Bearer (wajib)
  --listen    / PULLER_LISTEN     Alamat dengar (default 127.0.0.1:8787)
  --pull-dir  / PULLER_PULL_DIR   Folder berisi pull.sh / pull.ps1
                                  (default: folder induk dari folder server ini)

Endpoint:
  POST /webhook   Authorization: Bearer <token>; memicu pull untuk event
                  metadata.target == \"run\" dengan severity == \"info\"
  GET  /healthz   cek hidup

Di backup, isi PULL_WEBHOOK_URL (http://<host>:<port>/webhook) dan
PULL_WEBHOOK_TOKEN lewat setup.sh. HTTP biasa: pasang di jaringan privat atau
di belakang reverse proxy TLS.
";

struct Config {
    listen: String,
    token: String,
    pull_dir: PathBuf,
}

#[derive(Default)]
struct State {
    pending: bool,
    last_key: Option<String>,
}

type Shared = Arc<(Mutex<State>, Condvar)>;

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
    let mut token = std::env::var("PULLER_TOKEN").ok();
    let mut pull_dir = std::env::var("PULLER_PULL_DIR").ok().map(PathBuf::from);

    let mut args = std::env::args().skip(1);
    while let Some(a) = args.next() {
        let mut value = |name: &str| args.next().ok_or_else(|| format!("{name} butuh nilai"));
        match a.as_str() {
            "-h" | "--help" => {
                print!("{HELP}");
                std::process::exit(0);
            }
            "--listen" => listen = Some(value("--listen")?),
            "--token" => token = Some(value("--token")?),
            "--pull-dir" => pull_dir = Some(PathBuf::from(value("--pull-dir")?)),
            other => return Err(format!("opsi tidak dikenal: {other}")),
        }
    }

    let token = token
        .filter(|t| !t.is_empty())
        .ok_or("token wajib (--token atau PULLER_TOKEN)")?;

    let pull_dir = match pull_dir {
        Some(p) => p,
        None => std::env::current_dir()
            .map_err(|e| e.to_string())?
            .parent()
            .map(Path::to_path_buf)
            .ok_or("tidak bisa menentukan --pull-dir")?,
    };

    let script = pull_script(&pull_dir);
    if !script.is_file() {
        return Err(format!("skrip pull tidak ditemukan: {}", script.display()));
    }

    Ok(Config {
        listen: listen.unwrap_or_else(|| DEFAULT_LISTEN.to_string()),
        token,
        pull_dir,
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

fn run_pull(dir: &Path) {
    let script = pull_script(dir);
    let mut cmd = if cfg!(windows) {
        let mut c = Command::new("powershell");
        c.args(["-NoProfile", "-ExecutionPolicy", "Bypass", "-File"])
            .arg(&script);
        c
    } else {
        let mut c = Command::new("bash");
        c.arg(&script);
        c
    };
    cmd.current_dir(dir);

    log(&format!("pull dimulai: {}", script.display()));
    let start = Instant::now();
    match cmd.status() {
        Ok(s) if s.success() => log(&format!(
            "pull selesai sukses ({:.1}s)",
            start.elapsed().as_secs_f32()
        )),
        Ok(s) => log(&format!(
            "pull GAGAL, exit {} ({:.1}s)",
            s.code().map_or("sinyal".to_string(), |c| c.to_string()),
            start.elapsed().as_secs_f32()
        )),
        Err(e) => log(&format!("pull tidak bisa dijalankan: {e}")),
    }
}

fn worker(shared: Shared, dir: PathBuf) {
    let (lock, cv) = &*shared;
    loop {
        {
            let mut s = lock.lock().unwrap();
            while !s.pending {
                s = cv.wait(s).unwrap();
            }
            s.pending = false;
        }
        run_pull(&dir);
    }
}

fn route(req: &mut Request, shared: &Shared, token: &str) -> (u16, &'static str) {
    let method = req.method().clone();
    let path = req.url().split('?').next().unwrap_or("").to_string();

    match (method, path.as_str()) {
        (Method::Get, "/healthz") => return (200, "ok\n"),
        (Method::Post, "/webhook") => {}
        (_, "/healthz") | (_, "/webhook") => return (405, "method not allowed\n"),
        _ => return (404, "not found\n"),
    }

    let auth = req
        .headers()
        .iter()
        .find(|h| h.field.equiv("Authorization"))
        .map(|h| h.value.as_str().to_string());
    if !authorized(auth.as_deref(), token) {
        return (401, "unauthorized\n");
    }

    if req.body_length().is_some_and(|n| n > MAX_BODY) {
        return (413, "payload too large\n");
    }
    let mut body = Vec::new();
    if req
        .as_reader()
        .take(MAX_BODY as u64 + 1)
        .read_to_end(&mut body)
        .is_err()
    {
        return (400, "cannot read body\n");
    }
    if body.len() > MAX_BODY {
        return (413, "payload too large\n");
    }

    let Ok(v) = serde_json::from_slice::<Value>(&body) else {
        return (400, "invalid json\n");
    };

    if !should_trigger(&v) {
        log("event diterima, bukan run sukses: diabaikan");
        return (202, "ignored\n");
    }

    let key = v["idempotency_key"].as_str().map(str::to_string);
    let (lock, cv) = &**shared;
    let mut s = lock.lock().unwrap();
    if key.is_some() && s.last_key == key {
        log("event duplikat (idempotency_key sama): diabaikan");
        return (202, "duplicate\n");
    }
    s.last_key = key;
    let merged = s.pending;
    s.pending = true;
    cv.notify_one();
    log(if merged {
        "event run sukses diterima: digabung dengan pull yang menunggu"
    } else {
        "event run sukses diterima: pull dijadwalkan"
    });
    (202, "accepted\n")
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

    let shared: Shared = Arc::new((Mutex::new(State::default()), Condvar::new()));
    {
        let shared = Arc::clone(&shared);
        let dir = cfg.pull_dir.clone();
        thread::spawn(move || worker(shared, dir));
    }

    log(&format!(
        "backup-tool-puller aktif di http://{} (pull-dir: {})",
        cfg.listen,
        cfg.pull_dir.display()
    ));

    let token = Arc::new(cfg.token);
    for mut req in server.incoming_requests() {
        let shared = Arc::clone(&shared);
        let token = Arc::clone(&token);
        // Satu thread per request agar klien lambat tidak memblokir yang lain
        thread::spawn(move || {
            let (code, msg) = route(&mut req, &shared, &token);
            let _ = req.respond(Response::from_string(msg).with_status_code(code));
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

    #[test]
    fn utc_format() {
        assert_eq!(format_utc(0), "1970-01-01 00:00:00 UTC");
        assert_eq!(format_utc(1_781_000_000), "2026-06-09 10:13:20 UTC");
    }
}
