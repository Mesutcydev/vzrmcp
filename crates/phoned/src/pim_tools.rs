//! Apple PIM Tool Pack (`mac_calendar_list`, `mac_calendar_create`,
//! `mac_reminders_list`, `mac_reminders_create`, `mac_reminders_complete`,
//! `mac_notes_search`, `mac_notes_read`, `mac_notes_create`).
//!
//! Uses `/usr/bin/osascript -l JavaScript` with ALL user inputs passed via `argv`
//! (never interpolated into script source) and bounded subprocess timeouts.
//! All write actions are gated by the Policy Firewall.

use std::process::Command;
use std::time::Duration;

use phonecore::json::{self, JsonValue};

use crate::mac_tools::{fnv1a_hex, run_command_with_timeout};

fn run_jxa(script: &str, args: &[&str], timeout_s: u64) -> Result<JsonValue, String> {
    let mut cmd = Command::new("/usr/bin/osascript");
    cmd.args(["-l", "JavaScript", "-e", script, "--"]).args(args);
    let out = run_command_with_timeout(&mut cmd, None, Duration::from_secs(timeout_s))?;
    if !out.status.success() {
        let stderr = String::from_utf8_lossy(&out.stderr).trim().to_string();
        if stderr.contains("-1743") || stderr.to_ascii_lowercase().contains("not authorized") {
            return Err(
                "macOS Automation permission denied. Allow vzrmcp in System Settings → Privacy & Security → Automation."
                    .into(),
            );
        }
        return Err(if stderr.is_empty() {
            format!("JXA script failed (exit {}).", out.status.code().unwrap_or(-1))
        } else {
            stderr
        });
    }
    let raw = String::from_utf8_lossy(&out.stdout).trim().to_string();
    if raw.is_empty() {
        return Ok(JsonValue::object(vec![("ok", JsonValue::Bool(true))]));
    }
    json::parse(&raw).map_err(|e| format!("Failed to parse JXA JSON output: {e}"))
}

fn validate_iso_timestamp(raw: &str, field: &str) -> Result<String, String> {
    let s = raw.trim();
    if s.len() < 10 {
        return Err(format!("'{field}' must be an ISO-8601 date/time string (e.g. 2026-12-27T14:00:00Z)."));
    }
    let bytes = s.as_bytes();
    let looks_iso = bytes[0..4].iter().all(|b| b.is_ascii_digit())
        && bytes[4] == b'-'
        && bytes[5..7].iter().all(|b| b.is_ascii_digit())
        && bytes[7] == b'-'
        && bytes[8..10].iter().all(|b| b.is_ascii_digit());
    if !looks_iso {
        return Err(format!("'{field}' must start with YYYY-MM-DD (ISO-8601)."));
    }
    if s.chars().any(|c| c.is_control()) {
        return Err(format!("'{field}' contains invalid control characters."));
    }
    Ok(s.to_string())
}

// MARK: - Calendar

pub fn mac_calendar_list(args: &JsonValue) -> JsonValue {
    let days_ahead = args
        .get("days_ahead")
        .and_then(|v| v.as_u64())
        .unwrap_or(7)
        .clamp(1, 30)
        .to_string();
    let calendar = args.get("calendar").and_then(|v| v.as_str()).unwrap_or("").trim();

    let script = r#"
function run(argv) {
  const days = parseInt(argv[0] || "7", 10);
  const calFilter = (argv[1] || "").trim().toLowerCase();
  const app = Application("Calendar");
  const now = new Date();
  const end = new Date(now.getTime() + days * 86400 * 1000);
  const events = [];
  const cals = app.calendars();
  for (const cal of cals) {
    const calName = String(cal.name());
    if (calFilter && calName.toLowerCase() !== calFilter) continue;
    const items = cal.events.whose({
      _and: [
        { startDate: { _greaterThanEquals: now } },
        { startDate: { _lessThanEquals: end } }
      ]
    })();
    for (const ev of items) {
      if (events.length >= 60) break;
      events.push({
        calendar: calName,
        title: String(ev.summary() || ""),
        start: ev.startDate() ? ev.startDate().toISOString() : "",
        end: ev.endDate() ? ev.endDate().toISOString() : "",
        location: String(ev.location() || ""),
        all_day: Boolean(ev.alldayEvent())
      });
    }
  }
  events.sort((a, b) => a.start.localeCompare(b.start));
  return JSON.stringify({ ok: true, count: events.length, events: events });
}
"#;
    match run_jxa(script, &[&days_ahead, calendar], 20) {
        Ok(val) => val,
        Err(e) => JsonValue::object(vec![("error", JsonValue::String(e))]),
    }
}

