//! Developer & Git Tool Pack (`git_status`, `git_diff`, `git_log`, `git_commit`,
//! `mac_run_command`).
//!
//! Every path is strictly resolved inside user-shared Mac Workspace folders via
//! `mac_tools::resolve_allowed_path`. `git_commit` is Medium-Risk firewall-gated
//! and `mac_run_command` is High-Risk firewall-gated.

use std::path::{Component, Path, PathBuf};
use std::process::Command;
use std::time::Duration;

use phonecore::json::JsonValue;

use crate::mac_tools::{fnv1a_hex, resolve_allowed_path, run_command_with_timeout};

const MAX_OUTPUT_BYTES: usize = 24 * 1024;
const MAX_COMMIT_MSG_CHARS: usize = 4000;
const MAX_CMD_CHARS: usize = 4000;

fn resolve_shared_dir(allowed_roots: &[PathBuf], raw_path: &str) -> Result<PathBuf, String> {
    let (_, dir) = resolve_allowed_path(allowed_roots, raw_path, true)?;
    if !dir.is_dir() {
        return Err("Target path must be a directory inside a shared Mac Workspace folder.".into());
    }
    Ok(dir)
}

fn validate_rel_git_file(raw: &str) -> Result<String, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err("File path cannot be empty.".into());
    }
    if trimmed.starts_with('-') {
        return Err("File path cannot start with '-'.".into());
    }
    let p = Path::new(trimmed);
    if p.is_absolute() {
        return Err("Git file path must be relative to the repository directory.".into());
    }
    for comp in p.components() {
        if matches!(comp, Component::ParentDir) {
            return Err("Path traversal ('..') is not allowed in git file path.".into());
        }
    }
    Ok(trimmed.to_string())
}

fn truncate_utf8_bytes(bytes: &[u8], max_bytes: usize) -> (String, bool) {
    if bytes.len() <= max_bytes {
        return (String::from_utf8_lossy(bytes).into_owned(), false);
    }
    (String::from_utf8_lossy(&bytes[..max_bytes]).into_owned(), true)
}

fn truncate_chars(text: &str, max_chars: usize) -> (String, bool) {
    let mut count = 0usize;
    for (idx, _) in text.char_indices() {
        if count == max_chars {
            return (text[..idx].to_string(), true);
        }
        count += 1;
    }
    (text.to_string(), false)
}

pub fn git_status(allowed_roots: &[PathBuf], args: &JsonValue) -> JsonValue {
    let raw_path = args.get("path").and_then(|v| v.as_str()).unwrap_or("");
    let dir = match resolve_shared_dir(allowed_roots, raw_path) {
        Ok(d) => d,
        Err(e) => return JsonValue::object(vec![("error", JsonValue::String(e))]),
    };

    let mut cmd = Command::new("/usr/bin/git");
    cmd.arg("-C").arg(&dir).args(["status", "--porcelain=v1", "-b"]);
    let out = match run_command_with_timeout(&mut cmd, None, Duration::from_secs(15)) {
        Ok(o) => o,
        Err(e) => return JsonValue::object(vec![("error", JsonValue::String(e))]),
    };
    if !out.status.success() {
        let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
        return JsonValue::object(vec![(
            "error",
            JsonValue::String(if err.is_empty() { "git status failed.".into() } else { err }),
        )]);
    }

    let text = String::from_utf8_lossy(&out.stdout);
    let mut lines = text.lines();
    let branch = lines
        .next()
        .map(|l| l.strip_prefix("## ").unwrap_or(l).to_string())
        .unwrap_or_default();
    let changes: Vec<JsonValue> = lines
        .filter(|l| !l.trim().is_empty())
        .take(200)
        .map(|l| JsonValue::String(l.to_string()))
        .collect();
    let clean = changes.is_empty();

    JsonValue::object(vec![
        ("ok", JsonValue::Bool(true)),
        ("path", JsonValue::String(dir.to_string_lossy().into_owned())),
        ("branch", JsonValue::String(branch)),
        ("clean", JsonValue::Bool(clean)),
        ("changes", JsonValue::Array(changes)),
    ])
}

