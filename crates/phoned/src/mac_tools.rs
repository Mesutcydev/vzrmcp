//! Mac Workspace Tool Pack (`mac_list_files`, `mac_read_file`, `mac_search_files`,
//! `mac_write_file`, `mac_clipboard_read`, `mac_clipboard_write`, `mac_run_shortcut`,
//! `mac_notify`).
//!
//! File tools are strictly confined to user-allowlisted folders with canonical symlink
//! verification. Writes and Shortcut execution are gated by the Policy Firewall.

use std::fs;
use std::io::{Read, Write};
use std::path::{Component, Path, PathBuf};
use std::process::{Command, Output, Stdio};
use std::thread;
use std::time::{Duration, Instant};

use phonecore::json::JsonValue;

const MAX_READ_BYTES: usize = 64 * 1024;
const MAX_WRITE_BYTES: usize = 200 * 1024;
const MAX_SEARCH_FILE_BYTES: u64 = 512 * 1024;
const MAX_CLIPBOARD_READ_BYTES: usize = 16 * 1024;
const MAX_CLIPBOARD_WRITE_BYTES: usize = 32 * 1024;
const MAX_SHORTCUT_OUTPUT_BYTES: usize = 24 * 1024;

pub fn fnv1a_hex(bytes: &[u8]) -> String {
    let mut hash: u64 = 0xcbf29ce484222325;
    for b in bytes {
        hash ^= *b as u64;
        hash = hash.wrapping_mul(0x100000001b3);
    }
    format!("{hash:016x}")
}

/// Runs a subprocess with a wall-clock timeout and bounded pipe draining so
/// stalled tools or large outputs never hang or deadlock an HTTP worker thread.
pub fn run_command_with_timeout(
    cmd: &mut Command,
    stdin_bytes: Option<&[u8]>,
    timeout: Duration,
) -> Result<Output, String> {
    if stdin_bytes.is_some() {
        cmd.stdin(Stdio::piped());
    } else {
        cmd.stdin(Stdio::null());
    }
    cmd.stdout(Stdio::piped()).stderr(Stdio::piped());

    let mut child = cmd
        .spawn()
        .map_err(|e| format!("Failed to spawn process: {e}"))?;

    if let (Some(data), Some(mut stdin)) = (stdin_bytes, child.stdin.take()) {
        let payload = data.to_vec();
        thread::spawn(move || {
            let _ = stdin.write_all(&payload);
        });
    }

    let stdout_handle = child.stdout.take().map(|mut pipe| {
        thread::spawn(move || {
            let mut buf = Vec::new();
            let _ = pipe.read_to_end(&mut buf);
            buf
        })
    });
    let stderr_handle = child.stderr.take().map(|mut pipe| {
        thread::spawn(move || {
            let mut buf = Vec::new();
            let _ = pipe.read_to_end(&mut buf);
            buf
        })
    });

    let started = Instant::now();
    let status = loop {
        match child.try_wait() {
            Ok(Some(st)) => break st,
            Ok(None) => {
                if started.elapsed() >= timeout {
                    let _ = child.kill();
                    let _ = child.wait();
                    drop(stdout_handle);
                    drop(stderr_handle);
                    return Err(format!("Command timed out after {}s.", timeout.as_secs()));
                }
                thread::sleep(Duration::from_millis(20));
            }
            Err(e) => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(format!("Failed waiting for process: {e}"));
            }
        }
    };

    let stdout = stdout_handle
        .and_then(|h| h.join().ok())
        .unwrap_or_default();
    let stderr = stderr_handle
        .and_then(|h| h.join().ok())
        .unwrap_or_default();

    Ok(Output {
        status,
        stdout,
        stderr,
    })
}

fn canonical_roots(allowed_roots: &[PathBuf]) -> Vec<PathBuf> {
    allowed_roots
        .iter()
        .filter_map(|p| fs::canonicalize(p).ok())
        .filter(|p| p.is_dir())
        .collect()
}