pub struct CalendarCreateSpec {
    pub title: String,
    pub start_iso: String,
    pub end_iso: String,
    pub calendar: String,
    pub notes: String,
    pub location: String,
    pub signature: String,
}

pub fn prepare_calendar_create(args: &JsonValue) -> Result<CalendarCreateSpec, String> {
    let title = args.get("title").and_then(|v| v.as_str()).unwrap_or("").trim();
    if title.is_empty() {
        return Err("Missing required argument 'title'.".into());
    }
    let start_iso = validate_iso_timestamp(
        args.get("start_iso").and_then(|v| v.as_str()).unwrap_or(""),
        "start_iso",
    )?;
    let end_iso = validate_iso_timestamp(
        args.get("end_iso").and_then(|v| v.as_str()).unwrap_or(""),
        "end_iso",
    )?;
    let calendar = args.get("calendar").and_then(|v| v.as_str()).unwrap_or("").trim().to_string();
    let notes = args.get("notes").and_then(|v| v.as_str()).unwrap_or("").to_string();
    let location = args.get("location").and_then(|v| v.as_str()).unwrap_or("").trim().to_string();
    let sig_payload = format!("{calendar}|{title}|{start_iso}|{end_iso}|{location}|{notes}");
    let signature = format!("mac_calendar_create:{}", fnv1a_hex(sig_payload.as_bytes()));
    Ok(CalendarCreateSpec {
        title: title.to_string(),
        start_iso,
        end_iso,
        calendar,
        notes,
        location,
        signature,
    })
}

pub fn exec_calendar_create(spec: &CalendarCreateSpec) -> JsonValue {
    let script = r#"
function run(argv) {
  const [title, startIso, endIso, calName, notes, location] = argv;
  const start = new Date(startIso);
  const end = new Date(endIso);
  if (isNaN(start.getTime()) || isNaN(end.getTime())) {
    return JSON.stringify({ error: "Invalid ISO date/time value." });
  }
  const app = Application("Calendar");
  const cals = app.calendars();
  if (cals.length === 0) return JSON.stringify({ error: "No calendars found." });
  let target = cals[0];
  if (calName) {
    const found = cals.find(c => String(c.name()).toLowerCase() === calName.toLowerCase());
    if (!found) return JSON.stringify({ error: "Calendar not found: " + calName });
    target = found;
  }
  const props = { summary: title, startDate: start, endDate: end };
  if (notes) props.description = notes;
  if (location) props.location = location;
  const ev = app.Event(props);
  target.events.push(ev);
  return JSON.stringify({
    ok: true,
    calendar: String(target.name()),
    title: title,
    start: start.toISOString(),
    end: end.toISOString()
  });
}
"#;
    match run_jxa(
        script,
        &[
            &spec.title,
            &spec.start_iso,
            &spec.end_iso,
            &spec.calendar,
            &spec.notes,
            &spec.location,
        ],
        20,
    ) {
        Ok(val) => val,
        Err(e) => JsonValue::object(vec![("error", JsonValue::String(e))]),
    }
}

// MARK: - Reminders