pub fn git_diff(allowed_roots: &[PathBuf], args: &JsonValue) -> JsonValue {
    let raw_path = args.get("path").and_then(|v| v.as_str()).unwrap_or("");
    let dir = match resolve_shared_dir(allowed_roots, raw_path) {
        Ok(d) => d,
        Err(e) => return JsonValue::object(vec![("error", JsonValue::String(e))]),
    };
    let staged = args.get("staged").and_then(|v| v.as_bool()).unwrap_or(false);
    let max_chars = args
        .get("max_chars")
        .and_then(|v| v.as_u64())
        .unwrap_or(12000)
        .clamp(500, 32000) as usize;
    let file_filter = match args.get("file").and_then(|v| v.as_str()).map(str::trim) {
        Some(f) if !f.is_empty() => match validate_rel_git_file(f) {
            Ok(v) => Some(v),
            Err(e) => return JsonValue::object(vec![("error", JsonValue::String(e))]),
        },
        _ => None,
    };

    let mut cmd = Command::new("/usr/bin/git");
    cmd.arg("-C").arg(&dir).arg("diff");
    if staged {
        cmd.arg("--staged");
    }
    if let Some(ref f) = file_filter {
        cmd.arg("--").arg(f);
    }
    let out = match run_command_with_timeout(&mut cmd, None, Duration::from_secs(15)) {
        Ok(o) => o,
        Err(e) => return JsonValue::object(vec![("error", JsonValue::String(e))]),
    };
    if !out.status.success() {
        let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
        return JsonValue::object(vec![(
            "error",
            JsonValue::String(if err.is_empty() { "git diff failed.".into() } else { err }),
        )]);
    }

    let raw = String::from_utf8_lossy(&out.stdout);
    let (diff, truncated) = truncate_chars(&raw, max_chars);
    JsonValue::object(vec![
        ("ok", JsonValue::Bool(true)),
        ("path", JsonValue::String(dir.to_string_lossy().into_owned())),
        ("staged", JsonValue::Bool(staged)),
        ("diff", JsonValue::String(diff)),
        ("truncated", JsonValue::Bool(truncated)),
    ])
}

pub fn git_log(allowed_roots: &[PathBuf], args: &JsonValue) -> JsonValue {
    let raw_path = args.get("path").and_then(|v| v.as_str()).unwrap_or("");
    let dir = match resolve_shared_dir(allowed_roots, raw_path) {
        Ok(d) => d,
        Err(e) => return JsonValue::object(vec![("error", JsonValue::String(e))]),
    };
    let limit = args
        .get("limit")
        .and_then(|v| v.as_u64())
        .unwrap_or(10)
        .clamp(1, 30);

    let mut cmd = Command::new("/usr/bin/git");
    cmd.arg("-C")
        .arg(&dir)
        .arg("log")
        .arg("-n")
        .arg(limit.to_string())
        .arg("--pretty=format:%h%x1f%an%x1f%ad%x1f%s")
        .arg("--date=short");
    let out = match run_command_with_timeout(&mut cmd, None, Duration::from_secs(15)) {
        Ok(o) => o,
        Err(e) => return JsonValue::object(vec![("error", JsonValue::String(e))]),
    };
    if !out.status.success() {
        let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
        return JsonValue::object(vec![(
            "error",
            JsonValue::String(if err.is_empty() { "git log failed.".into() } else { err }),
        )]);
    }

    let commits: Vec<JsonValue> = String::from_utf8_lossy(&out.stdout)
        .lines()
        .filter(|l| !l.trim().is_empty())
        .map(|line| {
            let mut parts = line.split('\x1f');
            JsonValue::object(vec![
                ("hash", JsonValue::String(parts.next().unwrap_or("").into())),
                ("author", JsonValue::String(parts.next().unwrap_or("").into())),
                ("date", JsonValue::String(parts.next().unwrap_or("").into())),
                ("subject", JsonValue::String(parts.next().unwrap_or("").into())),
            ])
        })
        .collect();
    let count = commits.len();

    JsonValue::object(vec![
        ("ok", JsonValue::Bool(true)),
        ("path", JsonValue::String(dir.to_string_lossy().into_owned())),
        ("count", JsonValue::Number(count as f64)),
        ("commits", JsonValue::Array(commits)),
    ])
}

