//! Modular Tool Packs configuration and JSON persistence for the universal MCP hub.
//!
//! Keeping tool groups toggleable lets local 3B-8B on-device iOS models load only the
//! schemas they need instead of burning context window tokens on unused tools.

use std::collections::BTreeSet;
use std::env;
use std::fs;
use std::path::{Path, PathBuf};

use phonecore::json::{self, JsonValue};

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum ToolPackId {
    Web,
    MacWorkspace,
    LinuxVm,
    Phone,
    Memory,
    DevGit,
    ApplePim,
    MacMedia,
}

impl ToolPackId {
    pub const fn all() -> [ToolPackId; 8] {
        [
            ToolPackId::Web,
            ToolPackId::MacWorkspace,
            ToolPackId::LinuxVm,
            ToolPackId::Phone,
            ToolPackId::Memory,
            ToolPackId::DevGit,
            ToolPackId::ApplePim,
            ToolPackId::MacMedia,
        ]
    }

    pub const fn as_str(&self) -> &'static str {
        match self {
            Self::Web => "web",
            Self::MacWorkspace => "mac_workspace",
            Self::LinuxVm => "linux_vm",
            Self::Phone => "phone",
            Self::Memory => "memory",
            Self::DevGit => "dev_git",
            Self::ApplePim => "apple_pim",
            Self::MacMedia => "mac_media",
        }
    }

    pub fn from_str(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "web" | "web_research" | "research" => Some(Self::Web),
            "mac_workspace" | "mac" | "workspace" | "macos" => Some(Self::MacWorkspace),
            "linux_vm" | "vm" | "sandbox" | "linux" => Some(Self::LinuxVm),
            "phone" | "phone_control" | "ios" => Some(Self::Phone),
            "memory" | "notes_memory" | "agent_memory" => Some(Self::Memory),
            "dev_git" | "git" | "dev" | "developer" => Some(Self::DevGit),
            "apple_pim" | "pim" | "calendar" | "reminders" | "notes" => Some(Self::ApplePim),
            "mac_media" | "media" | "screen" => Some(Self::MacMedia),
            _ => None,
        }
    }

    pub const fn default_enabled(&self) -> bool {
        matches!(
            self,
            Self::Web | Self::MacWorkspace | Self::LinuxVm | Self::Phone
        )
    }

    pub const fn display_name(&self) -> &'static str {
        match self {
            Self::Web => "Web Research",
            Self::MacWorkspace => "Mac Workspace",
            Self::LinuxVm => "Linux Sandbox & Browser",
            Self::Phone => "Phone Control",
            Self::Memory => "Shared Memory",
            Self::DevGit => "Developer & Git",
            Self::ApplePim => "Apple PIM",
            Self::MacMedia => "Mac Media & Screen",
        }
    }

    pub const fn description(&self) -> &'static str {
        match self {
            Self::Web => "Search the web and read clean Markdown pages with SSRF protection.",
            Self::MacWorkspace => "Browse/search user-shared folders, clipboard, Shortcuts, and notifications.",
            Self::LinuxVm => "Apple container Linux arm64 micro-VM with Python shell, workspace, and Chromium.",
            Self::Phone => "Observe and automate iPhone or Simulator screens behind the Policy Firewall.",
            Self::Memory => "Persistent shared memory store across paired iOS and desktop agents.",
            Self::DevGit => "Git inspection/commits and approval-gated shell commands inside shared folders.",
            Self::ApplePim => "Calendar events, Reminders, and Apple Notes via macOS Automation.",
            Self::MacMedia => "PII-redacted Mac screen OCR and Music/Spotify/volume control.",
        }
    }

    /// Rough schema prompt-token estimate per pack for local model context budgeting.
    pub const fn estimated_tokens(&self) -> usize {
        match self {
            Self::Web => 240,
            Self::MacWorkspace => 720,
            Self::LinuxVm => 1550,
            Self::Phone => 1650,
            Self::Memory => 280,
            Self::DevGit => 520,
            Self::ApplePim => 680,
            Self::MacMedia => 220,
        }
    }

    pub fn pack_for_tool(name: &str) -> Option<Self> {
        match name {
            "web_search" | "web_fetch" | "web_rss_fetch" => Some(Self::Web),
            "mac_list_files"
            | "mac_read_file"
            | "mac_read_document"
            | "mac_search_files"
            | "mac_spotlight_search"
            | "mac_write_file"
            | "mac_edit_file"
            | "mac_clipboard_read"
            | "mac_clipboard_write"
            | "mac_run_shortcut"
            | "mac_notify"
            | "mac_system_info"
            | "mac_open" => Some(Self::MacWorkspace),
            "vm_status"
            | "vm_start"
            | "vm_stop"
            | "vm_exec"
            | "vm_read_file"
            | "vm_write_file"
            | "vm_edit_file"
            | "vm_delete_file"
            | "vm_list_files"
            | "browser_open"
            | "browser_read"
            | "browser_elements"
            | "browser_click"
            | "browser_type"
            | "browser_scroll"
            | "browser_back"
            | "browser_eval"
            | "vm_task" => Some(Self::LinuxVm),
            "phone_list_devices"
            | "phone_select_transport"
            | "phone_observe"
            | "phone_act"
            | "phone_task"
            | "phone_recipe_list"
            | "phone_recipe_save"
            | "phone_recipe_run"
            | "phone_recipe_delete"
            | "phone_policy_status" => Some(Self::Phone),
            "memory_save" | "memory_search" | "memory_list" | "memory_delete" => Some(Self::Memory),
            "git_status" | "git_diff" | "git_log" | "git_commit" | "mac_run_command" => {
                Some(Self::DevGit)
            }
            "mac_calendar_list"
            | "mac_calendar_create"
            | "mac_reminders_list"
            | "mac_reminders_create"
            | "mac_reminders_complete"
            | "mac_notes_search"
            | "mac_notes_read"
            | "mac_notes_create" => Some(Self::ApplePim),
            "mac_screen_read" | "mac_media_control" => Some(Self::MacMedia),
            _ => None,
        }
    }
}