pub fn mac_reminders_list(args: &JsonValue) -> JsonValue {
    let list_name = args.get("list").and_then(|v| v.as_str()).unwrap_or("").trim();
    let include_completed = if args.get("include_completed").and_then(|v| v.as_bool()).unwrap_or(false) {
        "true"
    } else {
        "false"
    };
    let limit = args
        .get("limit")
        .and_then(|v| v.as_u64())
        .unwrap_or(30)
        .clamp(1, 100)
        .to_string();

    let script = r#"
function run(argv) {
  const listFilter = (argv[0] || "").trim().toLowerCase();
  const includeDone = argv[1] === "true";
  const limit = parseInt(argv[2] || "30", 10);
  const app = Application("Reminders");
  const out = [];
  for (const list of app.lists()) {
    const lname = String(list.name());
    if (listFilter && lname.toLowerCase() !== listFilter) continue;
    const rems = includeDone ? list.reminders() : list.reminders.whose({ completed: false })();
    for (const r of rems) {
      if (out.length >= limit) break;
      out.push({
        list: lname,
        title: String(r.name() || ""),
        completed: Boolean(r.completed()),
        due: r.dueDate() ? r.dueDate().toISOString() : "",
        notes: String(r.body() || "").slice(0, 200)
      });
    }
    if (out.length >= limit) break;
  }
  return JSON.stringify({ ok: true, count: out.length, reminders: out });
}
"#;
    match run_jxa(script, &[list_name, include_completed, &limit], 20) {
        Ok(val) => val,
        Err(e) => JsonValue::object(vec![("error", JsonValue::String(e))]),
    }
}

pub struct ReminderCreateSpec {
    pub title: String,
    pub list: String,
    pub notes: String,
    pub due_iso: String,
    pub signature: String,
}

pub fn prepare_reminder_create(args: &JsonValue) -> Result<ReminderCreateSpec, String> {
    let title = args.get("title").and_then(|v| v.as_str()).unwrap_or("").trim();
    if title.is_empty() {
        return Err("Missing required argument 'title'.".into());
    }
    let list = args.get("list").and_then(|v| v.as_str()).unwrap_or("").trim().to_string();
    let notes = args.get("notes").and_then(|v| v.as_str()).unwrap_or("").to_string();
    let due_raw = args.get("due_iso").and_then(|v| v.as_str()).unwrap_or("").trim();
    let due_iso = if due_raw.is_empty() {
        String::new()
    } else {
        validate_iso_timestamp(due_raw, "due_iso")?
    };
    let sig_payload = format!("{list}|{title}|{due_iso}|{notes}");
    let signature = format!("mac_reminders_create:{}", fnv1a_hex(sig_payload.as_bytes()));
    Ok(ReminderCreateSpec {
        title: title.to_string(),
        list,
        notes,
        due_iso,
        signature,
    })
}

pub fn exec_reminder_create(spec: &ReminderCreateSpec) -> JsonValue {
    let script = r#"
function run(argv) {
  const [title, listName, notes, dueIso] = argv;
  const app = Application("Reminders");
  let target = app.defaultList();
  if (listName) {
    const found = app.lists().find(l => String(l.name()).toLowerCase() === listName.toLowerCase());
    if (!found) return JSON.stringify({ error: "Reminders list not found: " + listName });
    target = found;
  }
  const props = { name: title };
  if (notes) props.body = notes;
  if (dueIso) {
    const d = new Date(dueIso);
    if (isNaN(d.getTime())) return JSON.stringify({ error: "Invalid due_iso date/time." });
    props.dueDate = d;
  }
  const rem = app.Reminder(props);
  target.reminders.push(rem);
  return JSON.stringify({ ok: true, list: String(target.name()), title: title });
}
"#;
    match run_jxa(script, &[&spec.title, &spec.list, &spec.notes, &spec.due_iso], 20) {
        Ok(val) => val,
        Err(e) => JsonValue::object(vec![("error", JsonValue::String(e))]),
    }
}