/// Resolves a user/model path strictly inside one of the canonicalized `allowed_roots`.
/// Accepts either an absolute path under an allowed root or a relative path prefixed
/// by an allowed root's folder name (e.g. `Notes/todo.md`). Rejects `..` and symlink escapes.
pub fn resolve_allowed_path(
    allowed_roots: &[PathBuf],
    raw_path: &str,
    must_exist: bool,
) -> Result<(PathBuf, PathBuf), String> {
    if allowed_roots.is_empty() {
        return Err("No Mac folders shared yet. Add a folder in vzrmcp → Tools → Mac Workspace.".into());
    }
    let roots = canonical_roots(allowed_roots);
    if roots.is_empty() {
        return Err("Configured Mac Workspace folders are unavailable. Re-add them in vzrmcp → Tools.".into());
    }

    let trimmed = raw_path.trim();
    if trimmed.is_empty() {
        return Err("Path cannot be empty.".into());
    }

    let candidate_raw = Path::new(trimmed);
    for comp in candidate_raw.components() {
        if matches!(comp, Component::ParentDir) {
            return Err("Path traversal ('..') is not allowed.".into());
        }
    }

    let (root, candidate) = if candidate_raw.is_absolute() {
        // Canonicalize the deepest existing ancestor so macOS firmlinks/symlinks like
        // /var -> /private/var or /tmp -> /private/tmp match canonicalized roots even
        // when writing a brand-new file that doesn't exist yet.
        let mut anc = candidate_raw;
        let mut tail = Vec::new();
        while !anc.exists() {
            if let Some(name) = anc.file_name() {
                tail.push(name.to_os_string());
            } else {
                break;
            }
            let Some(parent) = anc.parent() else { break };
            anc = parent;
        }
        let normalized_abs = if let Ok(mut canon_anc) = fs::canonicalize(anc) {
            for part in tail.into_iter().rev() {
                canon_anc.push(part);
            }
            canon_anc
        } else {
            candidate_raw.to_path_buf()
        };

        let mut matched: Option<(PathBuf, PathBuf)> = None;
        for r in &roots {
            if candidate_raw.starts_with(r) {
                matched = Some((r.clone(), candidate_raw.to_path_buf()));
                break;
            }
            if normalized_abs.starts_with(r) {
                matched = Some((r.clone(), normalized_abs.clone()));
                break;
            }
        }
        matched.ok_or_else(|| "Path is outside shared Mac Workspace folders.".to_string())?
    } else {
        let mut comps = candidate_raw.components();
        let first = comps
            .next()
            .and_then(|c| c.as_os_str().to_str())
            .ok_or_else(|| "Invalid relative path.".to_string())?;
        let rest: PathBuf = comps.collect();
        let matched_root = roots
            .iter()
            .find(|r| r.file_name().and_then(|n| n.to_str()) == Some(first))
            .cloned()
            .ok_or_else(|| {
                format!("Unknown shared folder '{first}'. Call mac_list_files with no path to see shared folders.")
            })?;
        (matched_root.clone(), matched_root.join(rest))
    };

    if must_exist {
        let canon = fs::canonicalize(&candidate)
            .map_err(|e| format!("Cannot access path '{}': {e}", candidate.display()))?;
        if !canon.starts_with(&root) {
            return Err("Symlink escapes shared Mac Workspace folder.".into());
        }
        return Ok((root, canon));
    }

    // For writes where the target or parent directories may not exist yet:
    // canonicalize the deepest existing ancestor and verify containment.
    let mut ancestor = candidate.as_path();
    let mut tail_parts = Vec::new();
    while !ancestor.exists() {
        if let Some(name) = ancestor.file_name() {
            tail_parts.push(name.to_os_string());
        } else {
            return Err("Invalid write destination.".into());
        }
        ancestor = ancestor
            .parent()
            .ok_or_else(|| "Invalid write destination.".to_string())?;
    }
    let canon_ancestor = fs::canonicalize(ancestor)
        .map_err(|e| format!("Cannot access parent folder: {e}"))?;
    if !canon_ancestor.starts_with(&root) {
        return Err("Symlink escapes shared Mac Workspace folder.".into());
    }
    let mut resolved = canon_ancestor;
    for part in tail_parts.into_iter().rev() {
        resolved.push(part);
    }
    if !resolved.starts_with(&root) {
        return Err("Resolved path escapes shared Mac Workspace folder.".into());
    }
    // If target already exists as a symlink, ensure it doesn't point outside root.
    if let Ok(meta) = fs::symlink_metadata(&resolved) {
        if meta.file_type().is_symlink() {
            let target = fs::canonicalize(&resolved)
                .map_err(|_| "Refusing to write through broken symlink.".to_string())?;
            if !target.starts_with(&root) {
                return Err("Refusing to write through symlink outside shared folder.".into());
            }
            return Ok((root, target));
        }
    }
    Ok((root, resolved))
}

pub fn mac_list_files(allowed_roots: &[PathBuf], args: &JsonValue) -> JsonValue {
    if allowed_roots.is_empty() {
        return JsonValue::object(vec![(
            "error",
            JsonValue::String("No Mac folders shared yet. Add a folder in vzrmcp → Tools → Mac Workspace.".into()),
        )]);
    }
    let raw_path = args.get("path").and_then(|v| v.as_str()).unwrap_or("").trim();
    let max_depth = args
        .get("max_depth")
        .and_then(|v| v.as_u64())
        .unwrap_or(1)
        .clamp(1, 3) as usize;

    if raw_path.is_empty() {
        let roots = canonical_roots(allowed_roots);
        let entries: Vec<JsonValue> = roots
            .iter()
            .map(|r| {
                JsonValue::object(vec![
                    (
                        "name",
                        JsonValue::String(r.file_name().unwrap_or_default().to_string_lossy().into_owned()),
                    ),
                    ("path", JsonValue::String(r.to_string_lossy().into_owned())),
                    ("is_dir", JsonValue::Bool(true)),
                ])
            })
            .collect();
        return JsonValue::object(vec![
            ("ok", JsonValue::Bool(true)),
            ("entries", JsonValue::Array(entries)),
        ]);
    }

    let (root, target) = match resolve_allowed_path(allowed_roots, raw_path, true) {
        Ok(pair) => pair,
        Err(e) => return JsonValue::object(vec![("error", JsonValue::String(e))]),
    };
    if !target.is_dir() {
        return JsonValue::object(vec![("error", JsonValue::String("Target path is not a directory.".into()))]);
    }

    let mut entries = Vec::new();
    let mut truncated = false;
    collect_entries(&root, &target, max_depth, &mut entries, &mut truncated);
    JsonValue::object(vec![
        ("ok", JsonValue::Bool(true)),
        ("path", JsonValue::String(target.to_string_lossy().into_owned())),
        ("entries", JsonValue::Array(entries)),
        ("truncated", JsonValue::Bool(truncated)),
    ])
}

fn should_skip_dir_name(name: &str) -> bool {
    matches!(name, ".git" | "node_modules" | "target" | ".build" | "DerivedData")
}