#[derive(Debug, Clone)]
pub struct HubConfig {
    pub enabled_packs: BTreeSet<ToolPackId>,
    pub allowed_folders: Vec<PathBuf>,
}

impl Default for HubConfig {
    fn default() -> Self {
        let mut enabled_packs = BTreeSet::new();
        for p in ToolPackId::all() {
            if p.default_enabled() {
                enabled_packs.insert(p);
            }
        }
        Self {
            enabled_packs,
            allowed_folders: Vec::new(),
        }
    }
}

pub fn default_config_path() -> PathBuf {
    if let Ok(explicit) = env::var("VZRMCP_CONFIG_PATH") {
        let trimmed = explicit.trim();
        if !trimmed.is_empty() {
            return PathBuf::from(trimmed);
        }
    }
    let home = env::var("HOME").unwrap_or_else(|_| ".".into());
    PathBuf::from(home).join("Library/Application Support/vzrmcp/config.json")
}

impl HubConfig {
    pub fn load_or_default(path: &Path) -> Self {
        let mut cfg = Self::default();
        if let Ok(text) = fs::read_to_string(path) {
            if let Ok(val) = json::parse(&text) {
                if let Some(arr) = val.get("enabled_packs").and_then(|v| v.as_array()) {
                    let mut parsed = BTreeSet::new();
                    for item in arr {
                        if let Some(id) = item.as_str().and_then(ToolPackId::from_str) {
                            parsed.insert(id);
                        }
                    }
                    cfg.enabled_packs = parsed;
                }
                if let Some(arr) = val.get("allowed_folders").and_then(|v| v.as_array()) {
                    let mut folders = Vec::new();
                    for item in arr {
                        if let Some(s) = item.as_str() {
                            let trimmed = s.trim();
                            if !trimmed.is_empty() {
                                let p = PathBuf::from(trimmed);
                                if !folders.contains(&p) {
                                    folders.push(p);
                                }
                            }
                        }
                    }
                    cfg.allowed_folders = folders;
                }
            }
        }
        cfg.apply_env_overrides();
        cfg
    }