pub fn prepare_git_commit(
    allowed_roots: &[PathBuf],
    args: &JsonValue,
) -> Result<(PathBuf, String, Vec<String>, bool, String), String> {
    let raw_path = args.get("path").and_then(|v| v.as_str()).unwrap_or("");
    let dir = resolve_shared_dir(allowed_roots, raw_path)?;
    let message = args
        .get("message")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim();
    if message.is_empty() {
        return Err("Missing required argument 'message'.".into());
    }
    if message.chars().count() > MAX_COMMIT_MSG_CHARS {
        return Err(format!("Commit message exceeds {MAX_COMMIT_MSG_CHARS} characters."));
    }
    let stage_all = args.get("stage_all").and_then(|v| v.as_bool()).unwrap_or(false);
    let mut files = Vec::new();
    if let Some(arr) = args.get("files").and_then(|v| v.as_array()) {
        for item in arr {
            let raw_f = item
                .as_str()
                .ok_or_else(|| "'files' entries must be strings.".to_string())?;
            files.push(validate_rel_git_file(raw_f)?);
        }
    }
    let sig_payload = format!(
        "{}:{}:{}:{}",
        dir.to_string_lossy(),
        if stage_all { "all" } else { "sel" },
        files.join(","),
        message
    );
    let sig = format!("git_commit:{}", fnv1a_hex(sig_payload.as_bytes()));
    Ok((dir, message.to_string(), files, stage_all, sig))
}

pub fn exec_git_commit(dir: &Path, message: &str, files: &[String], stage_all: bool) -> JsonValue {
    if stage_all {
        let mut add = Command::new("/usr/bin/git");
        add.arg("-C").arg(dir).args(["add", "-A"]);
        let out = match run_command_with_timeout(&mut add, None, Duration::from_secs(15)) {
            Ok(o) => o,
            Err(e) => return JsonValue::object(vec![("error", JsonValue::String(e))]),
        };
        if !out.status.success() {
            let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
            return JsonValue::object(vec![("error", JsonValue::String(if err.is_empty() { "git add -A failed.".into() } else { err }))]);
        }
    } else if !files.is_empty() {
        let mut add = Command::new("/usr/bin/git");
        add.arg("-C").arg(dir).arg("add").arg("--").args(files);
        let out = match run_command_with_timeout(&mut add, None, Duration::from_secs(15)) {
            Ok(o) => o,
            Err(e) => return JsonValue::object(vec![("error", JsonValue::String(e))]),
        };
        if !out.status.success() {
            let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
            return JsonValue::object(vec![("error", JsonValue::String(if err.is_empty() { "git add failed.".into() } else { err }))]);
        }
    }

    let mut commit = Command::new("/usr/bin/git");
    commit.arg("-C").arg(dir).args(["commit", "-m", message]);
    let out = match run_command_with_timeout(&mut commit, None, Duration::from_secs(20)) {
        Ok(o) => o,
        Err(e) => return JsonValue::object(vec![("error", JsonValue::String(e))]),
    };
    let (stdout, _) = truncate_utf8_bytes(&out.stdout, MAX_OUTPUT_BYTES);
    let (stderr, _) = truncate_utf8_bytes(&out.stderr, MAX_OUTPUT_BYTES);
    if out.status.success() {
        JsonValue::object(vec![
            ("ok", JsonValue::Bool(true)),
            ("path", JsonValue::String(dir.to_string_lossy().into_owned())),
            ("stdout", JsonValue::String(stdout)),
        ])
    } else {
        JsonValue::object(vec![(
            "error",
            JsonValue::String(if !stderr.trim().is_empty() {
                stderr.trim().to_string()
            } else if !stdout.trim().is_empty() {
                stdout.trim().to_string()
            } else {
                "git commit failed.".into()
            }),
        )])
    }
}

pub fn prepare_mac_run_command(
    allowed_roots: &[PathBuf],
    args: &JsonValue,
) -> Result<(PathBuf, String, u64, String), String> {
    let raw_path = args.get("path").and_then(|v| v.as_str()).unwrap_or("");
    let dir = resolve_shared_dir(allowed_roots, raw_path)?;
    let command = args
        .get("command")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim();
    if command.is_empty() {
        return Err("Missing required argument 'command'.".into());
    }
    if command.chars().count() > MAX_CMD_CHARS {
        return Err(format!("Command exceeds {MAX_CMD_CHARS} characters."));
    }
    let timeout_s = args
        .get("timeout_s")
        .and_then(|v| v.as_u64())
        .unwrap_or(20)
        .clamp(1, 60);
    let sig_payload = format!("{}:{timeout_s}:{command}", dir.to_string_lossy());
    let sig = format!("mac_run_command:{}", fnv1a_hex(sig_payload.as_bytes()));
    Ok((dir, command.to_string(), timeout_s, sig))
}