fn collect_entries(
    root: &Path,
    dir: &Path,
    depth_left: usize,
    out: &mut Vec<JsonValue>,
    truncated: &mut bool,
) {
    if depth_left == 0 || *truncated {
        return;
    }
    let Ok(rd) = fs::read_dir(dir) else { return };
    let mut items: Vec<_> = rd.filter_map(|e| e.ok()).collect();
    items.sort_by_key(|e| e.file_name());

    for entry in items {
        if out.len() >= 200 {
            *truncated = true;
            return;
        }
        let name = entry.file_name().to_string_lossy().into_owned();
        if should_skip_dir_name(&name) {
            continue;
        }
        let path = entry.path();
        let Ok(canon) = fs::canonicalize(&path) else { continue };
        if !canon.starts_with(root) {
            continue;
        }
        let Ok(meta) = fs::metadata(&canon) else { continue };
        let is_dir = meta.is_dir();
        out.push(JsonValue::object(vec![
            ("name", JsonValue::String(name)),
            ("path", JsonValue::String(canon.to_string_lossy().into_owned())),
            ("is_dir", JsonValue::Bool(is_dir)),
            ("size_bytes", JsonValue::Number(if is_dir { 0.0 } else { meta.len() as f64 })),
        ]));
        if is_dir && depth_left > 1 {
            collect_entries(root, &canon, depth_left - 1, out, truncated);
        }
    }
}

pub fn mac_read_file(allowed_roots: &[PathBuf], args: &JsonValue) -> JsonValue {
    let raw_path = args.get("path").and_then(|v| v.as_str()).unwrap_or("");
    let (_, target) = match resolve_allowed_path(allowed_roots, raw_path, true) {
        Ok(pair) => pair,
        Err(e) => return JsonValue::object(vec![("error", JsonValue::String(e))]),
    };
    if !target.is_file() {
        return JsonValue::object(vec![("error", JsonValue::String("Target path is not a file.".into()))]);
    }
    let start_line = args
        .get("start_line")
        .and_then(|v| v.as_u64())
        .unwrap_or(1)
        .max(1) as usize;
    let max_lines = args
        .get("max_lines")
        .and_then(|v| v.as_u64())
        .unwrap_or(250)
        .clamp(1, 2000) as usize;

    let file = match fs::File::open(&target) {
        Ok(f) => f,
        Err(e) => return JsonValue::object(vec![("error", JsonValue::String(format!("Failed to open file: {e}")))]),
    };
    let mut buf = Vec::with_capacity(MAX_READ_BYTES.min(8192));
    if let Err(e) = file.take((MAX_READ_BYTES + 1) as u64).read_to_end(&mut buf) {
        return JsonValue::object(vec![("error", JsonValue::String(format!("Failed to read file: {e}")))]);
    }
    let byte_truncated = buf.len() > MAX_READ_BYTES;
    if byte_truncated {
        buf.truncate(MAX_READ_BYTES);
    }
    let text = match String::from_utf8(buf) {
        Ok(s) => s,
        Err(_) => return JsonValue::object(vec![("error", JsonValue::String("File is not valid UTF-8 text.".into()))]),
    };
    let all_lines: Vec<&str> = text.lines().collect();
    let from = (start_line - 1).min(all_lines.len());
    let to = (from + max_lines).min(all_lines.len());
    let slice = all_lines[from..to].join("\n");
    let line_truncated = to < all_lines.len();

    JsonValue::object(vec![
        ("ok", JsonValue::Bool(true)),
        ("path", JsonValue::String(target.to_string_lossy().into_owned())),
        ("start_line", JsonValue::Number(start_line as f64)),
        ("total_lines_read", JsonValue::Number(all_lines.len() as f64)),
        ("content", JsonValue::String(slice)),
        ("truncated", JsonValue::Bool(byte_truncated || line_truncated)),
    ])
}

pub fn mac_search_files(allowed_roots: &[PathBuf], args: &JsonValue) -> JsonValue {
    let query = args.get("query").and_then(|v| v.as_str()).unwrap_or("").trim();
    if query.is_empty() {
        return JsonValue::object(vec![("error", JsonValue::String("Missing required argument 'query'.".into()))]);
    }
    let needle = query.to_lowercase();
    let max_results = args
        .get("max_results")
        .and_then(|v| v.as_u64())
        .unwrap_or(30)
        .clamp(1, 50) as usize;
    let raw_path = args.get("path").and_then(|v| v.as_str()).unwrap_or("").trim();

    let search_roots: Vec<(PathBuf, PathBuf)> = if raw_path.is_empty() {
        if allowed_roots.is_empty() {
            return JsonValue::object(vec![(
                "error",
                JsonValue::String("No Mac folders shared yet. Add a folder in vzrmcp → Tools → Mac Workspace.".into()),
            )]);
        }
        canonical_roots(allowed_roots)
            .into_iter()
            .map(|r| (r.clone(), r))
            .collect()
    } else {
        match resolve_allowed_path(allowed_roots, raw_path, true) {
            Ok(pair) => vec![pair],
            Err(e) => return JsonValue::object(vec![("error", JsonValue::String(e))]),
        }
    };

    let mut matches = Vec::new();
    let mut visited_files = 0usize;
    for (root, start) in search_roots {
        search_recursive(&root, &start, &needle, max_results, &mut visited_files, &mut matches);
        if matches.len() >= max_results || visited_files >= 2000 {
            break;
        }
    }

    JsonValue::object(vec![
        ("ok", JsonValue::Bool(true)),
        ("query", JsonValue::String(query.into())),
        ("count", JsonValue::Number(matches.len() as f64)),
        ("matches", JsonValue::Array(matches)),
    ])
}

