//! Mac Media & Screen Tool Pack (`mac_screen_read`, `mac_media_control`).
//!
//! `mac_screen_read` captures the main display with `/usr/sbin/screencapture`,
//! runs OCR via the bundled `continuity-adapter ocr-file`, applies local PII
//! redaction via `phonecore::redactor::redact_text`, and deletes the temp PNG
//! immediately via an RAII guard. `mac_media_control` checks/controls Music or
//! Spotify (only if already running for `status`) and system output volume.

use std::fs;
use std::path::PathBuf;
use std::process::Command;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use phonecore::json::{self, JsonValue};
use phonecore::redactor;

use crate::mac_tools::run_command_with_timeout;
use crate::transports::find_continuity_adapter;

static SCREEN_TMP_SEQ: AtomicU64 = AtomicU64::new(1);

struct TempFileGuard(PathBuf);
impl Drop for TempFileGuard {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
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

fn run_osascript(script: &str, timeout_s: u64) -> Result<String, String> {
    let mut cmd = Command::new("/usr/bin/osascript");
    cmd.arg("-e").arg(script);
    let out = run_command_with_timeout(&mut cmd, None, Duration::from_secs(timeout_s))?;
    if !out.status.success() {
        let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
        return Err(if err.is_empty() {
            format!("osascript failed (exit {}).", out.status.code().unwrap_or(-1))
        } else {
            err
        });
    }
    Ok(String::from_utf8_lossy(&out.stdout).trim().to_string())
}

pub fn mac_screen_read(args: &JsonValue) -> JsonValue {
    let max_chars = args
        .get("max_chars")
        .and_then(|v| v.as_u64())
        .unwrap_or(8000)
        .clamp(500, 24000) as usize;

    let Some(adapter) = find_continuity_adapter() else {
        return JsonValue::object(vec![(
            "error",
            JsonValue::String("continuity-adapter helper not found for Vision OCR.".into()),
        )]);
    };

    let seq = SCREEN_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp_png = std::env::temp_dir().join(format!("vzrmcp_screen_{}_{seq}.png", std::process::id()));
    let _guard = TempFileGuard(tmp_png.clone());

    let mut cap = Command::new("/usr/sbin/screencapture");
    cap.args(["-x", "-t", "png"]).arg(&tmp_png);
    match run_command_with_timeout(&mut cap, None, Duration::from_secs(10)) {
        Ok(out) if out.status.success() && tmp_png.exists() => {}
        Ok(out) => {
            let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
            return JsonValue::object(vec![(
                "error",
                JsonValue::String(if err.is_empty() {
                    "Screen capture failed. Check Screen Recording permission for vzrmcp.".into()
                } else {
                    err
                }),
            )]);
        }
        Err(e) => return JsonValue::object(vec![("error", JsonValue::String(e))]),
    }

    let mut ocr = Command::new(adapter);
    ocr.arg("ocr-file").arg(&tmp_png);
    let ocr_out = match run_command_with_timeout(&mut ocr, None, Duration::from_secs(15)) {
        Ok(o) => o,
        Err(e) => return JsonValue::object(vec![("error", JsonValue::String(e))]),
    };
    if !ocr_out.status.success() {
        let err = String::from_utf8_lossy(&ocr_out.stderr).trim().to_string();
        return JsonValue::object(vec![(
            "error",
            JsonValue::String(if err.is_empty() { "OCR failed.".into() } else { err }),
        )]);
    }

    let parsed = match json::parse(&String::from_utf8_lossy(&ocr_out.stdout)) {
        Ok(v) => v,
        Err(e) => return JsonValue::object(vec![("error", JsonValue::String(format!("Failed to parse OCR output: {e}")))]),
    };
    if let Some(err) = parsed.get("error").and_then(|v| v.as_str()) {
        return JsonValue::object(vec![("error", JsonValue::String(err.into()))]);
    }

    let mut lines = Vec::new();
    if let Some(elements) = parsed.get("elements").and_then(|v| v.as_array()) {
        for el in elements {
            let label = el.get("label").and_then(|v| v.as_str()).unwrap_or("").trim();
            if !label.is_empty() {
                lines.push(label.to_string());
            }
        }
    }
    let element_count = lines.len();
    let assembled = lines.join("\n");
    let redacted = redactor::redact_text(&assembled);
    let (text, truncated) = truncate_chars(&redacted.redacted_text, max_chars);

    let frontmost = run_osascript(
        "tell application \"System Events\" to get name of first application process whose frontmost is true",
        5,
    )
    .unwrap_or_default();

    JsonValue::object(vec![
        ("ok", JsonValue::Bool(true)),
        ("frontmost_app", JsonValue::String(frontmost)),
        ("element_count", JsonValue::Number(element_count as f64)),
        ("text", JsonValue::String(text)),
        (
            "redacted_kinds",
            JsonValue::Array(redacted.kinds.into_iter().map(JsonValue::String).collect()),
        ),
        ("truncated", JsonValue::Bool(truncated)),
    ])
}

pub fn validate_media_action(args: &JsonValue) -> Result<(String, Option<u8>), String> {
    let action = args
        .get("action")
        .and_then(|v| v.as_str())
        .unwrap_or("status")
        .trim()
        .to_ascii_lowercase();
    match action.as_str() {
        "status" | "play_pause" | "next" | "previous" | "volume_get" => Ok((action, None)),
        "volume_set" => {
            let raw = args
                .get("volume")
                .and_then(|v| v.as_u64())
                .ok_or_else(|| "Missing required integer 'volume' (0-100) for volume_set.".to_string())?;
            if raw > 100 {
                return Err("'volume' must be between 0 and 100.".into());
            }
            Ok((action, Some(raw as u8)))
        }
        other => Err(format!(
            "Unknown media action '{other}'. Use status, play_pause, next, previous, volume_get, or volume_set."
        )),
    }
}

pub fn mac_media_control(args: &JsonValue) -> JsonValue {
    let (action, volume) = match validate_media_action(args) {
        Ok(v) => v,
        Err(e) => return JsonValue::object(vec![("error", JsonValue::String(e))]),
    };

    match action.as_str() {
        "volume_get" => match run_osascript("output volume of (get volume settings)", 8) {
            Ok(v) => JsonValue::object(vec![
                ("ok", JsonValue::Bool(true)),
                ("action", JsonValue::String(action)),
                ("volume", JsonValue::Number(v.parse::<f64>().unwrap_or(0.0))),
            ]),
            Err(e) => JsonValue::object(vec![("error", JsonValue::String(e))]),
        },
        "volume_set" => {
            let level = volume.unwrap_or(50);
            let script = format!("set volume output volume {level}");
            match run_osascript(&script, 8) {
                Ok(_) => JsonValue::object(vec![
                    ("ok", JsonValue::Bool(true)),
                    ("action", JsonValue::String(action)),
                    ("volume", JsonValue::Number(level as f64)),
                ]),
                Err(e) => JsonValue::object(vec![("error", JsonValue::String(e))]),
            }
        }
        "status" => {
            let script = r#"
set out to ""
if application "Spotify" is running then
  tell application "Spotify"
    set st to player state as string
    if st is "playing" or st is "paused" then
      set out to "Spotify|" & st & "|" & (name of current track) & "|" & (artist of current track)
    else
      set out to "Spotify|" & st & "||"
    end if
  end tell
else if application "Music" is running then
  tell application "Music"
    set st to player state as string
    if st is "playing" or st is "paused" then
      set out to "Music|" & st & "|" & (name of current track) & "|" & (artist of current track)
    else
      set out to "Music|" & st & "||"
    end if
  end tell
else
  set out to "none|stopped||"
end if
set vol to output volume of (get volume settings)
return out & "|" & (vol as string)
"#;
            match run_osascript(script, 8) {
                Ok(line) => {
                    let parts: Vec<&str> = line.split('|').collect();
                    JsonValue::object(vec![
                        ("ok", JsonValue::Bool(true)),
                        ("player", JsonValue::String(parts.first().copied().unwrap_or("none").into())),
                        ("state", JsonValue::String(parts.get(1).copied().unwrap_or("stopped").into())),
                        ("track", JsonValue::String(parts.get(2).copied().unwrap_or("").into())),
                        ("artist", JsonValue::String(parts.get(3).copied().unwrap_or("").into())),
                        (
                            "volume",
                            JsonValue::Number(
                                parts.get(4).and_then(|s| s.parse::<f64>().ok()).unwrap_or(0.0),
                            ),
                        ),
                    ])
                }
                Err(e) => JsonValue::object(vec![("error", JsonValue::String(e))]),
            }
        }
        cmd => {
            let verb = match cmd {
                "play_pause" => "playpause",
                "next" => "next track",
                "previous" => "previous track",
                _ => return JsonValue::object(vec![("error", JsonValue::String("Unsupported media action.".into()))]),
            };
            let script = format!(
                r#"
if application "Spotify" is running then
  tell application "Spotify" to {verb}
  return "Spotify"
else if application "Music" is running then
  tell application "Music" to {verb}
  return "Music"
else
  return "none"
end if
"#
            );
            match run_osascript(&script, 8) {
                Ok(player) if player != "none" => JsonValue::object(vec![
                    ("ok", JsonValue::Bool(true)),
                    ("action", JsonValue::String(action)),
                    ("player", JsonValue::String(player)),
                ]),
                Ok(_) => JsonValue::object(vec![(
                    "error",
                    JsonValue::String("Neither Spotify nor Music is currently running.".into()),
                )]),
                Err(e) => JsonValue::object(vec![("error", JsonValue::String(e))]),
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn media_action_validator_checks_actions_and_volume_bounds() {
        assert!(validate_media_action(&JsonValue::object(vec![])).is_ok());
        assert!(validate_media_action(&JsonValue::object(vec![
            ("action", JsonValue::String("volume_set".into())),
            ("volume", JsonValue::Number(65.0)),
        ]))
        .is_ok());
        assert!(validate_media_action(&JsonValue::object(vec![
            ("action", JsonValue::String("volume_set".into())),
            ("volume", JsonValue::Number(120.0)),
        ]))
        .is_err());
        assert!(validate_media_action(&JsonValue::object(vec![
            ("action", JsonValue::String("volume_set".into())),
        ]))
        .is_err());
        assert!(validate_media_action(&JsonValue::object(vec![
            ("action", JsonValue::String("bogus".into())),
        ]))
        .is_err());
    }
}
