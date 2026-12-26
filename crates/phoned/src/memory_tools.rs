//! Shared Agent Memory Tool Pack (`memory_save`, `memory_search`, `memory_list`,
//! `memory_delete`).
//!
//! Zero-dependency persistent key/value + tag store shared across paired iOS and
//! desktop agents. Stored with `0o600` permissions via atomic temp-file rename.

use std::collections::BTreeMap;
use std::env;
use std::fs;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use phonecore::json::{self, JsonValue};

const MAX_ENTRIES: usize = 200;
const MAX_KEY_CHARS: usize = 100;
const MAX_CONTENT_BYTES: usize = 16 * 1024;
const MAX_TAGS: usize = 10;
const MAX_TAG_CHARS: usize = 40;

pub fn default_memory_path() -> PathBuf {
    if let Ok(explicit) = env::var("VZRMCP_MEMORY_PATH") {
        let trimmed = explicit.trim();
        if !trimmed.is_empty() {
            return PathBuf::from(trimmed);
        }
    }
    let home = env::var("HOME").unwrap_or_else(|_| ".".into());
    PathBuf::from(home).join("Library/Application Support/vzrmcp/memory.json")
}

fn now_unix_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

#[derive(Debug, Clone)]
struct MemoryEntry {
    key: String,
    content: String,
    tags: Vec<String>,
    updated_at: u64,
}

impl MemoryEntry {
    fn to_json(&self) -> JsonValue {
        JsonValue::object(vec![
            ("key", JsonValue::String(self.key.clone())),
            ("content", JsonValue::String(self.content.clone())),
            (
                "tags",
                JsonValue::Array(self.tags.iter().cloned().map(JsonValue::String).collect()),
            ),
            ("updated_at", JsonValue::Number(self.updated_at as f64)),
        ])
    }

    fn to_summary_json(&self) -> JsonValue {
        let preview: String = self.content.chars().take(120).collect();
        JsonValue::object(vec![
            ("key", JsonValue::String(self.key.clone())),
            (
                "tags",
                JsonValue::Array(self.tags.iter().cloned().map(JsonValue::String).collect()),
            ),
            ("preview", JsonValue::String(preview)),
            ("bytes", JsonValue::Number(self.content.len() as f64)),
            ("updated_at", JsonValue::Number(self.updated_at as f64)),
        ])
    }
}

fn load_map(path: &Path) -> BTreeMap<String, MemoryEntry> {
    let mut map = BTreeMap::new();
    let Ok(raw) = fs::read_to_string(path) else {
        return map;
    };
    let Ok(doc) = json::parse(&raw) else {
        return map;
    };
    let Some(entries) = doc.get("entries").and_then(|v| v.as_object()) else {
        return map;
    };
    for (norm_key, val) in entries {
        let key = val
            .get("key")
            .and_then(|v| v.as_str())
            .unwrap_or(norm_key)
            .to_string();
        let content = val
            .get("content")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let tags: Vec<String> = val
            .get("tags")
            .and_then(|v| v.as_array())
            .into_iter()
            .flatten()
            .filter_map(|t| t.as_str().map(|s| s.to_string()))
            .collect();
        let updated_at = val.get("updated_at").and_then(|v| v.as_u64()).unwrap_or(0);
        map.insert(
            norm_key.clone(),
            MemoryEntry {
                key,
                content,
                tags,
                updated_at,
            },
        );
    }
    map
}

fn save_map(path: &Path, map: &BTreeMap<String, MemoryEntry>) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|e| format!("Failed to create memory dir: {e}"))?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(parent, fs::Permissions::from_mode(0o700));
        }
    }
    let mut entries = BTreeMap::new();
    for (k, v) in map {
        entries.insert(k.clone(), v.to_json());
    }
    let doc = JsonValue::object(vec![
        ("version", JsonValue::Number(1.0)),
        ("entries", JsonValue::Object(entries)),
    ]);
    let tmp = path.with_extension("json.tmp");
    fs::write(&tmp, doc.to_json_string())
        .map_err(|e| format!("Failed to write memory temp file: {e}"))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(&tmp, fs::Permissions::from_mode(0o600));
    }
    fs::rename(&tmp, path).map_err(|e| format!("Failed to persist memory file: {e}"))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o600));
    }
    Ok(())
}