fn search_recursive(
    root: &Path,
    dir: &Path,
    needle: &str,
    max_results: usize,
    visited_files: &mut usize,
    matches: &mut Vec<JsonValue>,
) {
    if matches.len() >= max_results || *visited_files >= 2000 {
        return;
    }
    let Ok(rd) = fs::read_dir(dir) else { return };
    for entry in rd.filter_map(|e| e.ok()) {
        if matches.len() >= max_results || *visited_files >= 2000 {
            return;
        }
        let name = entry.file_name().to_string_lossy().into_owned();
        if should_skip_dir_name(&name) {
            continue;
        }
        let Ok(canon) = fs::canonicalize(entry.path()) else { continue };
        if !canon.starts_with(root) {
            continue;
        }
        let Ok(meta) = fs::metadata(&canon) else { continue };
        if meta.is_dir() {
            search_recursive(root, &canon, needle, max_results, visited_files, matches);
            continue;
        }
        if !meta.is_file() {
            continue;
        }
        *visited_files += 1;

        if name.to_lowercase().contains(needle) {
            matches.push(JsonValue::object(vec![
                ("path", JsonValue::String(canon.to_string_lossy().into_owned())),
                ("kind", JsonValue::String("filename".into())),
                ("line", JsonValue::Null),
                ("snippet", JsonValue::String(name.clone())),
            ]));
            if matches.len() >= max_results {
                return;
            }
        }
        if meta.len() > MAX_SEARCH_FILE_BYTES {
            continue;
        }
        let Ok(bytes) = fs::read(&canon) else { continue };
        if bytes.contains(&0) {
            continue;
        }
        let Ok(text) = std::str::from_utf8(&bytes) else { continue };
        for (idx, line) in text.lines().enumerate() {
            if line.to_lowercase().contains(needle) {
                let snippet: String = line.trim().chars().take(180).collect();
                matches.push(JsonValue::object(vec![
                    ("path", JsonValue::String(canon.to_string_lossy().into_owned())),
                    ("kind", JsonValue::String("content".into())),
                    ("line", JsonValue::Number((idx + 1) as f64)),
                    ("snippet", JsonValue::String(snippet)),
                ]));
                if matches.len() >= max_results {
                    return;
                }
                break; // One snippet per file keeps responses compact for small models.
            }
        }
    }
}

pub fn prepare_mac_write(allowed_roots: &[PathBuf], args: &JsonValue) -> Result<(PathBuf, String, String), String> {
    let raw_path = args.get("path").and_then(|v| v.as_str()).unwrap_or("");
    let content = args
        .get("content")
        .and_then(|v| v.as_str())
        .ok_or_else(|| "Missing required argument 'content'.".to_string())?;
    if content.len() > MAX_WRITE_BYTES {
        return Err(format!("Content exceeds {} KB limit.", MAX_WRITE_BYTES / 1024));
    }
    let (_, target) = resolve_allowed_path(allowed_roots, raw_path, false)?;
    let sig = format!(
        "mac_write_file:{}:{}:{}",
        target.to_string_lossy(),
        content.len(),
        fnv1a_hex(content.as_bytes())
    );
    Ok((target, content.to_string(), sig))
}

pub fn commit_mac_write(target: &Path, content: &str) -> JsonValue {
    if let Some(parent) = target.parent() {
        if let Err(e) = fs::create_dir_all(parent) {
            return JsonValue::object(vec![("error", JsonValue::String(format!("Failed to create parent directory: {e}")))]);
        }
    }
    match fs::write(target, content.as_bytes()) {
        Ok(()) => JsonValue::object(vec![
            ("ok", JsonValue::Bool(true)),
            ("path", JsonValue::String(target.to_string_lossy().into_owned())),
            ("written_bytes", JsonValue::Number(content.len() as f64)),
        ]),
        Err(e) => JsonValue::object(vec![("error", JsonValue::String(format!("Failed to write file: {e}")))]),
    }
}

pub fn prepare_mac_edit(
    allowed_roots: &[PathBuf],
    args: &JsonValue,
) -> Result<(PathBuf, String, usize, String), String> {
    let raw_path = args.get("path").and_then(|v| v.as_str()).unwrap_or("");
    let old_text = args
        .get("old_text")
        .and_then(|v| v.as_str())
        .ok_or_else(|| "Missing required argument 'old_text'.".to_string())?;
    let new_text = args
        .get("new_text")
        .and_then(|v| v.as_str())
        .ok_or_else(|| "Missing required argument 'new_text'.".to_string())?;
    let replace_all = args
        .get("replace_all")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    if old_text.is_empty() {
        return Err("'old_text' cannot be empty.".into());
    }

    let (_, target) = resolve_allowed_path(allowed_roots, raw_path, true)?;
    if !target.is_file() {
        return Err("Target path is not a file.".into());
    }
    let meta = fs::metadata(&target).map_err(|e| format!("Cannot stat file: {e}"))?;
    if meta.len() as usize > MAX_WRITE_BYTES {
        return Err(format!(
            "File exceeds {} KB edit limit.",
            MAX_WRITE_BYTES / 1024
        ));
    }
    let original = fs::read_to_string(&target)
        .map_err(|e| format!("Failed to read UTF-8 file for edit: {e}"))?;
    let match_count = original.matches(old_text).count();
    if match_count == 0 {
        return Err("old_text was not found in the file.".into());
    }
    if match_count > 1 && !replace_all {
        return Err(format!(
            "old_text matched {match_count} times; provide more context or set replace_all=true."
        ));
    }
    let updated = if replace_all {
        original.replace(old_text, new_text)
    } else {
        original.replacen(old_text, new_text, 1)
    };
    if updated.len() > MAX_WRITE_BYTES {
        return Err(format!(
            "Edited file would exceed {} KB limit.",
            MAX_WRITE_BYTES / 1024
        ));
    }
    let sig = format!(
        "mac_edit_file:{}:{}:{}:{}",
        target.to_string_lossy(),
        if replace_all { "all" } else { "one" },
        fnv1a_hex(old_text.as_bytes()),
        fnv1a_hex(new_text.as_bytes())
    );
    Ok((target, updated, if replace_all { match_count } else { 1 }, sig))
}