    pub fn apply_env_overrides(&mut self) {
        if let Ok(raw) = env::var("VZRMCP_ENABLED_PACKS") {
            let trimmed = raw.trim();
            if !trimmed.is_empty() {
                let mut parsed = BTreeSet::new();
                for part in trimmed.split(',') {
                    if let Some(id) = ToolPackId::from_str(part) {
                        parsed.insert(id);
                    }
                }
                self.enabled_packs = parsed;
            }
        }
        if let Ok(raw) = env::var("VZRMCP_MAC_FOLDERS") {
            let trimmed = raw.trim();
            if !trimmed.is_empty() {
                let mut folders = Vec::new();
                for part in trimmed.split(':') {
                    let p = part.trim();
                    if !p.is_empty() {
                        let pb = PathBuf::from(p);
                        if !folders.contains(&pb) {
                            folders.push(pb);
                        }
                    }
                }
                if !folders.is_empty() {
                    self.allowed_folders = folders;
                }
            }
        }
    }

    pub fn save(&self, path: &Path) -> Result<(), String> {
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent).map_err(|e| format!("Failed to create config dir: {e}"))?;
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                let _ = fs::set_permissions(parent, fs::Permissions::from_mode(0o700));
            }
        }
        let doc = JsonValue::object(vec![
            ("version", JsonValue::Number(1.0)),
            (
                "enabled_packs",
                JsonValue::Array(
                    self.enabled_packs
                        .iter()
                        .map(|p| JsonValue::String(p.as_str().into()))
                        .collect(),
                ),
            ),
            (
                "allowed_folders",
                JsonValue::Array(
                    self.allowed_folders
                        .iter()
                        .map(|p| JsonValue::String(p.to_string_lossy().into_owned()))
                        .collect(),
                ),
            ),
        ]);
        let tmp = path.with_extension("json.tmp");
        fs::write(&tmp, doc.to_json_string())
            .map_err(|e| format!("Failed to write config temp file: {e}"))?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(&tmp, fs::Permissions::from_mode(0o600));
        }
        fs::rename(&tmp, path).map_err(|e| format!("Failed to save config: {e}"))?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o600));
        }
        Ok(())
    }

    pub fn is_pack_enabled(&self, pack: ToolPackId) -> bool {
        self.enabled_packs.contains(&pack)
    }

    pub fn is_tool_enabled(&self, tool_name: &str) -> bool {
        match ToolPackId::pack_for_tool(tool_name) {
            Some(pack) => self.is_pack_enabled(pack),
            None => false,
        }
    }

    pub fn set_pack_enabled(&mut self, pack: ToolPackId, enabled: bool) {
        if enabled {
            self.enabled_packs.insert(pack);
        } else {
            self.enabled_packs.remove(&pack);
        }
    }

    pub fn enabled_pack_ids(&self) -> Vec<&'static str> {
        ToolPackId::all()
            .iter()
            .copied()
            .filter(|p| self.enabled_packs.contains(p))
            .map(|p| p.as_str())
            .collect()
    }

    pub fn add_folder(&mut self, raw: &str) -> Result<PathBuf, String> {
        let expanded = expand_tilde(raw.trim());
        if expanded.as_os_str().is_empty() {
            return Err("Folder path is required.".into());
        }
        let canon = fs::canonicalize(&expanded)
            .map_err(|e| format!("Folder does not exist or is unreadable ({raw}): {e}"))?;
        if !canon.is_dir() {
            return Err(format!("Path is not a directory: {}", canon.display()));
        }
        if !self.allowed_folders.contains(&canon) {
            self.allowed_folders.push(canon.clone());
        }
        Ok(canon)
    }

    pub fn remove_folder(&mut self, raw: &str) -> bool {
        let trimmed = raw.trim();
        let expanded = expand_tilde(trimmed);
        let canon = fs::canonicalize(&expanded).ok();
        let before = self.allowed_folders.len();
        self.allowed_folders.retain(|p| {
            let s = p.to_string_lossy();
            if s == trimmed || p == &expanded {
                return false;
            }
            if let Some(ref c) = canon {
                if p == c {
                    return false;
                }
            }
            true
        });
        self.allowed_folders.len() != before
    }

    pub fn set_folders(&mut self, raw_paths: &[String]) -> Result<(), String> {
        let mut next = Vec::new();
        for raw in raw_paths {
            let expanded = expand_tilde(raw.trim());
            if expanded.as_os_str().is_empty() {
                continue;
            }
            let canon = fs::canonicalize(&expanded)
                .map_err(|e| format!("Folder does not exist or is unreadable ({raw}): {e}"))?;
            if !canon.is_dir() {
                return Err(format!("Path is not a directory: {}", canon.display()));
            }
            if !next.contains(&canon) {
                next.push(canon);
            }
        }
        self.allowed_folders = next;
        Ok(())
    }

    pub fn to_status_json(&self, all_tools: &[JsonValue]) -> JsonValue {
        let mut pack_entries = Vec::new();
        let mut total_enabled_tools = 0usize;
        let mut total_tokens = 0usize;

        for pack in ToolPackId::all() {
            let mut names = Vec::new();
            let mut schema_bytes = 0usize;
            for tool in all_tools {
                if let Some(name) = tool.get("name").and_then(|v| v.as_str()) {
                    if ToolPackId::pack_for_tool(name) == Some(pack) {
                        names.push(name.to_string());
                        schema_bytes += tool.to_json_string().len();
                    }
                }
            }
            let est_tokens = if schema_bytes > 0 {
                let raw = (schema_bytes + 3) / 4;
                ((raw + 9) / 10) * 10
            } else {
                pack.estimated_tokens()
            };
            let enabled = self.is_pack_enabled(pack);
            if enabled {
                total_enabled_tools += names.len();
                total_tokens += est_tokens;
            }
            pack_entries.push(JsonValue::object(vec![
                ("id", JsonValue::String(pack.as_str().into())),
                ("name", JsonValue::String(pack.display_name().into())),
                ("description", JsonValue::String(pack.description().into())),
                ("enabled", JsonValue::Bool(enabled)),
                ("tool_count", JsonValue::Number(names.len() as f64)),
                ("estimated_tokens", JsonValue::Number(est_tokens as f64)),
                (
                    "tools",
                    JsonValue::Array(names.into_iter().map(JsonValue::String).collect()),
                ),
            ]));
        }

        JsonValue::object(vec![
            ("ok", JsonValue::Bool(true)),
            ("packs", JsonValue::Array(pack_entries)),
            (
                "allowed_folders",
                JsonValue::Array(
                    self.allowed_folders
                        .iter()
                        .map(|p| JsonValue::String(p.to_string_lossy().into_owned()))
                        .collect(),
                ),
            ),
            ("total_enabled_tools", JsonValue::Number(total_enabled_tools as f64)),
            ("estimated_tokens", JsonValue::Number(total_tokens as f64)),
        ])
    }
}