fn parse_tags(args: &JsonValue) -> Vec<String> {
    let mut tags = Vec::new();
    if let Some(arr) = args.get("tags").and_then(|v| v.as_array()) {
        for item in arr {
            if tags.len() >= MAX_TAGS {
                break;
            }
            if let Some(raw) = item.as_str() {
                let clean: String = raw.trim().chars().take(MAX_TAG_CHARS).collect();
                if !clean.is_empty() && !tags.iter().any(|t: &String| t.to_lowercase() == clean.to_lowercase()) {
                    tags.push(clean);
                }
            }
        }
    }
    tags
}

pub fn memory_save(path: &Path, args: &JsonValue) -> JsonValue {
    let raw_key = args.get("key").and_then(|v| v.as_str()).unwrap_or("").trim();
    if raw_key.is_empty() {
        return JsonValue::object(vec![("error", JsonValue::String("Missing required argument 'key'.".into()))]);
    }
    if raw_key.chars().count() > MAX_KEY_CHARS {
        return JsonValue::object(vec![(
            "error",
            JsonValue::String(format!("Memory key exceeds {MAX_KEY_CHARS} characters.")),
        )]);
    }
    let Some(content) = args.get("content").and_then(|v| v.as_str()) else {
        return JsonValue::object(vec![("error", JsonValue::String("Missing required argument 'content'.".into()))]);
    };
    if content.len() > MAX_CONTENT_BYTES {
        return JsonValue::object(vec![(
            "error",
            JsonValue::String(format!("Memory content exceeds {} KB limit.", MAX_CONTENT_BYTES / 1024)),
        )]);
    }

    let norm_key = raw_key.to_lowercase();
    let mut map = load_map(path);
    let updated = map.contains_key(&norm_key);
    if !updated && map.len() >= MAX_ENTRIES {
        return JsonValue::object(vec![(
            "error",
            JsonValue::String(format!("Memory store is full ({MAX_ENTRIES} entries max). Delete unused entries first.")),
        )]);
    }

    let tags = parse_tags(args);
    let entry = MemoryEntry {
        key: raw_key.to_string(),
        content: content.to_string(),
        tags,
        updated_at: now_unix_secs(),
    };
    map.insert(norm_key, entry.clone());
    if let Err(e) = save_map(path, &map) {
        return JsonValue::object(vec![("error", JsonValue::String(e))]);
    }

    JsonValue::object(vec![
        ("ok", JsonValue::Bool(true)),
        ("updated", JsonValue::Bool(updated)),
        ("entry", entry.to_json()),
        ("total_entries", JsonValue::Number(map.len() as f64)),
    ])
}

pub fn memory_list(path: &Path, args: &JsonValue) -> JsonValue {
    let filter_tag = args
        .get("tag")
        .and_then(|v| v.as_str())
        .map(|s| s.trim().to_lowercase())
        .filter(|s| !s.is_empty());
    let limit = args
        .get("limit")
        .and_then(|v| v.as_u64())
        .unwrap_or(50)
        .clamp(1, 200) as usize;

    let map = load_map(path);
    let mut entries: Vec<MemoryEntry> = map
        .into_values()
        .filter(|e| match &filter_tag {
            Some(tag) => e.tags.iter().any(|t| t.to_lowercase() == *tag),
            None => true,
        })
        .collect();
    entries.sort_by(|a, b| b.updated_at.cmp(&a.updated_at).then_with(|| a.key.cmp(&b.key)));
    let total = entries.len();
    let summaries: Vec<JsonValue> = entries
        .into_iter()
        .take(limit)
        .map(|e| e.to_summary_json())
        .collect();

    JsonValue::object(vec![
        ("ok", JsonValue::Bool(true)),
        ("count", JsonValue::Number(summaries.len() as f64)),
        ("total", JsonValue::Number(total as f64)),
        ("entries", JsonValue::Array(summaries)),
    ])
}