fn truncate_utf8_chars(text: &str, max_chars: usize) -> (String, bool) {
    let mut count = 0usize;
    for (idx, _) in text.char_indices() {
        if count == max_chars {
            return (text[..idx].to_string(), true);
        }
        count += 1;
    }
    (text.to_string(), false)
}

pub fn mac_read_document(allowed_roots: &[PathBuf], args: &JsonValue) -> JsonValue {
    let raw_path = args.get("path").and_then(|v| v.as_str()).unwrap_or("");
    let max_chars = args
        .get("max_chars")
        .and_then(|v| v.as_u64())
        .unwrap_or(16000)
        .clamp(500, 48000) as usize;
    let (_, target) = match resolve_allowed_path(allowed_roots, raw_path, true) {
        Ok(pair) => pair,
        Err(e) => return JsonValue::object(vec![("error", JsonValue::String(e))]),
    };
    if !target.is_file() {
        return JsonValue::object(vec![("error", JsonValue::String("Target path is not a file.".into()))]);
    }
    let ext = target
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("")
        .to_ascii_lowercase();

    let (format_name, raw_text) = match ext.as_str() {
        "docx" | "doc" | "rtf" | "rtfd" | "odt" | "html" | "htm" | "webarchive" | "wordml" => {
            let mut cmd = Command::new("/usr/bin/textutil");
            cmd.args(["-convert", "txt", "-stdout"]).arg(&target);
            match run_command_with_timeout(&mut cmd, None, Duration::from_secs(15)) {
                Ok(out) if out.status.success() => (
                    ext.clone(),
                    String::from_utf8_lossy(&out.stdout).into_owned(),
                ),
                Ok(out) => {
                    let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
                    return JsonValue::object(vec![(
                        "error",
                        JsonValue::String(if err.is_empty() {
                            format!("textutil failed to extract '{ext}' document.")
                        } else {
                            err
                        }),
                    )]);
                }
                Err(e) => return JsonValue::object(vec![("error", JsonValue::String(e))]),
            }
        }
        "pdf" => {
            let mut mdls = Command::new("/usr/bin/mdls");
            mdls.args(["-raw", "-name", "kMDItemTextContent"]).arg(&target);
            let extracted = run_command_with_timeout(&mut mdls, None, Duration::from_secs(10))
                .ok()
                .filter(|o| o.status.success())
                .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
                .filter(|s| !s.is_empty() && s != "(null)");
            if let Some(txt) = extracted {
                ("pdf".to_string(), txt)
            } else {
                let mut tu = Command::new("/usr/bin/textutil");
                tu.args(["-convert", "txt", "-stdout"]).arg(&target);
                let fallback = run_command_with_timeout(&mut tu, None, Duration::from_secs(15))
                    .ok()
                    .filter(|o| o.status.success())
                    .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
                    .filter(|s| !s.is_empty());
                if let Some(txt) = fallback {
                    ("pdf".to_string(), txt)
                } else {
                    return JsonValue::object(vec![(
                        "error",
                        JsonValue::String("No Spotlight text content indexed for this PDF yet.".into()),
                    )]);
                }
            }
        }
        _ => {
            let file = match fs::File::open(&target) {
                Ok(f) => f,
                Err(e) => return JsonValue::object(vec![("error", JsonValue::String(format!("Failed to open file: {e}")))]),
            };
            let mut buf = Vec::with_capacity(MAX_WRITE_BYTES.min(8192));
            if let Err(e) = file.take(MAX_WRITE_BYTES as u64).read_to_end(&mut buf) {
                return JsonValue::object(vec![("error", JsonValue::String(format!("Failed to read file: {e}")))]);
            }
            match String::from_utf8(buf) {
                Ok(s) => (if ext.is_empty() { "text".into() } else { ext }, s),
                Err(_) => return JsonValue::object(vec![("error", JsonValue::String("Unsupported binary document format.".into()))]),
            }
        }
    };

    let (content, truncated) = truncate_utf8_chars(&raw_text, max_chars);
    JsonValue::object(vec![
        ("ok", JsonValue::Bool(true)),
        ("path", JsonValue::String(target.to_string_lossy().into_owned())),
        ("format", JsonValue::String(format_name)),
        ("content", JsonValue::String(content)),
        ("truncated", JsonValue::Bool(truncated)),
    ])
}