pub fn prepare_reminder_complete(args: &JsonValue) -> Result<(String, String, String), String> {
    let title = args.get("title").and_then(|v| v.as_str()).unwrap_or("").trim();
    if title.is_empty() {
        return Err("Missing required argument 'title'.".into());
    }
    let list = args.get("list").and_then(|v| v.as_str()).unwrap_or("").trim().to_string();
    let sig_payload = format!("{list}|{title}");
    let sig = format!("mac_reminders_complete:{}", fnv1a_hex(sig_payload.as_bytes()));
    Ok((title.to_string(), list, sig))
}

pub fn exec_reminder_complete(title: &str, list: &str) -> JsonValue {
    let script = r#"
function run(argv) {
  const [title, listName] = argv;
  const app = Application("Reminders");
  const targetTitle = title.toLowerCase();
  const listFilter = listName.toLowerCase();
  for (const list of app.lists()) {
    if (listFilter && String(list.name()).toLowerCase() !== listFilter) continue;
    const rems = list.reminders.whose({ completed: false })();
    for (const r of rems) {
      if (String(r.name() || "").trim().toLowerCase() === targetTitle) {
        r.completed = true;
        return JSON.stringify({ ok: true, list: String(list.name()), title: String(r.name()), completed: true });
      }
    }
  }
  return JSON.stringify({ error: "Open reminder not found: " + title });
}
"#;
    match run_jxa(script, &[title, list], 20) {
        Ok(val) => val,
        Err(e) => JsonValue::object(vec![("error", JsonValue::String(e))]),
    }
}

// MARK: - Notes

pub fn mac_notes_search(args: &JsonValue) -> JsonValue {
    let query = args.get("query").and_then(|v| v.as_str()).unwrap_or("").trim();
    if query.is_empty() {
        return JsonValue::object(vec![("error", JsonValue::String("Missing required argument 'query'.".into()))]);
    }
    let limit = args
        .get("limit")
        .and_then(|v| v.as_u64())
        .unwrap_or(15)
        .clamp(1, 50)
        .to_string();

    let script = r#"
function run(argv) {
  const q = (argv[0] || "").trim().toLowerCase();
  const limit = parseInt(argv[1] || "15", 10);
  const app = Application("Notes");
  const out = [];
  for (const folder of app.folders()) {
    const fname = String(folder.name());
    for (const note of folder.notes()) {
      if (out.length >= limit) break;
      const title = String(note.name() || "");
      const body = String(note.plaintext() || "");
      if (title.toLowerCase().includes(q) || body.toLowerCase().includes(q)) {
        out.push({
          folder: fname,
          title: title,
          snippet: body.replace(/\s+/g, " ").trim().slice(0, 180)
        });
      }
    }
    if (out.length >= limit) break;
  }
  return JSON.stringify({ ok: true, query: argv[0], count: out.length, notes: out });
}
"#;
    match run_jxa(script, &[query, &limit], 20) {
        Ok(val) => val,
        Err(e) => JsonValue::object(vec![("error", JsonValue::String(e))]),
    }
}

pub fn mac_notes_read(args: &JsonValue) -> JsonValue {
    let title = args.get("title").and_then(|v| v.as_str()).unwrap_or("").trim();
    if title.is_empty() {
        return JsonValue::object(vec![("error", JsonValue::String("Missing required argument 'title'.".into()))]);
    }
    let folder = args.get("folder").and_then(|v| v.as_str()).unwrap_or("").trim();
    let max_chars = args
        .get("max_chars")
        .and_then(|v| v.as_u64())
        .unwrap_or(12000)
        .clamp(500, 32000)
        .to_string();

    let script = r#"
function run(argv) {
  const title = (argv[0] || "").trim().toLowerCase();
  const folderFilter = (argv[1] || "").trim().toLowerCase();
  const maxChars = parseInt(argv[2] || "12000", 10);
  const app = Application("Notes");
  for (const folder of app.folders()) {
    const fname = String(folder.name());
    if (folderFilter && fname.toLowerCase() !== folderFilter) continue;
    for (const note of folder.notes()) {
      const ntitle = String(note.name() || "");
      if (ntitle.trim().toLowerCase() === title) {
        const body = String(note.plaintext() || "");
        return JSON.stringify({
          ok: true,
          folder: fname,
          title: ntitle,
          content: body.slice(0, maxChars),
          truncated: body.length > maxChars
        });
      }
    }
  }
  return JSON.stringify({ error: "Note not found: " + argv[0] });
}
"#;
    match run_jxa(script, &[title, folder, &max_chars], 20) {
        Ok(val) => val,
        Err(e) => JsonValue::object(vec![("error", JsonValue::String(e))]),
    }
}