fn expand_tilde(raw: &str) -> PathBuf {
    if raw == "~" {
        if let Ok(home) = env::var("HOME") {
            return PathBuf::from(home);
        }
    } else if let Some(rest) = raw.strip_prefix("~/") {
        if let Ok(home) = env::var("HOME") {
            return PathBuf::from(home).join(rest);
        }
    }
    PathBuf::from(raw)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pack_mapping_covers_known_tools_and_config_roundtrips() {
        assert_eq!(ToolPackId::pack_for_tool("web_fetch"), Some(ToolPackId::Web));
        assert_eq!(ToolPackId::pack_for_tool("mac_read_file"), Some(ToolPackId::MacWorkspace));
        assert_eq!(ToolPackId::pack_for_tool("vm_exec"), Some(ToolPackId::LinuxVm));
        assert_eq!(ToolPackId::pack_for_tool("phone_observe"), Some(ToolPackId::Phone));

        let path = std::env::temp_dir().join(format!("vzrmcp_cfg_test_{}.json", std::process::id()));
        let _ = fs::remove_file(&path);
        let mut cfg = HubConfig::default();
        cfg.set_pack_enabled(ToolPackId::Phone, false);
        cfg.save(&path).expect("save config");

        let loaded = HubConfig::load_or_default(&path);
        assert!(!loaded.is_pack_enabled(ToolPackId::Phone));
        assert!(loaded.is_pack_enabled(ToolPackId::Web));
        assert!(!loaded.is_tool_enabled("phone_observe"));
        assert!(loaded.is_tool_enabled("web_search"));
        let _ = fs::remove_file(&path);
    }
}