pub fn mac_spotlight_search(allowed_roots: &[PathBuf], args: &JsonValue) -> JsonValue {
    let query = args.get("query").and_then(|v| v.as_str()).unwrap_or("").trim();
    if query.is_empty() {
        return JsonValue::object(vec![("error", JsonValue::String("Missing required argument 'query'.".into()))]);
    }
    let max_results = args
        .get("max_results")
        .and_then(|v| v.as_u64())
        .unwrap_or(25)
        .clamp(1, 50) as usize;
    let raw_path = args.get("path").and_then(|v| v.as_str()).unwrap_or("").trim();

    let search_roots: Vec<(PathBuf, PathBuf)> = if raw_path.is_empty() {
        if allowed_roots.is_empty() {
            return JsonValue::object(vec![(
                "error",
                JsonValue::String("No Mac folders shared yet. Add a folder in vzrmcp → Tools → Mac Workspace.".into()),
            )]);
        }
        canonical_roots(allowed_roots)
            .into_iter()
            .map(|r| (r.clone(), r))
            .collect()
    } else {
        match resolve_allowed_path(allowed_roots, raw_path, true) {
            Ok(pair) => vec![pair],
            Err(e) => return JsonValue::object(vec![("error", JsonValue::String(e))]),
        }
    };

    let mut results = Vec::new();
    let mut seen = std::collections::BTreeSet::new();
    for (root, start) in search_roots {
        if results.len() >= max_results {
            break;
        }
        let mut cmd = Command::new("/usr/bin/mdfind");
        cmd.arg("-onlyin").arg(&start).arg(query);
        let Ok(out) = run_command_with_timeout(&mut cmd, None, Duration::from_secs(10)) else {
            continue;
        };
        if !out.status.success() {
            continue;
        }
        for line in String::from_utf8_lossy(&out.stdout).lines() {
            if results.len() >= max_results {
                break;
            }
            let p = Path::new(line.trim());
            let Ok(canon) = fs::canonicalize(p) else { continue };
            if !canon.starts_with(&root) {
                continue;
            }
            if !seen.insert(canon.clone()) {
                continue;
            }
            let Ok(meta) = fs::metadata(&canon) else { continue };
            let is_dir = meta.is_dir();
            results.push(JsonValue::object(vec![
                (
                    "name",
                    JsonValue::String(canon.file_name().unwrap_or_default().to_string_lossy().into_owned()),
                ),
                ("path", JsonValue::String(canon.to_string_lossy().into_owned())),
                ("is_dir", JsonValue::Bool(is_dir)),
                ("size_bytes", JsonValue::Number(if is_dir { 0.0 } else { meta.len() as f64 })),
            ]));
        }
    }

    let count = results.len();
    JsonValue::object(vec![
        ("ok", JsonValue::Bool(true)),
        ("query", JsonValue::String(query.into())),
        ("count", JsonValue::Number(count as f64)),
        ("results", JsonValue::Array(results)),
    ])
}