pub fn exec_mac_run_command(dir: &Path, command: &str, timeout_s: u64) -> JsonValue {
    let mut cmd = Command::new("/bin/sh");
    cmd.current_dir(dir).arg("-lc").arg(command);
    let out = match run_command_with_timeout(&mut cmd, None, Duration::from_secs(timeout_s)) {
        Ok(o) => o,
        Err(e) => {
            return JsonValue::object(vec![
                ("ok", JsonValue::Bool(false)),
                ("error", JsonValue::String(e)),
                ("timed_out", JsonValue::Bool(true)),
            ]);
        }
    };
    let (stdout, stdout_trunc) = truncate_utf8_bytes(&out.stdout, MAX_OUTPUT_BYTES);
    let (stderr, stderr_trunc) = truncate_utf8_bytes(&out.stderr, MAX_OUTPUT_BYTES);
    let code = out.status.code().unwrap_or(-1);
    JsonValue::object(vec![
        ("ok", JsonValue::Bool(out.status.success())),
        ("exit_code", JsonValue::Number(code as f64)),
        ("path", JsonValue::String(dir.to_string_lossy().into_owned())),
        ("stdout", JsonValue::String(stdout)),
        ("stderr", JsonValue::String(stderr)),
        ("truncated", JsonValue::Bool(stdout_trunc || stderr_trunc)),
    ])
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    #[test]
    fn git_tools_and_run_command_respect_shared_roots() {
        let base = std::env::temp_dir().join(format!("vzrmcp_dev_test_{}", std::process::id()));
        let repo = base.join("repo");
        let outside = base.join("outside");
        let _ = fs::remove_dir_all(&base);
        fs::create_dir_all(&repo).unwrap();
        fs::create_dir_all(&outside).unwrap();

        let git_ok = |args: &[&str]| {
            let status = Command::new("/usr/bin/git")
                .arg("-C")
                .arg(&repo)
                .args(args)
                .status()
                .unwrap();
            assert!(status.success(), "git {args:?} failed");
        };
        git_ok(&["init"]);
        git_ok(&["config", "user.email", "test@example.com"]);
        git_ok(&["config", "user.name", "Test"]);
        fs::write(repo.join("a.txt"), "one\n").unwrap();
        git_ok(&["add", "a.txt"]);
        git_ok(&["commit", "-m", "initial"]);

        fs::write(repo.join("a.txt"), "one\ntwo\n").unwrap();
        let roots = vec![fs::canonicalize(&repo).unwrap()];

        let st = git_status(&roots, &JsonValue::object(vec![("path", JsonValue::String("repo".into()))]));
        assert_eq!(st.get("ok").and_then(|v| v.as_bool()), Some(true));
        assert_eq!(st.get("clean").and_then(|v| v.as_bool()), Some(false));

        let diff = git_diff(&roots, &JsonValue::object(vec![("path", JsonValue::String("repo".into()))]));
        assert!(diff.get("diff").and_then(|v| v.as_str()).unwrap().contains("+two"));

        let log = git_log(&roots, &JsonValue::object(vec![("path", JsonValue::String("repo".into()))]));
        assert_eq!(log.get("count").and_then(|v| v.as_u64()), Some(1));

        // Commit prepared + executed
        let commit_req = JsonValue::object(vec![
            ("path", JsonValue::String("repo".into())),
            ("message", JsonValue::String("second".into())),
            ("files", JsonValue::Array(vec![JsonValue::String("a.txt".into())])),
        ]);
        let (dir, msg, files, stage_all, sig) = prepare_git_commit(&roots, &commit_req).unwrap();
        assert!(sig.starts_with("git_commit:"));
        let res = exec_git_commit(&dir, &msg, &files, stage_all);
        assert_eq!(res.get("ok").and_then(|v| v.as_bool()), Some(true));

        let log2 = git_log(&roots, &JsonValue::object(vec![("path", JsonValue::String("repo".into()))]));
        assert_eq!(log2.get("count").and_then(|v| v.as_u64()), Some(2));

        // Outside root rejected for both git and shell commands
        let bad_cmd = JsonValue::object(vec![
            ("path", JsonValue::String(outside.to_string_lossy().into_owned())),
            ("command", JsonValue::String("ls".into())),
        ]);
        assert!(prepare_mac_run_command(&roots, &bad_cmd).is_err());

        // Traversal/flag injection in git file path rejected
        assert!(validate_rel_git_file("--force").is_err());
        assert!(validate_rel_git_file("../secret").is_err());

        let ok_cmd = exec_mac_run_command(&roots[0], "echo hi", 5);
        assert_eq!(ok_cmd.get("ok").and_then(|v| v.as_bool()), Some(true));
        assert!(ok_cmd.get("stdout").and_then(|v| v.as_str()).unwrap().contains("hi"));

        let _ = fs::remove_dir_all(&base);
    }
}
