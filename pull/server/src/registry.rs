//! Daftar repo (repos.json): satu entri = satu repo dengan token webhook sendiri.

use serde_json::Value;

pub struct Repo {
    pub name: String,
    pub token: String,
}

/// Nama repo: 1-32 karakter dari [A-Za-z0-9_-] (dipakai di URL dan nama file).
pub fn valid_name(s: &str) -> bool {
    (1..=32).contains(&s.len())
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

pub fn parse_repos(json: &str) -> Result<Vec<Repo>, String> {
    let v: Value =
        serde_json::from_str(json).map_err(|e| format!("repos.json tidak valid: {e}"))?;
    let arr = v
        .as_array()
        .ok_or("repos.json harus berupa array [{\"name\":...,\"token\":...}]")?;
    if arr.is_empty() {
        return Err("repos.json kosong: minimal satu repo".into());
    }
    let mut repos: Vec<Repo> = Vec::new();
    for (i, e) in arr.iter().enumerate() {
        let name = e["name"].as_str().unwrap_or("");
        if !valid_name(name) {
            return Err(format!(
                "entri #{i}: nama {name:?} tidak valid (1-32 karakter A-Z a-z 0-9 _ -)"
            ));
        }
        let token = e["token"].as_str().unwrap_or("");
        if token.is_empty() {
            return Err(format!("repo {name}: token wajib diisi"));
        }
        if repos.iter().any(|r| r.name == name) {
            return Err(format!("repo {name}: nama duplikat"));
        }
        repos.push(Repo {
            name: name.to_string(),
            token: token.to_string(),
        });
    }
    Ok(repos)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_valid_list() {
        let r =
            parse_repos(r#"[{"name":"web1","token":"a"},{"name":"db_2","token":"b"}]"#).unwrap();
        assert_eq!(r.len(), 2);
        assert_eq!(r[0].name, "web1");
        assert_eq!(r[1].token, "b");
    }

    #[test]
    fn rejects_duplicate_name() {
        assert!(parse_repos(r#"[{"name":"a","token":"x"},{"name":"a","token":"y"}]"#).is_err());
    }

    #[test]
    fn rejects_bad_names() {
        for n in ["", "../x", "a b", &"a".repeat(33)] {
            assert!(!valid_name(n), "{n}");
            let j = format!(r#"[{{"name":"{n}","token":"x"}}]"#);
            assert!(parse_repos(&j).is_err(), "{n}");
        }
        assert!(valid_name("Web-1_ok"));
    }

    #[test]
    fn rejects_empty_token() {
        assert!(parse_repos(r#"[{"name":"a","token":""}]"#).is_err());
        assert!(parse_repos(r#"[{"name":"a"}]"#).is_err());
    }

    #[test]
    fn rejects_empty_list() {
        assert!(parse_repos("[]").is_err());
    }

    #[test]
    fn rejects_invalid_json() {
        assert!(parse_repos("{").is_err());
        assert!(parse_repos(r#"{"name":"a"}"#).is_err());
    }
}