pub fn mac_system_info() -> JsonValue {
    let run_str = |prog: &str, args: &[&str], timeout_s: u64| -> String {
        let mut cmd = Command::new(prog);
        cmd.args(args);
        run_command_with_timeout(&mut cmd, None, Duration::from_secs(timeout_s))
            .ok()
            .filter(|o| o.status.success())
            .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
            .unwrap_or_default()
    };

    let product = run_str("/usr/bin/sw_vers", &["-productName"], 5);
    let version = run_str("/usr/bin/sw_vers", &["-productVersion"], 5);
    let build = run_str("/usr/bin/sw_vers", &["-buildVersion"], 5);
    let battery = run_str("/usr/bin/pmset", &["-g", "batt"], 5);
    let disk = run_str("/bin/df", &["-h", "/"], 5);
    let uptime = run_str("/usr/bin/uptime", &[], 5);
    let frontmost = run_str(
        "/usr/bin/osascript",
        &[
            "-e",
            "tell application \"System Events\" to get name of first application process whose frontmost is true",
        ],
        5,
    );

    let disk_summary = disk.lines().nth(1).unwrap_or("").trim().to_string();
    let battery_summary = battery
        .lines()
        .nth(1)
        .or_else(|| battery.lines().next())
        .unwrap_or("")
        .trim()
        .to_string();

    JsonValue::object(vec![
        ("ok", JsonValue::Bool(true)),
        ("os_name", JsonValue::String(if product.is_empty() { "macOS".into() } else { product })),
        ("os_version", JsonValue::String(version)),
        ("os_build", JsonValue::String(build)),
        ("frontmost_app", JsonValue::String(frontmost)),
        ("battery", JsonValue::String(battery_summary)),
        ("disk_root", JsonValue::String(disk_summary)),
        ("uptime", JsonValue::String(uptime)),
    ])
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OpenTarget {
    Url(String),
    Path(PathBuf),
}

pub fn prepare_mac_open(
    allowed_roots: &[PathBuf],
    args: &JsonValue,
) -> Result<(OpenTarget, bool, String), String> {
    let raw = args
        .get("target")
        .or_else(|| args.get("url"))
        .or_else(|| args.get("path"))
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim();
    if raw.is_empty() {
        return Err("Missing required argument 'target' (shared path or http/https URL).".into());
    }
    if raw.chars().any(|c| c.is_control()) {
        return Err("Target contains invalid control characters.".into());
    }
    let reveal = args.get("reveal").and_then(|v| v.as_bool()).unwrap_or(false);

    let lower = raw.to_ascii_lowercase();
    if lower.starts_with("http://") || lower.starts_with("https://") {
        if reveal {
            return Err("'reveal' is only supported for shared Mac files.".into());
        }
        let parsed = crate::web_tools::parse_http_url(raw)?;
        let sig = format!("mac_open:url:{}", fnv1a_hex(parsed.canonical.as_bytes()));
        return Ok((OpenTarget::Url(parsed.canonical), false, sig));
    }
    if raw.contains("://") {
        return Err("Only http://, https:// URLs or shared Mac Workspace file paths are allowed.".into());
    }
    let (_, resolved) = resolve_allowed_path(allowed_roots, raw, true)?;
    let sig = format!(
        "mac_open:path:{}:{}",
        if reveal { "reveal" } else { "open" },
        fnv1a_hex(resolved.to_string_lossy().as_bytes())
    );
    Ok((OpenTarget::Path(resolved), reveal, sig))
}

pub fn exec_mac_open(target: &OpenTarget, reveal: bool) -> JsonValue {
    let mut cmd = Command::new("/usr/bin/open");
    match target {
        OpenTarget::Url(url) => {
            cmd.arg(url);
        }
        OpenTarget::Path(path) => {
            if reveal {
                cmd.arg("-R");
            }
            cmd.arg(path);
        }
    }
    match run_command_with_timeout(&mut cmd, None, Duration::from_secs(10)) {
        Ok(out) if out.status.success() => JsonValue::object(vec![
            ("ok", JsonValue::Bool(true)),
            (
                "target",
                JsonValue::String(match target {
                    OpenTarget::Url(u) => u.clone(),
                    OpenTarget::Path(p) => p.to_string_lossy().into_owned(),
                }),
            ),
            ("reveal", JsonValue::Bool(reveal)),
        ]),
        Ok(out) => {
            let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
            JsonValue::object(vec![(
                "error",
                JsonValue::String(if err.is_empty() { "Failed to open target.".into() } else { err }),
            )])
        }
        Err(e) => JsonValue::object(vec![("error", JsonValue::String(e))]),
    }
}

pub fn mac_clipboard_read() -> JsonValue {
    let output = match Command::new("/usr/bin/pbpaste")
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .output()
    {
        Ok(o) => o,
        Err(e) => return JsonValue::object(vec![("error", JsonValue::String(format!("pbpaste failed: {e}")))]),
    };
    if !output.status.success() {
        return JsonValue::object(vec![("error", JsonValue::String("Failed to read Mac clipboard.".into()))]);
    }
    let raw = String::from_utf8_lossy(&output.stdout);
    let len = raw.len();
    let truncated = len > MAX_CLIPBOARD_READ_BYTES;
    let text = if truncated {
        let mut end = MAX_CLIPBOARD_READ_BYTES;
        while !raw.is_char_boundary(end) {
            end -= 1;
        }
        raw[..end].to_string()
    } else {
        raw.into_owned()
    };
    let redacted = phonecore::redactor::redact_text(&text);
    JsonValue::object(vec![
        ("ok", JsonValue::Bool(true)),
        ("text", JsonValue::String(redacted.redacted_text)),
        ("length", JsonValue::Number(len as f64)),
        ("truncated", JsonValue::Bool(truncated)),
        (
            "redacted_kinds",
            JsonValue::Array(redacted.kinds.into_iter().map(JsonValue::String).collect()),
        ),
    ])
}

pub fn mac_clipboard_write(args: &JsonValue) -> JsonValue {
    let Some(text) = args.get("text").and_then(|v| v.as_str()) else {
        return JsonValue::object(vec![("error", JsonValue::String("Missing required argument 'text'.".into()))]);
    };
    if text.len() > MAX_CLIPBOARD_WRITE_BYTES {
        return JsonValue::object(vec![("error", JsonValue::String(format!("Clipboard text exceeds {} KB limit.", MAX_CLIPBOARD_WRITE_BYTES / 1024)))]);
    }
    let mut child = match Command::new("/usr/bin/pbcopy")
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
    {
        Ok(c) => c,
        Err(e) => return JsonValue::object(vec![("error", JsonValue::String(format!("pbcopy failed: {e}")))]),
    };
    if let Some(mut stdin) = child.stdin.take() {
        if let Err(e) = stdin.write_all(text.as_bytes()) {
            return JsonValue::object(vec![("error", JsonValue::String(format!("Failed writing to pbcopy: {e}")))]);
        }
    }
    match child.wait() {
        Ok(status) if status.success() => JsonValue::object(vec![
            ("ok", JsonValue::Bool(true)),
            ("written_bytes", JsonValue::Number(text.len() as f64)),
        ]),
        Ok(status) => JsonValue::object(vec![("error", JsonValue::String(format!("pbcopy exited {}", status.code().unwrap_or(-1))))]),
        Err(e) => JsonValue::object(vec![("error", JsonValue::String(format!("pbcopy wait failed: {e}")))]),
    }
}

pub fn mac_shortcuts_list() -> JsonValue {
    let output = match Command::new("/usr/bin/shortcuts")
        .arg("list")
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .output()
    {
        Ok(o) => o,
        Err(e) => return JsonValue::object(vec![("error", JsonValue::String(format!("shortcuts CLI failed: {e}")))]),
    };
    if !output.status.success() {
        let err = String::from_utf8_lossy(&output.stderr).trim().to_string();
        return JsonValue::object(vec![("error", JsonValue::String(if err.is_empty() { "shortcuts list failed.".into() } else { err }))]);
    }
    let names: Vec<JsonValue> = String::from_utf8_lossy(&output.stdout)
        .lines()
        .map(|l| l.trim())
        .filter(|l| !l.is_empty())
        .map(|l| JsonValue::String(l.to_string()))
        .collect();
    JsonValue::object(vec![
        ("ok", JsonValue::Bool(true)),
        ("count", JsonValue::Number(names.len() as f64)),
        ("shortcuts", JsonValue::Array(names)),
    ])
}

pub fn mac_shortcut_run_exec(name: &str, input: Option<&str>) -> JsonValue {
    let mut cmd = Command::new("/usr/bin/shortcuts");
    cmd.arg("run").arg(name);
    let output = match run_command_with_timeout(
        &mut cmd,
        input.map(|s| s.as_bytes()),
        Duration::from_secs(30),
    ) {
        Ok(o) => o,
        Err(e) => return JsonValue::object(vec![("error", JsonValue::String(format!("shortcuts run failed: {e}")))]),
    };
    let raw_out = String::from_utf8_lossy(&output.stdout);
    let truncated = raw_out.len() > MAX_SHORTCUT_OUTPUT_BYTES;
    let out_text = if truncated {
        let mut end = MAX_SHORTCUT_OUTPUT_BYTES;
        while !raw_out.is_char_boundary(end) {
            end -= 1;
        }
        raw_out[..end].to_string()
    } else {
        raw_out.into_owned()
    };
    if output.status.success() {
        JsonValue::object(vec![
            ("ok", JsonValue::Bool(true)),
            ("shortcut", JsonValue::String(name.into())),
            ("output", JsonValue::String(out_text)),
            ("truncated", JsonValue::Bool(truncated)),
        ])
    } else {
        let err = String::from_utf8_lossy(&output.stderr).trim().to_string();
        JsonValue::object(vec![(
            "error",
            JsonValue::String(if err.is_empty() {
                format!("Shortcut '{name}' failed (exit {}).", output.status.code().unwrap_or(-1))
            } else {
                err
            }),
        )])
    }
}

pub fn mac_notify(args: &JsonValue) -> JsonValue {
    let title = args.get("title").and_then(|v| v.as_str()).unwrap_or("vzrmcp");
    let message = args.get("message").and_then(|v| v.as_str()).unwrap_or("").trim();
    let subtitle = args.get("subtitle").and_then(|v| v.as_str()).unwrap_or("");
    if message.is_empty() {
        return JsonValue::object(vec![("error", JsonValue::String("Missing required argument 'message'.".into()))]);
    }
    let output = match Command::new("/usr/bin/osascript")
        .arg("-e")
        .arg("on run argv")
        .arg("-e")
        .arg("display notification (item 2 of argv) with title (item 1 of argv) subtitle (item 3 of argv)")
        .arg("-e")
        .arg("end run")
        .arg("--")
        .arg(title)
        .arg(message)
        .arg(subtitle)
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .output()
    {
        Ok(o) => o,
        Err(e) => return JsonValue::object(vec![("error", JsonValue::String(format!("osascript failed: {e}")))]),
    };
    if output.status.success() {
        JsonValue::object(vec![
            ("ok", JsonValue::Bool(true)),
            ("title", JsonValue::String(title.into())),
            ("message", JsonValue::String(message.into())),
        ])
    } else {
        let err = String::from_utf8_lossy(&output.stderr).trim().to_string();
        JsonValue::object(vec![("error", JsonValue::String(if err.is_empty() { "Notification failed.".into() } else { err }))])
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn allowed_path_blocks_traversal_and_symlink_escape() {
        let base = std::env::temp_dir().join(format!("vzrmcp_mac_tools_test_{}", std::process::id()));
        let allowed = base.join("shared");
        let outside = base.join("secret");
        let _ = fs::remove_dir_all(&base);
        fs::create_dir_all(&allowed).unwrap();
        fs::create_dir_all(&outside).unwrap();
        fs::write(allowed.join("note.txt"), "hello local mcp").unwrap();
        fs::write(outside.join("secret.txt"), "top secret").unwrap();

        #[cfg(unix)]
        std::os::unix::fs::symlink(outside.join("secret.txt"), allowed.join("escape.txt")).unwrap();

        let roots = vec![fs::canonicalize(&allowed).unwrap()];
        assert!(resolve_allowed_path(&roots, "shared/note.txt", true).is_ok());
        assert!(resolve_allowed_path(&roots, "shared/../secret/secret.txt", true).is_err());
        assert!(resolve_allowed_path(&roots, &outside.join("secret.txt").to_string_lossy(), true).is_err());
        #[cfg(unix)]
        assert!(resolve_allowed_path(&roots, "shared/escape.txt", true).is_err());

        let list = mac_list_files(&roots, &JsonValue::object(vec![]));
        assert_eq!(list.get("ok").and_then(|v| v.as_bool()), Some(true));

        let read = mac_read_file(
            &roots,
            &JsonValue::object(vec![("path", JsonValue::String("shared/note.txt".into()))]),
        );
        assert_eq!(read.get("content").and_then(|v| v.as_str()), Some("hello local mcp"));

        let search = mac_search_files(
            &roots,
            &JsonValue::object(vec![("query", JsonValue::String("local mcp".into()))]),
        );
        assert_eq!(search.get("count").and_then(|v| v.as_u64()), Some(1));

        // Edit file prepares exact replacement and rejects ambiguous/missing text.
        let edit_req = JsonValue::object(vec![
            ("path", JsonValue::String("shared/note.txt".into())),
            ("old_text", JsonValue::String("local mcp".into())),
            ("new_text", JsonValue::String("vzrmcp hub".into())),
        ]);
        let (target, updated, count, sig) = prepare_mac_edit(&roots, &edit_req).unwrap();
        assert_eq!(count, 1);
        assert_eq!(updated, "hello vzrmcp hub");
        assert!(sig.starts_with("mac_edit_file:"));
        assert_eq!(commit_mac_write(&target, &updated).get("ok").and_then(|v| v.as_bool()), Some(true));
        assert_eq!(fs::read_to_string(&target).unwrap(), "hello vzrmcp hub");

        // mac_open rejects disallowed schemes and outside paths.
        assert!(prepare_mac_open(&roots, &JsonValue::object(vec![("target", JsonValue::String("file:///etc/passwd".into()))])).is_err());
        assert!(prepare_mac_open(&roots, &JsonValue::object(vec![("target", JsonValue::String("javascript:alert(1)".into()))])).is_err());
        assert!(prepare_mac_open(&roots, &JsonValue::object(vec![("target", JsonValue::String("https://example.com".into()))])).is_ok());
        assert!(prepare_mac_open(&roots, &JsonValue::object(vec![("target", JsonValue::String("shared/note.txt".into()))])).is_ok());

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn timeout_helper_kills_stalled_command() {
        let mut cmd = Command::new("/bin/sleep");
        cmd.arg("5");
        let res = run_command_with_timeout(&mut cmd, None, Duration::from_millis(120));
        assert!(res.is_err());
        assert!(res.unwrap_err().contains("timed out"));
    }
}
