//! Status backup/pull per repo, disimpan ke state.json agar tahan restart.

use std::collections::BTreeMap;
use std::fs;
use std::io;
use std::path::Path;

use serde_json::{json, Value};

#[derive(Default, Clone, Debug, PartialEq)]
pub struct BackupStatus {
    pub at: u64,
    pub severity: String,
    pub title: String,
    pub message: String,
    pub failures: u64,
    pub size_bytes: u64,
    pub duration_seconds: u64,
    pub backup_host: String,
}

#[derive(Default, Clone, Debug, PartialEq)]
pub struct PullStatus {
    pub running: bool,
    pub pending: bool,
    pub started_at: u64,
    pub finished_at: u64,
    pub duration_secs: f64,
    pub exit_code: Option<i32>,
    pub ok: Option<bool>,
}

#[derive(Default, Clone, Debug, PartialEq)]
pub struct RepoStatus {
    pub backup: Option<BackupStatus>,
    pub pull: PullStatus,
}

fn trunc(s: &str, n: usize) -> String {
    s.chars().take(n).collect()
}

/// Ringkas payload event "run" dari send-notification.sh.
pub fn backup_from_event(v: &Value, now: u64) -> BackupStatus {
    let m = &v["metadata"];
    BackupStatus {
        at: now,
        severity: trunc(v["severity"].as_str().unwrap_or(""), 20),
        title: trunc(v["title"].as_str().unwrap_or(""), 200),
        message: trunc(v["message"].as_str().unwrap_or(""), 1000),
        failures: m["failures"].as_u64().unwrap_or(0),
        size_bytes: m["size_bytes"].as_u64().unwrap_or(0),
        duration_seconds: m["duration_seconds"].as_u64().unwrap_or(0),
        backup_host: trunc(m["backup_host"].as_str().unwrap_or(""), 200),
    }
}

/// JSON status satu repo. Tidak pernah memuat token.
pub fn status_json(name: &str, s: &RepoStatus) -> Value {
    let backup = s.backup.as_ref().map_or(Value::Null, |b| {
        json!({
            "at": b.at, "severity": b.severity, "title": b.title, "message": b.message,
            "failures": b.failures, "size_bytes": b.size_bytes,
            "duration_seconds": b.duration_seconds, "backup_host": b.backup_host,
        })
    });
    let p = &s.pull;
    json!({
        "name": name,
        "backup": backup,
        "pull": {
            "running": p.running, "pending": p.pending,
            "started_at": p.started_at, "finished_at": p.finished_at,
            "duration_secs": p.duration_secs, "exit_code": p.exit_code, "ok": p.ok,
        },
    })
}

fn from_json(v: &Value) -> RepoStatus {
    let backup = v["backup"].as_object().map(|_| {
        let b = &v["backup"];
        BackupStatus {
            at: b["at"].as_u64().unwrap_or(0),
            severity: b["severity"].as_str().unwrap_or("").to_string(),
            title: b["title"].as_str().unwrap_or("").to_string(),
            message: b["message"].as_str().unwrap_or("").to_string(),
            failures: b["failures"].as_u64().unwrap_or(0),
            size_bytes: b["size_bytes"].as_u64().unwrap_or(0),
            duration_seconds: b["duration_seconds"].as_u64().unwrap_or(0),
            backup_host: b["backup_host"].as_str().unwrap_or("").to_string(),
        }
    });
    let p = &v["pull"];
    RepoStatus {
        backup,
        // running/pending tidak bermakna setelah restart
        pull: PullStatus {
            running: false,
            pending: false,
            started_at: p["started_at"].as_u64().unwrap_or(0),
            finished_at: p["finished_at"].as_u64().unwrap_or(0),
            duration_secs: p["duration_secs"].as_f64().unwrap_or(0.0),
            exit_code: p["exit_code"].as_i64().map(|c| c as i32),
            ok: p["ok"].as_bool(),
        },
    }
}

/// Tulis atomik: file sementara lalu rename.
pub fn save(path: &Path, all: &BTreeMap<String, RepoStatus>) -> io::Result<()> {
    let obj: serde_json::Map<String, Value> = all
        .iter()
        .map(|(k, v)| (k.clone(), status_json(k, v)))
        .collect();
    let tmp = path.with_extension("json.tmp");
    fs::write(&tmp, Value::Object(obj).to_string())?;
    fs::rename(&tmp, path)
}

/// State korup atau tidak ada dianggap kosong.
pub fn load(path: &Path) -> BTreeMap<String, RepoStatus> {
    let Ok(text) = fs::read_to_string(path) else {
        return BTreeMap::new();
    };
    match serde_json::from_str::<Value>(&text) {
        Ok(Value::Object(m)) => m.iter().map(|(k, v)| (k.clone(), from_json(v))).collect(),
        _ => {
            eprintln!(
                "peringatan: {} tidak bisa dibaca, status dimulai kosong",
                path.display()
            );
            BTreeMap::new()
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tmp(name: &str) -> std::path::PathBuf {
        let d = std::env::temp_dir().join(format!("puller-test-{}-{name}", std::process::id()));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(&d).unwrap();
        d.join("state.json")
    }

    fn sample() -> RepoStatus {
        RepoStatus {
            backup: Some(BackupStatus {
                at: 100,
                severity: "info".into(),
                title: "Backup run berhasil".into(),
                message: "m".into(),
                failures: 2,
                size_bytes: 5,
                duration_seconds: 7,
                backup_host: "h".into(),
            }),
            pull: PullStatus {
                running: true,
                pending: true,
                started_at: 1,
                finished_at: 2,
                duration_secs: 1.5,
                exit_code: Some(0),
                ok: Some(true),
            },
        }
    }

    #[test]
    fn backup_from_event_maps_fields() {
        let v: Value = serde_json::from_str(
            r#"{"severity":"critical","title":"T","message":"M","metadata":{"target":"run","failures":3,"size_bytes":10,"duration_seconds":9,"backup_host":"srv"}}"#,
        )
        .unwrap();
        let b = backup_from_event(&v, 42);
        assert_eq!(b.at, 42);
        assert_eq!(b.severity, "critical");
        assert_eq!((b.failures, b.size_bytes, b.duration_seconds), (3, 10, 9));
        assert_eq!(b.backup_host, "srv");
    }

    #[test]
    fn backup_from_event_truncates_and_tolerates_missing() {
        let long = "x".repeat(5000);
        let v = json!({"title": long, "message": long, "metadata": {"failures": "abc"}});
        let b = backup_from_event(&v, 1);
        assert_eq!(b.title.len(), 200);
        assert_eq!(b.message.len(), 1000);
        assert_eq!(b.failures, 0);
        assert_eq!(backup_from_event(&Value::Null, 1).severity, "");
    }

    #[test]
    fn save_load_roundtrip() {
        let p = tmp("roundtrip");
        let mut m = BTreeMap::new();
        m.insert("web1".to_string(), sample());
        save(&p, &m).unwrap();
        let l = load(&p);
        let mut want = sample();
        want.pull.running = false;
        want.pull.pending = false;
        assert_eq!(l["web1"], want);
    }

    #[test]
    fn load_corrupt_or_missing_returns_empty() {
        let p = tmp("corrupt");
        fs::write(&p, r#"{"web1":"#).unwrap();
        assert!(load(&p).is_empty());
        assert!(load(&p.with_file_name("nope.json")).is_empty());
    }

    #[test]
    fn status_json_has_no_token_keys() {
        let s = status_json("web1", &sample()).to_string();
        assert!(!s.contains("token"));
        assert!(s.contains("\"name\":\"web1\""));
    }
}