pub fn memory_search(path: &Path, args: &JsonValue) -> JsonValue {
    let query = args.get("query").and_then(|v| v.as_str()).unwrap_or("").trim();
    if query.is_empty() {
        return JsonValue::object(vec![("error", JsonValue::String("Missing required argument 'query'.".into()))]);
    }
    let needle = query.to_lowercase();
    let limit = args
        .get("limit")
        .and_then(|v| v.as_u64())
        .unwrap_or(20)
        .clamp(1, 50) as usize;

    let map = load_map(path);
    let mut matches: Vec<MemoryEntry> = map
        .into_values()
        .filter(|e| {
            e.key.to_lowercase().contains(&needle)
                || e.content.to_lowercase().contains(&needle)
                || e.tags.iter().any(|t| t.to_lowercase().contains(&needle))
        })
        .collect();
    matches.sort_by(|a, b| b.updated_at.cmp(&a.updated_at).then_with(|| a.key.cmp(&b.key)));
    let results: Vec<JsonValue> = matches
        .into_iter()
        .take(limit)
        .map(|e| e.to_json())
        .collect();

    JsonValue::object(vec![
        ("ok", JsonValue::Bool(true)),
        ("query", JsonValue::String(query.into())),
        ("count", JsonValue::Number(results.len() as f64)),
        ("matches", JsonValue::Array(results)),
    ])
}

pub fn memory_delete(path: &Path, args: &JsonValue) -> JsonValue {
    let raw_key = args.get("key").and_then(|v| v.as_str()).unwrap_or("").trim();
    if raw_key.is_empty() {
        return JsonValue::object(vec![("error", JsonValue::String("Missing required argument 'key'.".into()))]);
    }
    let norm_key = raw_key.to_lowercase();
    let mut map = load_map(path);
    let removed = map.remove(&norm_key).is_some();
    if removed {
        if let Err(e) = save_map(path, &map) {
            return JsonValue::object(vec![("error", JsonValue::String(e))]);
        }
    }
    JsonValue::object(vec![
        ("ok", JsonValue::Bool(true)),
        ("key", JsonValue::String(raw_key.into())),
        ("deleted", JsonValue::Bool(removed)),
        ("total_entries", JsonValue::Number(map.len() as f64)),
    ])
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn memory_save_search_unicode_list_and_delete() {
        let path = std::env::temp_dir().join(format!("vzrmcp_mem_test_{}.json", std::process::id()));
        let _ = fs::remove_file(&path);

        let saved = memory_save(
            &path,
            &JsonValue::object(vec![
                ("key", JsonValue::String("Türkçe Not".into())),
                ("content", JsonValue::String("İstanbul proje özeti ve şifre-dışı notlar.".into())),
                ("tags", JsonValue::Array(vec![JsonValue::String("work".into())])),
            ]),
        );
        assert_eq!(saved.get("ok").and_then(|v| v.as_bool()), Some(true));
        assert_eq!(saved.get("updated").and_then(|v| v.as_bool()), Some(false));

        let updated = memory_save(
            &path,
            &JsonValue::object(vec![
                ("key", JsonValue::String("türkçe not".into())),
                ("content", JsonValue::String("Güncellenmiş İstanbul özeti.".into())),
                ("tags", JsonValue::Array(vec![JsonValue::String("work".into()), JsonValue::String("ios".into())])),
            ]),
        );
        assert_eq!(updated.get("updated").and_then(|v| v.as_bool()), Some(true));

        let search = memory_search(
            &path,
            &JsonValue::object(vec![("query", JsonValue::String("güncellenmiş".into()))]),
        );
        assert_eq!(search.get("count").and_then(|v| v.as_u64()), Some(1));

        let list = memory_list(
            &path,
            &JsonValue::object(vec![("tag", JsonValue::String("IOS".into()))]),
        );
        assert_eq!(list.get("count").and_then(|v| v.as_u64()), Some(1));

        let del = memory_delete(
            &path,
            &JsonValue::object(vec![("key", JsonValue::String("Türkçe Not".into()))]),
        );
        assert_eq!(del.get("deleted").and_then(|v| v.as_bool()), Some(true));
        assert_eq!(del.get("total_entries").and_then(|v| v.as_u64()), Some(0));

        let _ = fs::remove_file(&path);
    }
}