pub fn prepare_note_create(args: &JsonValue) -> Result<(String, String, String, String), String> {
    let title = args.get("title").and_then(|v| v.as_str()).unwrap_or("").trim();
    if title.is_empty() {
        return Err("Missing required argument 'title'.".into());
    }
    let body = args
        .get("body")
        .and_then(|v| v.as_str())
        .ok_or_else(|| "Missing required argument 'body'.".to_string())?;
    let folder = args.get("folder").and_then(|v| v.as_str()).unwrap_or("").trim().to_string();
    let sig_payload = format!("{folder}|{title}|{body}");
    let sig = format!("mac_notes_create:{}", fnv1a_hex(sig_payload.as_bytes()));
    Ok((title.to_string(), body.to_string(), folder, sig))
}

pub fn exec_note_create(title: &str, body: &str, folder: &str) -> JsonValue {
    let script = r#"
function run(argv) {
  const [title, body, folderName] = argv;
  const escapeHtml = (s) => s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
  const app = Application("Notes");
  let target = app.defaultAccount().folders()[0];
  if (folderName) {
    const found = app.folders().find(f => String(f.name()).toLowerCase() === folderName.toLowerCase());
    if (!found) return JSON.stringify({ error: "Notes folder not found: " + folderName });
    target = found;
  }
  const html = "<div><b>" + escapeHtml(title) + "</b></div><div>" + escapeHtml(body).replace(/\n/g, "<br>") + "</div>";
  const note = app.Note({ body: html });
  target.notes.push(note);
  return JSON.stringify({ ok: true, folder: String(target.name()), title: title });
}
"#;
    match run_jxa(script, &[title, body, folder], 20) {
        Ok(val) => val,
        Err(e) => JsonValue::object(vec![("error", JsonValue::String(e))]),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pim_validators_check_required_fields_and_iso_dates() {
        assert!(prepare_calendar_create(&JsonValue::object(vec![
            ("title", JsonValue::String("Standup".into())),
            ("start_iso", JsonValue::String("not-a-date".into())),
            ("end_iso", JsonValue::String("2026-12-27T10:30:00Z".into())),
        ]))
        .is_err());

        let cal = prepare_calendar_create(&JsonValue::object(vec![
            ("title", JsonValue::String("Standup".into())),
            ("start_iso", JsonValue::String("2026-12-27T10:00:00Z".into())),
            ("end_iso", JsonValue::String("2026-12-27T10:30:00Z".into())),
        ]))
        .unwrap();
        assert!(cal.signature.starts_with("mac_calendar_create:"));

        assert!(prepare_reminder_create(&JsonValue::object(vec![])).is_err());
        assert!(prepare_reminder_complete(&JsonValue::object(vec![("title", JsonValue::String("Buy milk".into()))])).is_ok());
        assert!(prepare_note_create(&JsonValue::object(vec![("title", JsonValue::String("Only title".into()))])).is_err());
        let note = prepare_note_create(&JsonValue::object(vec![
            ("title", JsonValue::String("Trip".into())),
            ("body", JsonValue::String("Pack charger".into())),
        ]))
        .unwrap();
        assert!(note.3.starts_with("mac_notes_create:"));
    }
}
