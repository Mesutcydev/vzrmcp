//! Linux VM machine — a persistent Linux sandbox in an Apple `container` VM.
//!
//! One micro-VM per Mac (no Docker) with Python 3.12, a shell and headless
//! Chromium (Playwright) inside; a `/workspace` folder shared with the Mac; and
//! a small HTTP browser bridge published on the host's loopback only. Vezir's
//! API models and on-device models drive it through the `vm_*` / `browser_*`
//! MCP tools, and the macOS app shows its browser screen and command history.
//! Nothing here needs external Rust crates.

use std::collections::BTreeMap;
use std::env;
use std::ffi::OsStr;
use std::fs::{self, OpenOptions};
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use phonecore::json::{self, JsonValue};

static SIPS_SEQ: AtomicU64 = AtomicU64::new(1);
const CONTAINER_RUNNING_CACHE_TTL: Duration = Duration::from_secs(4);
const IMAGE_PRESENT_CACHE_TTL: Duration = Duration::from_secs(15);
const MAX_AUDIT_BYTES: u64 = 1024 * 1024;

fn lock_unpoison<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

fn constant_time_str_eq(a: &str, b: &str) -> bool {
    let ab = a.as_bytes();
    let bb = b.as_bytes();
    if ab.len() != bb.len() {
        return false;
    }
    let mut diff = 0u8;
    for (x, y) in ab.iter().zip(bb.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

pub const IMAGE_TAG: &str = "vzrmcp-linux-vm:latest";
pub const CONTAINER_NAME: &str = "vzrmcp-linux-vm";
pub const BRIDGE_PORT: u16 = 9223;
pub const DEFAULT_DNS: &str = "1.1.1.1";
pub const WORKSPACE_MOUNT: &str = "/workspace";
pub const DEFAULT_CPUS: u32 = 2;
pub const DEFAULT_MEMORY_MB: u64 = 2048;
pub const DEFAULT_TIMEOUT_S: u64 = 30;
pub const MAX_TIMEOUT_S: u64 = 120;
pub const MAX_OUTPUT_BYTES: usize = 24_000;
pub const MAX_FILE_BYTES: usize = 200_000;
pub const HISTORY_LIMIT: usize = 8;
pub const DEFAULT_IDLE_TIMEOUT_S: u64 = 1200;
pub const DEFAULT_CONTROL_TTL_S: u64 = 120;
pub const PREBUILT_IMAGE_TAR: &str = "linux-vm-image.tar";

const DOCKERFILE: &str = include_str!("../assets/linux_vm/Dockerfile");
const BRIDGE_PY: &str = include_str!("../assets/linux_vm/browser_bridge.py");

pub const TOOL_NAMES: &[&str] = &[
    "vm_status",
    "vm_start",
    "vm_stop",
    "vm_exec",
    "vm_read_file",
    "vm_write_file",
    "vm_edit_file",
    "vm_delete_file",
    "vm_list_files",
    "browser_open",
    "browser_read",
    "browser_elements",
    "browser_click",
    "browser_type",
    "browser_scroll",
    "browser_back",
    "browser_eval",
];

#[derive(Clone, Debug)]
struct HistoryEntry {
    at: f64,
    source: String,
    command: String,
    exit_code: Option<i32>,
    duration_ms: u64,
    timed_out: bool,
    ok: bool,
    output: String,
}

#[derive(Clone, Debug)]
enum Activity {
    Idle,
    BuildingImage { log: PathBuf },
    Starting,
    Failed { message: String },
}

pub struct LinuxVmHost {
    vm_dir: PathBuf,
    workspace: PathBuf,
    bridge_port: u16,
    container_bin: Mutex<Option<PathBuf>>,
    explicit_container_bin: bool,
    activity: Mutex<Activity>,
    history: Mutex<Vec<HistoryEntry>>,
    screen: Mutex<Option<(Vec<u8>, Instant)>>,
    /// Milliseconds timestamp of the last screen-changing browser action, so
    /// clients polling the preview card only refetch the screenshot when the
    /// page could have changed.
    screen_rev: Mutex<u64>,
    cpus: u32,
    memory_mb: u64,
    idle_timeout_s: u64,
    control_ttl_s: u64,
    last_activity: Mutex<Instant>,
    /// Resized/transcoded preview variants (JPEG/PNG) keyed by size/format.
    screen_variants: Mutex<BTreeMap<String, (Vec<u8>, Instant, &'static str)>>,
    control: Mutex<Option<(String, Instant)>>,
    /// Short-TTL caches to avoid spawning multiple `container` CLIs per poll.
    running_cache: Mutex<Option<(bool, Instant)>>,
    image_cache: Mutex<Option<(bool, Instant)>>,
    lifecycle_lock: Mutex<()>,
    screen_fetch_lock: Mutex<()>,
    build_generation: AtomicU64,
    on_change: Mutex<Option<Arc<dyn Fn(&str) + Send + Sync>>>,
}

impl LinuxVmHost {
    pub fn new() -> Self {
        Self::with_options(default_vm_dir(), env_port(), None)
    }

    pub fn with_options(vm_dir: PathBuf, bridge_port: u16, container_bin: Option<PathBuf>) -> Self {
        let workspace = vm_dir.join("workspace");
        let cpus = env_u64("VZRMCP_VM_CPUS").map(|v| v.clamp(1, 8) as u32).unwrap_or(DEFAULT_CPUS);
        let memory_mb = env_u64("VZRMCP_VM_MEMORY_MB").map(|v| v.clamp(256, 16_384)).unwrap_or(DEFAULT_MEMORY_MB);
        let idle_timeout_s = env_u64("VZRMCP_VM_IDLE_SECS").unwrap_or(DEFAULT_IDLE_TIMEOUT_S);
        let control_ttl_s = env_u64("VZRMCP_VM_CONTROL_TTL").unwrap_or(DEFAULT_CONTROL_TTL_S).clamp(15, 600);
        let explicit = container_bin.is_some();
        let resolved_bin = container_bin.or_else(find_container_bin);
        let host = Self {
            vm_dir,
            workspace,
            bridge_port,
            container_bin: Mutex::new(resolved_bin),
            explicit_container_bin: explicit,
            activity: Mutex::new(Activity::Idle),
            history: Mutex::new(Vec::new()),
            screen: Mutex::new(None),
            screen_rev: Mutex::new(0),
            cpus,
            memory_mb,
            idle_timeout_s,
            control_ttl_s,
            last_activity: Mutex::new(Instant::now()),
            screen_variants: Mutex::new(BTreeMap::new()),
            control: Mutex::new(None),
            running_cache: Mutex::new(None),
            image_cache: Mutex::new(None),
            lifecycle_lock: Mutex::new(()),
            screen_fetch_lock: Mutex::new(()),
            build_generation: AtomicU64::new(0),
            on_change: Mutex::new(None),
        };
        let loaded = host.load_history();
        *lock_unpoison(&host.history) = loaded;
        host
    }

    pub fn set_on_change(&self, cb: Arc<dyn Fn(&str) + Send + Sync>) {
        *lock_unpoison(&self.on_change) = Some(cb);
    }

    fn emit_change(&self, kind: &str) {
        if let Some(cb) = lock_unpoison(&self.on_change).clone() {
            cb(kind);
        }
    }

    /// Background reaper that stops an idle VM without requiring UI polls.
    /// Sleeps 30s at a time and spawns ZERO subprocesses until idle_timeout_s elapses.
    pub fn start_idle_reaper(self: &Arc<Self>) {
        if self.idle_timeout_s == 0 {
            return;
        }
        let weak = Arc::downgrade(self);
        let _ = thread::Builder::new().name("vm-idle-reaper".into()).spawn(move || {
            loop {
                thread::sleep(Duration::from_secs(30));
                let Some(host) = weak.upgrade() else { break };
                if lock_unpoison(&host.last_activity).elapsed() >= Duration::from_secs(host.idle_timeout_s) {
                    if host.container_running_cached() {
                        host.stop_for_idle();
                    }
                }
            }
        });
    }

    fn invalidate_container_caches(&self) {
        *lock_unpoison(&self.running_cache) = None;
        *lock_unpoison(&self.image_cache) = None;
    }

    fn history_path(&self) -> PathBuf {
        self.vm_dir.join("history.json")
    }

    fn audit_path(&self) -> PathBuf {
        self.vm_dir.join("audit.jsonl")
    }

    fn touch(&self) {
        *lock_unpoison(&self.last_activity) = Instant::now();
    }

    fn stop_for_idle(&self) {
        let _guard = lock_unpoison(&self.lifecycle_lock);
        if self.idle_timeout_s == 0 || !self.container_running_uncached() {
            return;
        }
        if lock_unpoison(&self.last_activity).elapsed() < Duration::from_secs(self.idle_timeout_s) {
            return;
        }
        if let Ok(bin) = self.container() {
            let _ = Command::new(&bin)
                .args(["stop", CONTAINER_NAME])
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status();
        }
        *lock_unpoison(&self.screen) = None;
        lock_unpoison(&self.screen_variants).clear();
        *lock_unpoison(&self.activity) = Activity::Idle;
        self.invalidate_container_caches();
        self.append_audit(
            "lifecycle",
            "auto-stop idle",
            None,
            0,
            false,
            true,
            &format!("Stopped the Linux VM after {}s without activity.", self.idle_timeout_s),
        );
        self.touch();
        self.emit_change("vm");
    }

    #[allow(clippy::too_many_arguments)]
    fn append_audit(&self, source: &str, command: &str, exit_code: Option<i32>, duration_ms: u64,
                    timed_out: bool, ok: bool, detail: &str) {
        let _ = fs::create_dir_all(&self.vm_dir);
        let path = self.audit_path();
        if let Ok(meta) = fs::metadata(&path) {
            if meta.len() > MAX_AUDIT_BYTES {
                let backup = self.vm_dir.join("audit.jsonl.1");
                let _ = fs::rename(&path, &backup);
            }
        }
        let entry = JsonValue::object(vec![
            ("at", JsonValue::Number(now_secs())),
            ("source", JsonValue::String(source.to_string())),
            ("command", JsonValue::String(truncate_chars(command, 400))),
            ("exit_code", exit_code.map(|c| JsonValue::Number(c as f64)).unwrap_or(JsonValue::Null)),
            ("duration_ms", JsonValue::Number(duration_ms as f64)),
            ("timed_out", JsonValue::Bool(timed_out)),
            ("ok", JsonValue::Bool(ok)),
            ("detail", JsonValue::String(truncate_chars(detail, 500))),
        ]);
        if let Ok(mut file) = OpenOptions::new().create(true).append(true).open(&path) {
            let _ = writeln!(file, "{}", entry.to_json_string());
        }
    }

    pub fn audit_lifecycle(&self, event: &str, ok: bool, detail: &str) {
        self.append_audit("lifecycle", event, None, 0, false, ok, detail);
    }

    fn bump_screen(&self) {
        *lock_unpoison(&self.screen) = None;
        lock_unpoison(&self.screen_variants).clear();
        *lock_unpoison(&self.screen_rev) = now_millis();
        self.touch();
        self.emit_change("vm_screen");
    }

    /// Recent commands survive a bridge restart so the VM page and Vezir's
    /// preview card still show what the machine last did.
    fn load_history(&self) -> Vec<HistoryEntry> {
        let Ok(text) = fs::read_to_string(self.history_path()) else { return Vec::new() };
        let Ok(JsonValue::Array(items)) = json::parse(&text) else { return Vec::new() };
        items
            .into_iter()
            .filter_map(|it| {
                let source = it.get("source")?.as_str()?.to_string();
                let command = it.get("command")?.as_str()?.to_string();
                Some(HistoryEntry {
                    at: it.get("at").and_then(|v| v.as_f64()).unwrap_or(0.0),
                    source,
                    command,
                    exit_code: it.get("exit_code").and_then(|v| v.as_i64()).map(|v| v as i32),
                    duration_ms: it.get("duration_ms").and_then(|v| v.as_u64()).unwrap_or(0),
                    timed_out: it.get("timed_out").and_then(|v| v.as_bool()).unwrap_or(false),
                    ok: it.get("ok").and_then(|v| v.as_bool()).unwrap_or(true),
                    output: it.get("output").and_then(|v| v.as_str()).unwrap_or("").to_string(),
                })
            })
            .take(HISTORY_LIMIT)
            .collect()
    }

    fn save_history(&self, entries: &[HistoryEntry]) {
        let items: Vec<JsonValue> = entries
            .iter()
            .map(|e| {
                JsonValue::object(vec![
                    ("at", JsonValue::Number(e.at)),
                    ("source", JsonValue::String(e.source.clone())),
                    ("command", JsonValue::String(e.command.clone())),
                    ("exit_code", e.exit_code.map(|c| JsonValue::Number(c as f64)).unwrap_or(JsonValue::Null)),
                    ("duration_ms", JsonValue::Number(e.duration_ms as f64)),
                    ("timed_out", JsonValue::Bool(e.timed_out)),
                    ("ok", JsonValue::Bool(e.ok)),
                    ("output", JsonValue::String(e.output.clone())),
                ])
            })
            .collect();
        let _ = fs::create_dir_all(&self.vm_dir);
        let _ = fs::write(self.history_path(), JsonValue::Array(items).to_json_string());
    }

    fn container_path(&self) -> Option<PathBuf> {
        let mut guard = lock_unpoison(&self.container_bin);
        if guard.is_none() && !self.explicit_container_bin {
            *guard = find_container_bin();
        }
        guard.clone()
    }

    fn container(&self) -> Result<PathBuf, String> {
        self.container_path()
            .ok_or_else(|| "Apple container CLI not found. Install it with: brew install container".to_string())
    }

    // MARK: - Container queries (cached to avoid idle subprocess storms)

    fn container_running_uncached(&self) -> bool {
        let Some(bin) = self.container_path() else { return false };
        let Ok(out) = Command::new(&bin).args(["list", "--format", "json"]).output() else { return false };
        let running = if out.status.success() {
            let text = String::from_utf8_lossy(&out.stdout);
            match json::parse(&text) {
                Ok(JsonValue::Array(items)) => items.iter().any(|it| {
                    it.get("configuration")
                        .and_then(|c| c.get("id"))
                        .and_then(|v| v.as_str())
                        .or_else(|| it.get("id").and_then(|v| v.as_str()))
                        .map(|id| id == CONTAINER_NAME)
                        .unwrap_or(false)
                }),
                _ => false,
            }
        } else {
            false
        };
        *lock_unpoison(&self.running_cache) = Some((running, Instant::now()));
        running
    }

    fn container_running_cached(&self) -> bool {
        if let Some((running, at)) = *lock_unpoison(&self.running_cache) {
            if at.elapsed() < CONTAINER_RUNNING_CACHE_TTL {
                return running;
            }
        }
        self.container_running_uncached()
    }

    fn container_running(&self) -> bool {
        self.container_running_cached()
    }

    fn image_present_uncached(&self) -> bool {
        let Some(bin) = self.container_path() else { return false };
        let Ok(out) = Command::new(&bin).args(["image", "list", "--format", "json"]).output() else { return false };
        let present = if out.status.success() {
            let text = String::from_utf8_lossy(&out.stdout);
            match json::parse(&text) {
                Ok(JsonValue::Array(items)) => items.iter().any(|it| {
                    let configured = it
                        .get("configuration")
                        .map(|c| {
                            format!(
                                "{} {}",
                                c.get("name").and_then(|v| v.as_str()).unwrap_or(""),
                                c.get("reference").and_then(|v| v.as_str()).unwrap_or("")
                            )
                        })
                        .unwrap_or_default();
                    configured.contains("vzrmcp-linux-vm")
                }),
                _ => false,
            }
        } else {
            false
        };
        *lock_unpoison(&self.image_cache) = Some((present, Instant::now()));
        present
    }

    fn image_present(&self) -> bool {
        if let Some((present, at)) = *lock_unpoison(&self.image_cache) {
            if at.elapsed() < IMAGE_PRESENT_CACHE_TTL {
                return present;
            }
        }
        self.image_present_uncached()
    }

    /// `GET /health` on the browser bridge (loopback only).
    fn bridge_health(&self) -> Option<JsonValue> {
        let (head, body) = http_get(self.bridge_port, "/health", 350, 900).ok()?;
        if !head.contains(" 200 ") {
            return None;
        }
        json::parse(&String::from_utf8_lossy(&body)).ok()
    }

    // MARK: - Status

    pub fn status_json(&self) -> JsonValue {
        let mut running = self.container_running_cached();
        if running
            && self.idle_timeout_s > 0
            && lock_unpoison(&self.last_activity).elapsed() >= Duration::from_secs(self.idle_timeout_s)
        {
            self.stop_for_idle();
            running = self.container_running_cached();
        }
        let health = if running { self.bridge_health() } else { None };
        let browser_ready = health
            .as_ref()
            .and_then(|h| h.get("ready").and_then(|v| v.as_bool()))
            .unwrap_or(health.is_some());
        let browser_busy = health
            .as_ref()
            .and_then(|h| h.get("busy").and_then(|v| v.as_bool()))
            .unwrap_or(false);
        let activity = lock_unpoison(&self.activity).clone();
        // A running container already proves the image is present; skip the
        // extra `container image list` process on every status poll.
        let image_present = running || self.image_present();

        let (state, detail, build_log_tail) = match &activity {
            Activity::BuildingImage { log } if !running => (
                "building_image",
                "Building the Linux VM image (Python 3.12 + Chromium) — one time, a few minutes.".to_string(),
                tail_file(log, 6),
            ),
            Activity::Starting if !running => (
                "starting",
                "The Linux VM is booting; its browser and shell come up in a few seconds.".to_string(),
                String::new(),
            ),
            Activity::Failed { message } if !running => ("error", message.clone(), String::new()),
            _ => {
                if running {
                    if browser_ready {
                        ("running", "Linux VM is up — Chromium and the shell are ready.".to_string(), String::new())
                    } else {
                        ("starting", "The Linux VM is booting; its browser and shell come up in a few seconds.".to_string(), String::new())
                    }
                } else if image_present {
                    ("stopped", "Stopped. The /workspace files stay on this Mac.".to_string(), String::new())
                } else {
                    ("not_created", "No Linux VM yet. Start it to build its image (one time, a few minutes).".to_string(), String::new())
                }
            }
        };

        let browser_url = health
            .as_ref()
            .and_then(|h| h.get("url"))
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let browser_title = health
            .as_ref()
            .and_then(|h| h.get("title"))
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let screen_available = running && browser_ready;
        let resolved_bin = self.container_path();
        let bin_present = resolved_bin.is_some();

        let history: Vec<JsonValue> = {
            let h = lock_unpoison(&self.history);
            h.iter()
                .rev()
                .map(|e| {
                    JsonValue::object(vec![
                        ("at", JsonValue::Number(e.at)),
                        ("source", JsonValue::String(e.source.clone())),
                        ("command", JsonValue::String(e.command.clone())),
                        ("exit_code", e.exit_code.map(|c| JsonValue::Number(c as f64)).unwrap_or(JsonValue::Null)),
                        ("duration_ms", JsonValue::Number(e.duration_ms as f64)),
                        ("timed_out", JsonValue::Bool(e.timed_out)),
                        ("ok", JsonValue::Bool(e.ok)),
                        ("output", JsonValue::String(e.output.clone())),
                    ])
                })
                .collect()
        };

        let machine = JsonValue::object(vec![
            ("name", JsonValue::String("Linux VM".into())),
            ("container", JsonValue::String(CONTAINER_NAME.into())),
            ("state", JsonValue::String(state.into())),
            ("detail", JsonValue::String(detail)),
            ("build_log_tail", JsonValue::String(build_log_tail)),
            ("os", JsonValue::String("Linux arm64 · Debian (Python 3.12)".into())),
            ("runtime", JsonValue::String("Apple container".into())),
            ("image", JsonValue::String(IMAGE_TAG.into())),
            ("cpus", JsonValue::Number(self.cpus as f64)),
            ("memory_mb", JsonValue::Number(self.memory_mb as f64)),
            ("browser", JsonValue::String("Chromium headless · Playwright".into())),
            ("browser_ready", JsonValue::Bool(browser_ready)),
            ("browser_busy", JsonValue::Bool(browser_busy)),
            ("browser_url", JsonValue::String(browser_url)),
            ("browser_title", JsonValue::String(browser_title)),
            ("screen_available", JsonValue::Bool(screen_available)),
            ("screen_rev", JsonValue::Number(*lock_unpoison(&self.screen_rev) as f64)),
            ("workspace_path", JsonValue::String(WORKSPACE_MOUNT.into())),
            ("workspace_host", JsonValue::String(self.workspace.display().to_string())),
            ("history", JsonValue::Array(history)),
            ("idle_timeout_s", JsonValue::Number(self.idle_timeout_s as f64)),
            ("control_ttl_s", JsonValue::Number(self.control_ttl_s as f64)),
        ]);

        JsonValue::object(vec![
            ("ok", JsonValue::Bool(true)),
            ("backend", JsonValue::String("apple-container".into())),
            (
                "runtime",
                JsonValue::object(vec![
                    ("available", JsonValue::Bool(bin_present)),
                    (
                        "container_bin",
                        resolved_bin
                            .as_ref()
                            .map(|p| JsonValue::String(p.display().to_string()))
                            .unwrap_or(JsonValue::Null),
                    ),
                    ("image", JsonValue::String(IMAGE_TAG.into())),
                    ("image_present", JsonValue::Bool(image_present)),
                    ("bridge_port", JsonValue::Number(self.bridge_port as f64)),
                ]),
            ),
            ("machine", machine),
            (
                "tools",
                JsonValue::Array(TOOL_NAMES.iter().map(|t| JsonValue::String((*t).into())).collect()),
            ),
            (
                "policy",
                JsonValue::object(vec![
                    ("classification", JsonValue::String("workspace-sandbox".into())),
                    ("workspace_path", JsonValue::String(WORKSPACE_MOUNT.into())),
                    ("reserved_paths", JsonValue::Array(vec![JsonValue::String(".vzrmcp".into())])),
                    ("audit_log", JsonValue::String(self.audit_path().display().to_string())),
                    (
                        "tool_classes",
                        JsonValue::object(vec![
                            ("vm_status", JsonValue::String("read".into())),
                            ("vm_start", JsonValue::String("lifecycle".into())),
                            ("vm_stop", JsonValue::String("lifecycle".into())),
                            ("vm_exec", JsonValue::String("execute".into())),
                            ("vm_read_file", JsonValue::String("read".into())),
                            ("vm_write_file", JsonValue::String("workspace-write".into())),
                            ("vm_edit_file", JsonValue::String("workspace-write".into())),
                            ("vm_delete_file", JsonValue::String("workspace-delete".into())),
                            ("vm_list_files", JsonValue::String("read".into())),
                            ("browser_open", JsonValue::String("network".into())),
                            ("browser_read", JsonValue::String("read".into())),
                            ("browser_elements", JsonValue::String("read".into())),
                            ("browser_click", JsonValue::String("interactive-write".into())),
                            ("browser_type", JsonValue::String("interactive-write".into())),
                            ("browser_scroll", JsonValue::String("read".into())),
                            ("browser_back", JsonValue::String("network".into())),
                            ("browser_eval", JsonValue::String("code-eval".into())),
                            ("vm_task", JsonValue::String("composite".into())),
                        ]),
                    ),
                ]),
            ),
            (
                "hint",
                JsonValue::String(format!(
                    "Linux VM in an Apple container: Python 3.12 shell + headless Chromium, /workspace shared with {}, browser bridge on 127.0.0.1:{}.",
                    self.workspace.display(),
                    self.bridge_port
                )),
            ),
        ])
    }

    // MARK: - Start / stop

    pub fn start(self: &Arc<Self>) -> JsonValue {
        let _guard = lock_unpoison(&self.lifecycle_lock);
        if let Err(message) = self.container() {
            let mut status = self.status_json();
            attach(&mut status, "action", JsonValue::String("start".into()));
            attach(&mut status, "error", JsonValue::String(message));
            return status;
        }
        if self.container_running_uncached() {
            let mut status = self.status_json();
            attach(&mut status, "action", JsonValue::String("start".into()));
            attach(&mut status, "already", JsonValue::Bool(true));
            attach(&mut status, "message", JsonValue::String("The Linux VM is already running.".into()));
            return status;
        }
        match &*lock_unpoison(&self.activity) {
            Activity::BuildingImage { .. } => {
                let mut status = self.status_json();
                attach(&mut status, "action", JsonValue::String("start".into()));
                attach(&mut status, "already", JsonValue::Bool(true));
                attach(&mut status, "message", JsonValue::String("The Linux VM image is still building.".into()));
                return status;
            }
            Activity::Starting => {
                let mut status = self.status_json();
                attach(&mut status, "action", JsonValue::String("start".into()));
                attach(&mut status, "already", JsonValue::Bool(true));
                attach(&mut status, "message", JsonValue::String("The Linux VM is already starting.".into()));
                return status;
            }
            _ => {}
        }

        if let Err(e) = self.prepare_files() {
            let message = format!("Couldn't prepare the Linux VM folder: {e}");
            *lock_unpoison(&self.activity) = Activity::Failed { message: message.clone() };
            let mut status = self.status_json();
            attach(&mut status, "action", JsonValue::String("start".into()));
            attach(&mut status, "error", JsonValue::String(message));
            return status;
        }

        if !self.image_present_uncached() {
            let log = self.vm_dir.join("image-build.log");
            let gen = self.build_generation.fetch_add(1, Ordering::SeqCst) + 1;
            *lock_unpoison(&self.activity) = Activity::BuildingImage { log: log.clone() };
            let host = Arc::clone(self);
            thread::spawn(move || host.build_image_then_launch(&log, gen));
            self.emit_change("vm");
            let mut status = self.status_json();
            attach(&mut status, "action", JsonValue::String("start".into()));
            attach(&mut status, "message", JsonValue::String(
                "Building the Linux VM image (Python 3.12 + Chromium) — one time, a few minutes. Poll vm_status until state is running.".into(),
            ));
            return status;
        }

        let gen = self.build_generation.fetch_add(1, Ordering::SeqCst) + 1;
        *lock_unpoison(&self.activity) = Activity::Starting;
        let host = Arc::clone(self);
        thread::spawn(move || host.launch_in_background(gen));
        self.emit_change("vm");
        let mut status = self.status_json();
        attach(&mut status, "action", JsonValue::String("start".into()));
        attach(&mut status, "message", JsonValue::String(
            "Linux VM is booting. Poll vm_status until state is running.".into(),
        ));
        status
    }

    pub fn stop(&self) -> JsonValue {
        let _guard = lock_unpoison(&self.lifecycle_lock);
        // Cancel any in-flight image build or launch so it will not stay running after stop().
        self.build_generation.fetch_add(1, Ordering::SeqCst);
        let was_running = self.container_running_uncached();
        self.cleanup_container();
        let message = if was_running {
            "Linux VM stopped. The /workspace files stay on this Mac.".to_string()
        } else {
            "The Linux VM is not running.".to_string()
        };
        *lock_unpoison(&self.activity) = Activity::Idle;
        *lock_unpoison(&self.screen) = None;
        lock_unpoison(&self.screen_variants).clear();
        *lock_unpoison(&self.control) = None;
        self.invalidate_container_caches();
        self.emit_change("vm");
        let mut status = self.status_json();
        attach(&mut status, "action", JsonValue::String("stop".into()));
        attach(&mut status, "message", JsonValue::String(message));
        status
    }

    fn prepare_files(&self) -> Result<(), String> {
        fs::create_dir_all(&self.workspace).map_err(|e| e.to_string())?;
        let hidden = self.workspace.join(".vzrmcp");
        fs::create_dir_all(&hidden).map_err(|e| e.to_string())?;
        fs::write(hidden.join("browser_bridge.py"), BRIDGE_PY).map_err(|e| e.to_string())?;
        fs::write(self.vm_dir.join("Dockerfile"), DOCKERFILE).map_err(|e| e.to_string())?;
        Ok(())
    }

    fn cleanup_container(&self) {
        if let Ok(bin) = self.container() {
            let _ = Command::new(&bin)
                .args(["stop", CONTAINER_NAME])
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status();
            let _ = Command::new(&bin)
                .args(["delete", "--force", CONTAINER_NAME])
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status();
        }
    }

    fn launch_in_background(self: &Arc<Self>, generation: u64) {
        if self.build_generation.load(Ordering::SeqCst) != generation {
            self.invalidate_container_caches();
            return;
        }
        let result = self.launch_with_retry(generation);
        let _guard = lock_unpoison(&self.lifecycle_lock);
        if self.build_generation.load(Ordering::SeqCst) != generation {
            if result.is_ok() {
                self.cleanup_container();
            }
            self.invalidate_container_caches();
            return;
        }
        match result {
            Ok(()) => {
                *lock_unpoison(&self.activity) = Activity::Idle;
                self.invalidate_container_caches();
                self.touch();
            }
            Err(message) => {
                *lock_unpoison(&self.activity) = Activity::Failed { message };
                self.invalidate_container_caches();
            }
        }
        self.emit_change("vm");
    }

    fn build_image_then_launch(self: &Arc<Self>, log: &Path, generation: u64) {
        // Prefer a prebuilt OCI image tar (bundled/prefetched) over a network build.
        let from_prebuilt = self.load_prebuilt_image(log);
        if from_prebuilt {
            self.audit_lifecycle("vm.image.load", true, &format!("Loaded prebuilt image from {}", self.image_tar_path().display()));
        } else if let Err(message) = self.build_image(log) {
            if self.build_generation.load(Ordering::SeqCst) == generation {
                *lock_unpoison(&self.activity) = Activity::Failed { message };
                self.emit_change("vm");
            }
            self.invalidate_container_caches();
            return;
        }
        if self.build_generation.load(Ordering::SeqCst) != generation {
            self.invalidate_container_caches();
            return;
        }
        if !from_prebuilt {
            // Give Apple container a moment to commit the freshly built snapshot before booting.
            thread::sleep(Duration::from_millis(1200));
            if self.build_generation.load(Ordering::SeqCst) != generation {
                self.invalidate_container_caches();
                return;
            }
        }
        {
            let _guard = lock_unpoison(&self.lifecycle_lock);
            if self.build_generation.load(Ordering::SeqCst) != generation {
                self.invalidate_container_caches();
                return;
            }
            *lock_unpoison(&self.activity) = Activity::Starting;
            self.invalidate_container_caches();
        }
        self.emit_change("vm");
        self.launch_in_background(generation);
    }

    fn build_image(&self, log: &Path) -> Result<(), String> {
        let bin = self.container()?;
        let mut cmd = Command::new(&bin);
        cmd.args([
            "build",
            "--dns",
            DEFAULT_DNS,
            "--platform",
            "linux/arm64",
            "-t",
            IMAGE_TAG,
            "-f",
        ])
        .arg(self.vm_dir.join("Dockerfile"))
        .arg(&self.vm_dir)
        .stdin(Stdio::null());
        if let Ok(f) = OpenOptions::new().create(true).write(true).truncate(true).open(log) {
            if let Ok(clone) = f.try_clone() {
                cmd.stdout(Stdio::from(f)).stderr(Stdio::from(clone));
            } else {
                cmd.stdout(Stdio::from(f)).stderr(Stdio::null());
            }
        } else {
            cmd.stdout(Stdio::null()).stderr(Stdio::null());
        }
        let status = cmd.status().map_err(|e| format!("Couldn't run container build: {e}"))?;
        if status.success() {
            Ok(())
        } else {
            let tail = tail_file(log, 4);
            Err(if tail.is_empty() {
                format!("Building the Linux VM image failed (exit {}).", status.code().unwrap_or(-1))
            } else {
                format!("Building the Linux VM image failed: {tail}")
            })
        }
    }

    fn launch_with_retry(&self, generation: u64) -> Result<(), String> {
        match self.launch() {
            Ok(()) => Ok(()),
            Err(first_err) if is_transient_launch_error(&first_err) => {
                if self.build_generation.load(Ordering::SeqCst) != generation {
                    return Err(first_err);
                }
                thread::sleep(Duration::from_secs(2));
                if self.build_generation.load(Ordering::SeqCst) != generation {
                    return Err(first_err);
                }
                if let Ok(bin) = self.container() {
                    let _ = Command::new(&bin)
                        .args(["delete", "--force", CONTAINER_NAME])
                        .stdout(Stdio::null())
                        .stderr(Stdio::null())
                        .status();
                }
                self.launch()
            }
            Err(err) => Err(err),
        }
    }

    fn launch(&self) -> Result<(), String> {
        let bin = self.container()?;
        // Clear any stale or half-bootstrapped container with the same name.
        self.cleanup_container();
        let mount = format!("type=bind,source={},target={}", self.workspace.display(), WORKSPACE_MOUNT);
        let publish = format!("127.0.0.1:{}:{}", self.bridge_port, self.bridge_port);
        let cpus = self.cpus.to_string();
        let mem = format!("{}M", self.memory_mb);
        let out = Command::new(&bin)
            .args([
                "run", "-d", "--rm", "--platform", "linux/arm64", "--name", CONTAINER_NAME, "-c", &cpus,
                "-m", &mem, "-p", &publish, "--dns", DEFAULT_DNS, "--progress", "none",
                "--mount", &mount, IMAGE_TAG,
                "python3", "/workspace/.vzrmcp/browser_bridge.py",
            ])
            .output()
            .map_err(|e| format!("Couldn't run the Apple container CLI: {e}"))?;
        if out.status.success() {
            return Ok(());
        }
        let stderr = String::from_utf8_lossy(&out.stderr);
        let stdout = String::from_utf8_lossy(&out.stdout);
        let message = extract_container_error(&stderr, &stdout, out.status.code());
        Err(format!("Linux VM failed to start: {message}"))
    }

    // MARK: - History

    #[allow(clippy::too_many_arguments)]
    fn record(&self, source: &str, command: &str, exit_code: Option<i32>, duration_ms: u64, timed_out: bool, ok: bool, output: &str) {
        self.append_audit(source, command, exit_code, duration_ms, timed_out, ok, output);
        self.touch();
        let snapshot = {
            let mut h = lock_unpoison(&self.history);
            h.insert(
                0,
                HistoryEntry {
                    at: now_secs(),
                    source: source.to_string(),
                    command: truncate_chars(command, 300),
                    exit_code,
                    duration_ms,
                    timed_out,
                    ok,
                    output: truncate_chars(output, 500),
                },
            );
            h.truncate(HISTORY_LIMIT);
            h.clone()
        };
        self.save_history(&snapshot);
        self.emit_change("vm");
    }

    // MARK: - Shell

    pub fn exec(&self, args: &JsonValue) -> JsonValue {
        let command = args.get("command").and_then(|v| v.as_str()).unwrap_or("").trim().to_string();
        if command.is_empty() {
            return error("command is required");
        }
        if !self.container_running() {
            return error("The Linux VM is not running. Call vm_start first.");
        }
        if command.contains(".vzrmcp") {
            self.record("shell", &command, None, 0, false, false, "Reserved path blocked");
            return error("The .vzrmcp helper folder is reserved for vzrmcp; run commands outside it.");
        }
        self.touch();
        let timeout_s = args
            .get("timeout_s")
            .and_then(|v| v.as_u64())
            .unwrap_or(DEFAULT_TIMEOUT_S)
            .clamp(1, MAX_TIMEOUT_S);
        let cwd = match args.get("cwd").and_then(|v| v.as_str()).map(|s| s.trim()).filter(|s| !s.is_empty()) {
            Some(raw) => match safe_rel_path(raw) {
                Ok(rel) => format!("{}/{}", WORKSPACE_MOUNT, rel.display()),
                Err(e) => return error(&e),
            },
            None => WORKSPACE_MOUNT.to_string(),
        };
        let bin = match self.container() {
            Ok(b) => b.to_path_buf(),
            Err(e) => return error(&e),
        };
        let mut cmd = Command::new(&bin);
        cmd.args(["exec", "-w", &cwd, CONTAINER_NAME, "sh", "-lc", &command]);
        match run_with_timeout(cmd, Duration::from_secs(timeout_s)) {
            Ok(run) => {
                let stdout = String::from_utf8_lossy(&run.stdout);
                let stderr = String::from_utf8_lossy(&run.stderr);
                let (stdout, out_trunc) = truncate_output(&stdout, MAX_OUTPUT_BYTES);
                let (stderr, err_trunc) = truncate_output(&stderr, MAX_OUTPUT_BYTES);
                let success = !run.timed_out && run.exit_code == Some(0);
                let preview = if !stdout.trim().is_empty() { stdout.trim().to_string() } else { stderr.trim().to_string() };
                self.record("shell", &command, run.exit_code, run.duration_ms, run.timed_out, success, &preview);
                JsonValue::object(vec![
                    ("ok", JsonValue::Bool(true)),
                    ("success", JsonValue::Bool(success)),
                    ("exit_code", run.exit_code.map(|c| JsonValue::Number(c as f64)).unwrap_or(JsonValue::Null)),
                    ("timed_out", JsonValue::Bool(run.timed_out)),
                    ("duration_ms", JsonValue::Number(run.duration_ms as f64)),
                    ("stdout", JsonValue::String(stdout)),
                    ("stderr", JsonValue::String(stderr)),
                    ("truncated", JsonValue::Bool(out_trunc || err_trunc)),
                    ("cwd", JsonValue::String(cwd)),
                ])
            }
            Err(e) => {
                self.record("shell", &command, None, 0, false, false, &e);
                error(&e)
            }
        }
    }

    // MARK: - Workspace files (symlink-safe containment)

    /// Resolves `rel` under `self.workspace` while rejecting any symlink component
    /// or canonical escape outside `/workspace` (or into `.vzrmcp`).
    fn resolve_workspace_path(&self, rel: &Path, create_parents: bool) -> Result<PathBuf, String> {
        if reserved_rel(rel) {
            return Err("The .vzrmcp helper folder is reserved for vzrmcp.".to_string());
        }
        if create_parents {
            fs::create_dir_all(&self.workspace).map_err(|e| format!("Couldn't create /workspace: {e}"))?;
        }
        let canon_root = fs::canonicalize(&self.workspace)
            .map_err(|e| format!("Workspace unavailable: {e}"))?;

        let mut cursor = canon_root.clone();
        let components: Vec<_> = rel.components().collect();
        for (idx, comp) in components.iter().enumerate() {
            let is_last = idx + 1 == components.len();
            cursor.push(comp);
            match fs::symlink_metadata(&cursor) {
                Ok(meta) => {
                    if meta.file_type().is_symlink() {
                        return Err("Symlinks inside /workspace cannot be accessed from the host.".to_string());
                    }
                    let canon = fs::canonicalize(&cursor)
                        .map_err(|e| format!("Invalid workspace path: {e}"))?;
                    if !canon.starts_with(&canon_root) {
                        return Err("Path escapes /workspace.".to_string());
                    }
                    if let Ok(inner) = canon.strip_prefix(&canon_root) {
                        if reserved_rel(inner) {
                            return Err("The .vzrmcp helper folder is reserved for vzrmcp.".to_string());
                        }
                    }
                }
                Err(_) if create_parents && !is_last => {
                    fs::create_dir(&cursor).map_err(|e| format!("Couldn't create the folder: {e}"))?;
                }
                Err(_) => {
                    // File does not exist yet (valid for write_file; read_file will return NotFound).
                    break;
                }
            }
        }
        Ok(self.workspace.join(rel))
    }

    pub fn write_file(&self, args: &JsonValue) -> JsonValue {
        let raw_path = args.get("path").and_then(|v| v.as_str()).unwrap_or("");
        let rel = match safe_rel_path(raw_path) {
            Ok(p) if !p.as_os_str().is_empty() => p,
            Ok(_) => return error("path is required"),
            Err(e) => return error(&e),
        };
        let content = args.get("content").and_then(|v| v.as_str()).unwrap_or("");
        if content.len() > MAX_FILE_BYTES {
            return error("content is larger than 200 KB; write less at a time");
        }
        let target = match self.resolve_workspace_path(&rel, true) {
            Ok(p) => p,
            Err(e) => return error(&e),
        };
        match fs::write(&target, content) {
            Ok(()) => {
                self.record("write_file", &format!("/workspace/{} · {} bytes", rel.display(), content.len()), None, 0, false, true, "");
                JsonValue::object(vec![
                    ("ok", JsonValue::Bool(true)),
                    ("path", JsonValue::String(format!("{}/{}", WORKSPACE_MOUNT, rel.display()))),
                    ("bytes", JsonValue::Number(content.len() as f64)),
                ])
            }
            Err(e) => error(&format!("Couldn't write the file: {e}")),
        }
    }

    pub fn read_file(&self, args: &JsonValue) -> JsonValue {
        let raw_path = args.get("path").and_then(|v| v.as_str()).unwrap_or("");
        let rel = match safe_rel_path(raw_path) {
            Ok(p) if !p.as_os_str().is_empty() => p,
            Ok(_) => return error("path is required"),
            Err(e) => return error(&e),
        };
        let target = match self.resolve_workspace_path(&rel, false) {
            Ok(p) => p,
            Err(e) => return error(&e),
        };
        match fs::read(&target) {
            Ok(bytes) => {
                let truncated = bytes.len() > MAX_FILE_BYTES;
                let slice = &bytes[..bytes.len().min(MAX_FILE_BYTES)];
                let text = String::from_utf8_lossy(slice).to_string();
                JsonValue::object(vec![
                    ("ok", JsonValue::Bool(true)),
                    ("path", JsonValue::String(format!("{}/{}", WORKSPACE_MOUNT, rel.display()))),
                    ("bytes", JsonValue::Number(bytes.len() as f64)),
                    ("truncated", JsonValue::Bool(truncated)),
                    ("text", JsonValue::String(text)),
                ])
            }
            Err(e) => error(&format!("Couldn't read /workspace/{}: {e}", rel.display())),
        }
    }

    pub fn edit_file(&self, args: &JsonValue) -> JsonValue {
        let raw_path = args.get("path").and_then(|v| v.as_str()).unwrap_or("");
        let rel = match safe_rel_path(raw_path) {
            Ok(p) if !p.as_os_str().is_empty() => p,
            Ok(_) => return error("path is required"),
            Err(e) => return error(&e),
        };
        let old_text = match args.get("old_text").and_then(|v| v.as_str()) {
            Some(s) if !s.is_empty() => s,
            _ => return error("old_text is required"),
        };
        let new_text = match args.get("new_text").and_then(|v| v.as_str()) {
            Some(s) => s,
            None => return error("new_text is required"),
        };
        let replace_all = args.get("replace_all").and_then(|v| v.as_bool()).unwrap_or(false);
        let target = match self.resolve_workspace_path(&rel, false) {
            Ok(p) => p,
            Err(e) => return error(&e),
        };
        let original = match fs::read_to_string(&target) {
            Ok(s) => s,
            Err(e) => return error(&format!("Couldn't read /workspace/{}: {e}", rel.display())),
        };
        let count = original.matches(old_text).count();
        if count == 0 {
            return error("old_text was not found in the file");
        }
        if count > 1 && !replace_all {
            return error(&format!("old_text matched {count} times; provide more context or set replace_all=true"));
        }
        let updated = if replace_all {
            original.replace(old_text, new_text)
        } else {
            original.replacen(old_text, new_text, 1)
        };
        if updated.len() > MAX_FILE_BYTES {
            return error("edited file would exceed 200 KB limit");
        }
        match fs::write(&target, updated.as_bytes()) {
            Ok(()) => {
                let replacements = if replace_all { count } else { 1 };
                self.record("edit_file", &format!("/workspace/{} · {} edit(s)", rel.display(), replacements), None, 0, false, true, "");
                JsonValue::object(vec![
                    ("ok", JsonValue::Bool(true)),
                    ("path", JsonValue::String(format!("{}/{}", WORKSPACE_MOUNT, rel.display()))),
                    ("replacements", JsonValue::Number(replacements as f64)),
                    ("bytes", JsonValue::Number(updated.len() as f64)),
                ])
            }
            Err(e) => error(&format!("Couldn't write edited file: {e}")),
        }
    }

    pub fn delete_file(&self, args: &JsonValue) -> JsonValue {
        let raw_path = args.get("path").and_then(|v| v.as_str()).unwrap_or("");
        let rel = match safe_rel_path(raw_path) {
            Ok(p) if !p.as_os_str().is_empty() => p,
            Ok(_) => return error("path is required"),
            Err(e) => return error(&e),
        };
        if rel.components().any(|c| c.as_os_str() == ".vzrmcp") {
            return error("Refusing to delete internal .vzrmcp helper files");
        }
        let target = match self.resolve_workspace_path(&rel, false) {
            Ok(p) => p,
            Err(e) => return error(&e),
        };
        let meta = match fs::symlink_metadata(&target) {
            Ok(m) => m,
            Err(e) => return error(&format!("No such file or folder /workspace/{}: {e}", rel.display())),
        };
        if meta.file_type().is_symlink() {
            return error("Refusing to delete symlink");
        }
        let res = if meta.is_dir() {
            fs::remove_dir(&target)
        } else {
            fs::remove_file(&target)
        };
        match res {
            Ok(()) => {
                self.record("delete_file", &format!("/workspace/{}", rel.display()), None, 0, false, true, "");
                JsonValue::object(vec![
                    ("ok", JsonValue::Bool(true)),
                    ("deleted", JsonValue::String(format!("{}/{}", WORKSPACE_MOUNT, rel.display()))),
                ])
            }
            Err(e) => error(&format!("Couldn't delete /workspace/{}: {e}", rel.display())),
        }
    }

    pub fn list_files(&self, args: &JsonValue) -> JsonValue {
        let raw_path = args.get("path").and_then(|v| v.as_str()).unwrap_or("");
        let rel = match safe_rel_path(raw_path) {
            Ok(p) => p,
            Err(e) => return error(&e),
        };
        let root = if rel.as_os_str().is_empty() {
            self.workspace.clone()
        } else {
            match self.resolve_workspace_path(&rel, false) {
                Ok(p) => p,
                Err(e) => return error(&e),
            }
        };
        if !root.exists() {
            return error(&format!("No such folder: /workspace/{}", rel.display()));
        }
        let mut entries: Vec<JsonValue> = Vec::new();
        let mut seen = 0usize;
        let mut truncated = false;
        let mut stack: Vec<PathBuf> = vec![root.clone()];
        let mut files: Vec<(String, bool, u64)> = Vec::new();
        while let Some(dir) = stack.pop() {
            let Ok(read) = fs::read_dir(&dir) else { continue };
            let mut children: Vec<PathBuf> = read.filter_map(|e| e.ok().map(|e| e.path())).collect();
            children.sort();
            for path in children.into_iter().rev() {
                if path.file_name().and_then(|n| n.to_str()) == Some(".vzrmcp") {
                    continue;
                }
                let Ok(meta) = fs::symlink_metadata(&path) else { continue };
                if meta.file_type().is_symlink() {
                    continue;
                }
                let rel_from_root = path.strip_prefix(&root).unwrap_or(&path);
                let display = match (rel.as_os_str().is_empty(), rel_from_root.to_str()) {
                    (true, Some(s)) => s.replace('\\', "/"),
                    (false, Some(s)) => format!("{}/{}", rel.display(), s.replace('\\', "/")),
                    _ => continue,
                };
                if meta.is_dir() {
                    let depth = display.matches('/').count();
                    files.push((format!("{display}/"), true, 0));
                    if depth < 7 {
                        stack.push(path);
                    }
                } else {
                    files.push((display, false, meta.len()));
                }
                seen += 1;
            }
            if seen > 600 {
                truncated = true;
                break;
            }
        }
        files.sort_by(|a, b| a.0.cmp(&b.0));
        files.truncate(300);
        if files.len() == 300 && seen >= 300 {
            truncated = truncated || seen > 300;
        }
        for (display, is_dir, bytes) in files {
            entries.push(JsonValue::object(vec![
                ("path", JsonValue::String(display)),
                ("dir", JsonValue::Bool(is_dir)),
                ("bytes", JsonValue::Number(bytes as f64)),
            ]));
        }
        JsonValue::object(vec![
            ("ok", JsonValue::Bool(true)),
            (
                "path",
                JsonValue::String(if rel.as_os_str().is_empty() { WORKSPACE_MOUNT.to_string() } else { format!("{}/{}", WORKSPACE_MOUNT, rel.display()) }),
            ),
            ("entries", JsonValue::Array(entries)),
            ("truncated", JsonValue::Bool(truncated)),
        ])
    }

    // MARK: - Browser

    pub fn browser(&self, action: &str, args: &JsonValue) -> JsonValue {
        if !self.container_running() {
            return error("The Linux VM is not running. Call vm_start first.");
        }
        self.touch();
        let path = format!("/{}", action);
        let payload = args_bare_object(args);
        match http_post_json(self.bridge_port, &path, &payload.to_json_string()) {
            Ok(value) => {
                let ok = value.get("ok").and_then(|v| v.as_bool()).unwrap_or(false);
                let label = describe_browser_action(action, args);
                let summary = if ok {
                    let detail = value.get("detail").and_then(|v| v.as_str()).unwrap_or("");
                    let title = value.get("title").and_then(|v| v.as_str()).unwrap_or("");
                    let text = value.get("text").and_then(|v| v.as_str()).unwrap_or("");
                    let result = value.get("result").and_then(|v| v.as_str()).unwrap_or("");
                    let chosen = [detail, title, text, result].iter().find(|s| !s.trim().is_empty()).map(|s| s.to_string()).unwrap_or_default();
                    format!("{} — {}", label, chosen)
                } else {
                    let err = value.get("error").and_then(|v| v.as_str()).unwrap_or("browser action failed");
                    format!("{} — {}", label, err)
                };
                if action != "screenshot" {
                    self.record("browser", &label, None, 0, false, ok, &summary);
                    if ok && (action == "open" || action == "click" || action == "type" || action == "back" || action == "reload" || action == "scroll" || action == "eval" || action == "tap" || action == "key" || action == "type_keys") {
                        self.bump_screen();
                    }
                }
                value
            }
            Err(e) => error(&e),
        }
    }

    /// The VM's browser screen as PNG, cached for a moment so a polling card
    /// does not hammer the bridge. Checks the cache BEFORE querying `container`,
    /// and does NOT bump `last_activity` so passive previews don't defeat idle auto-stop.
    pub fn screen_png(&self) -> Option<Vec<u8>> {
        {
            let cached = lock_unpoison(&self.screen);
            if let Some((bytes, at)) = cached.as_ref() {
                if at.elapsed() < Duration::from_millis(450) {
                    return Some(bytes.clone());
                }
            }
        }
        if !self.container_running_cached() {
            return None;
        }
        let (head, body) = http_get(self.bridge_port, "/screenshot", 600, 8000).ok()?;
        if !head.contains(" 200 ") || body.is_empty() {
            return None;
        }
        *lock_unpoison(&self.screen) = Some((body.clone(), Instant::now()));
        lock_unpoison(&self.screen_variants).clear();
        Some(body)
    }

    /// Preview-sized/transcoded screen. When JPEG at native/full width (>=1280 or none)
    /// is requested, asks Playwright to encode JPEG directly (zero temp files, zero `sips`).
    /// Falls back to `sips` only when downscaling to a smaller width.
    pub fn screen_image(&self, width: Option<u32>, height: Option<u32>, format: &str)
        -> Result<Option<(Vec<u8>, &'static str)>, String>
    {
        let requested = format.trim().to_ascii_lowercase();
        let jpeg = matches!(requested.as_str(), "jpeg" | "jpg");
        let png = matches!(requested.as_str(), "png" | "");
        if !jpeg && !png {
            return Err(format!("Unsupported screen format '{format}' (use png or jpeg)."));
        }
        let max_dim = width.or(height).map(|v| v.clamp(64, 1920));
        let use_jpeg = jpeg;
        if !use_jpeg && max_dim.is_none() {
            return Ok(self.screen_png().map(|bytes| (bytes, "image/png")));
        }
        let format_key = if use_jpeg { "jpeg" } else { "png" };
        let content_type: &'static str = if use_jpeg { "image/jpeg" } else { "image/png" };
        let rev = *lock_unpoison(&self.screen_rev);
        let key = format!("{format_key}:{}:{rev}", max_dim.unwrap_or(0));
        {
            let cache = lock_unpoison(&self.screen_variants);
            if let Some((bytes, at, ct)) = cache.get(&key) {
                if at.elapsed() < Duration::from_millis(450) {
                    return Ok(Some((bytes.clone(), *ct)));
                }
            }
        }
        let _fetch_guard = lock_unpoison(&self.screen_fetch_lock);
        {
            let cache = lock_unpoison(&self.screen_variants);
            if let Some((bytes, at, ct)) = cache.get(&key) {
                if at.elapsed() < Duration::from_millis(450) {
                    return Ok(Some((bytes.clone(), *ct)));
                }
            }
        }
        if !self.container_running_cached() {
            return Ok(None);
        }
        // Fast path: full-size JPEG straight from Playwright (1280x800), zero sips/temp files.
        if use_jpeg && max_dim.map(|d| d >= 1280).unwrap_or(true) {
            if let Ok((head, body)) = http_get(self.bridge_port, "/screenshot?format=jpeg&quality=72", 600, 8000) {
                if head.contains(" 200 ") && head.to_ascii_lowercase().contains("image/jpeg") && !body.is_empty() {
                    lock_unpoison(&self.screen_variants).insert(key, (body.clone(), Instant::now(), "image/jpeg"));
                    return Ok(Some((body, "image/jpeg")));
                }
            }
        }
        let Some(source) = self.screen_png() else {
            return Ok(None);
        };
        let converted = convert_with_sips(&source, max_dim, format_key)?;
        lock_unpoison(&self.screen_variants).insert(key, (converted.clone(), Instant::now(), content_type));
        Ok(Some((converted, content_type)))
    }

    /// Issues a short-lived, time-boxed token for user-driven browser input.
    pub fn control_token(&self, requested_ttl: Option<u64>) -> JsonValue {
        let ttl = requested_ttl.unwrap_or(self.control_ttl_s).clamp(15, 600);
        let token = random_hex(16);
        *lock_unpoison(&self.control) = Some((token.clone(), Instant::now() + Duration::from_secs(ttl)));
        self.touch();
        self.append_audit("control", "token issued", None, 0, false, true, &format!("Browser input token valid for {ttl}s"));
        JsonValue::object(vec![
            ("ok", JsonValue::Bool(true)),
            ("token", JsonValue::String(token)),
            ("expires_in", JsonValue::Number(ttl as f64)),
            ("scope", JsonValue::String("vm-browser-input".into())),
        ])
    }

    /// Validates the time-boxed token and forwards one user gesture to the VM's
    /// browser bridge (`tap`, `scroll`, `type`, `key`, `back`, `reload`).
    pub fn control_input(&self, args: &JsonValue) -> JsonValue {
        if !self.container_running_cached() {
            return error("The Linux VM is not running. Call vm_start first.");
        }
        let token = args.get("token").and_then(|v| v.as_str()).unwrap_or("");
        let valid = {
            let guard = lock_unpoison(&self.control);
            matches!(guard.as_ref(), Some((expected, expires)) if *expires > Instant::now() && !token.is_empty() && constant_time_str_eq(expected, token))
        };
        if !valid {
            return error("Control token is missing or expired. Take control of the Linux VM again.");
        }
        let action = args.get("action").and_then(|v| v.as_str()).unwrap_or("");
        let (path, body, label): (&str, JsonValue, String) = match action {
            "tap" => {
                let x = args.get("x").and_then(|v| v.as_f64()).unwrap_or(500.0).clamp(0.0, 1000.0);
                let y = args.get("y").and_then(|v| v.as_f64()).unwrap_or(500.0).clamp(0.0, 1000.0);
                ("/tap", JsonValue::object(vec![("x", JsonValue::Number(x)), ("y", JsonValue::Number(y))]),
                 format!("tap ({x:.0}, {y:.0})"))
            }
            "scroll" => {
                let dy = args.get("dy").and_then(|v| v.as_f64()).unwrap_or(0.0).clamp(-4000.0, 4000.0) as i64;
                ("/scroll", JsonValue::object(vec![("dy", JsonValue::Number(dy as f64))]), format!("scroll {dy}px"))
            }
            "type" => {
                let text = args.get("text").and_then(|v| v.as_str()).unwrap_or("");
                let clipped: String = text.chars().take(2000).collect();
                if clipped.is_empty() { return error("text is required for control type"); }
                ("/type_keys", JsonValue::object(vec![("text", JsonValue::String(clipped.clone()))]), format!("type {} chars", clipped.chars().count()))
            }
            "key" => {
                let key = args.get("key").and_then(|v| v.as_str()).unwrap_or("");
                let allowed = ["Enter", "Backspace", "Tab", "Escape", "ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight", "Home", "End"];
                if !allowed.contains(&key) {
                    return error("key must be Enter, Backspace, Tab, Escape, ArrowUp, ArrowDown, ArrowLeft, ArrowRight, Home or End");
                }
                ("/key", JsonValue::object(vec![("key", JsonValue::String(key.to_string()))]), format!("key {key}"))
            }
            "back" => ("/back", JsonValue::object(vec![]), "browser back".to_string()),
            "reload" => ("/reload", JsonValue::object(vec![]), "browser reload".to_string()),
            _ => return error("action must be tap, scroll, type, key, back or reload"),
        };
        match http_post_json(self.bridge_port, path, &body.to_json_string()) {
            Ok(value) => {
                let ok = value.get("ok").and_then(|v| v.as_bool()).unwrap_or(false);
                if ok { self.bump_screen(); }
                self.record("control", &label, None, 0, false, ok,
                    value.get("detail").and_then(|v| v.as_str()).unwrap_or(""));
                value
            }
            Err(e) => {
                self.record("control", &label, None, 0, false, false, &e);
                error(&e)
            }
        }
    }

    fn image_tar_path(&self) -> PathBuf {
        if let Ok(path) = env::var("VZRMCP_VM_IMAGE_TAR") {
            if !path.trim().is_empty() { return PathBuf::from(path); }
        }
        self.vm_dir.join(PREBUILT_IMAGE_TAR)
    }

    fn load_prebuilt_image(&self, log: &Path) -> bool {
        if self.image_present_uncached() { return true; }
        let tar = self.image_tar_path();
        if !tar.is_file() { return false; }
        let Ok(bin) = self.container() else { return false; };
        let err_log = OpenOptions::new().create(true).write(true).truncate(true).open(log).ok();
        let out = Command::new(bin)
            .args(["image", "load", "--input"])
            .arg(&tar)
            .stdout(Stdio::null())
            .stderr(err_log.map(Stdio::from).unwrap_or_else(Stdio::null))
            .status();
        *lock_unpoison(&self.image_cache) = None;
        out.map(|s| s.success()).unwrap_or(false) && self.image_present_uncached()
    }
}

// MARK: - Helpers

fn env_u64(name: &str) -> Option<u64> {
    env::var(name).ok().and_then(|v| v.trim().parse::<u64>().ok())
}

fn reserved_rel(rel: &Path) -> bool {
    rel.components().any(|component| component.as_os_str() == OsStr::new(".vzrmcp"))
}

fn random_hex(bytes: usize) -> String {
    let mut buf = vec![0u8; bytes];
    let filled = OpenOptions::new()
        .read(true)
        .open("/dev/urandom")
        .and_then(|mut f| f.read_exact(&mut buf))
        .is_ok();
    if !filled {
        let seed = format!("{}-{}-{}", now_millis(), std::process::id(), now_secs());
        let mut hasher = seed.bytes().fold(0xcbf29ce484222325u64, |h, b| (h ^ b as u64).wrapping_mul(0x100000001b3));
        for slot in buf.iter_mut() {
            hasher ^= hasher >> 13;
            hasher = hasher.wrapping_mul(0x100000001b3);
            *slot = (hasher & 0xff) as u8;
        }
    }
    buf.iter().map(|b| format!("{b:02x}")).collect()
}

struct TempFileGuard(PathBuf);
impl Drop for TempFileGuard {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
}

fn convert_with_sips(source: &[u8], max_dim: Option<u32>, format: &str) -> Result<Vec<u8>, String> {
    let seq = SIPS_SEQ.fetch_add(1, Ordering::Relaxed);
    let dir = env::temp_dir();
    let input = dir.join(format!("vzrmcp-vm-screen-{}-{}-in.png", std::process::id(), seq));
    let ext = if format == "jpeg" { "jpg" } else { "png" };
    let output = dir.join(format!("vzrmcp-vm-screen-{}-{}-out.{}", std::process::id(), seq, ext));
    let _in_guard = TempFileGuard(input.clone());
    let _out_guard = TempFileGuard(output.clone());
    fs::write(&input, source).map_err(|e| format!("Couldn't stage the VM screenshot: {e}"))?;
    let mut cmd = Command::new("sips");
    if let Some(dim) = max_dim {
        cmd.args(["-Z", &dim.clamp(64, 1920).to_string()]);
    }
    cmd.args(["-s", "format", if format == "jpeg" { "jpeg" } else { "png" }]);
    if format == "jpeg" {
        cmd.args(["-s", "formatOptions", "72"]);
    }
    cmd.arg(&input).arg("--out").arg(&output);
    let result = cmd.output().map_err(|e| format!("Couldn't run sips for the VM screenshot: {e}"))?;
    if result.status.success() {
        fs::read(&output).map_err(|e| format!("Couldn't read the resized VM screenshot: {e}"))
    } else {
        Err(format!("sips could not resize the VM screenshot: {}", String::from_utf8_lossy(&result.stderr).trim()))
    }
}

fn attach(status: &mut JsonValue, key: &str, value: JsonValue) {
    if let JsonValue::Object(map) = status {
        map.insert(key.to_string(), value);
    }
}

fn error(message: &str) -> JsonValue {
    JsonValue::object(vec![
        ("ok", JsonValue::Bool(false)),
        ("error", JsonValue::String(message.to_string())),
    ])
}

/// Tool arguments never need `id`-style routing keys; forward the rest as-is.
fn args_bare_object(args: &JsonValue) -> JsonValue {
    args.clone()
}

fn describe_browser_action(action: &str, args: &JsonValue) -> String {
    let field = |key: &str| args.get(key).and_then(|v| v.as_str()).unwrap_or("").to_string();
    match action {
        "open" => format!("browser open {}", field("url")),
        "read" => "browser read".to_string(),
        "elements" => "browser elements".to_string(),
        "click" => {
            let selector = field("selector");
            if !selector.is_empty() { format!("browser click {selector}") } else { format!("browser click “{}”", field("text")) }
        }
        "type" => {
            let selector = field("selector");
            let text = field("text");
            let target = if !selector.is_empty() { selector } else { format!("“{text}”") };
            format!("browser type {} {}", target, truncate_chars(&field("value"), 60))
        }
        "eval" => format!("browser eval {}", truncate_chars(&field("script"), 120)),
        "scroll" => format!("browser scroll {}", args.get("dy").and_then(|v| v.as_i64()).unwrap_or(600)),
        "back" => "browser back".to_string(),
        "reload" => "browser reload".to_string(),
        other => format!("browser {other}"),
    }
}

pub fn safe_rel_path(raw: &str) -> Result<PathBuf, String> {
    let trimmed = raw.trim();
    if trimmed.starts_with('/') {
        return Err("Paths must be relative to /workspace (no leading /).".to_string());
    }
    if trimmed.contains('\0') || trimmed.contains('\\') {
        return Err("Invalid characters in path.".to_string());
    }
    let mut out = PathBuf::new();
    for seg in trimmed.split('/') {
        if seg.is_empty() || seg == "." {
            continue;
        }
        if seg == ".." {
            return Err("Paths must stay inside /workspace (no ..).".to_string());
        }
        out.push(seg);
    }
    Ok(out)
}

fn now_millis() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

fn now_secs() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs_f64())
        .unwrap_or(0.0)
}

fn is_spinner_char(c: char) -> bool {
    matches!(c, '\u{2800}'..='\u{28ff}')
}

fn is_progress_line(line: &str) -> bool {
    if !line.starts_with('[') {
        return false;
    }
    let Some(first) = line.split_whitespace().next() else {
        return false;
    };
    first.ends_with(']') && first.contains('/')
}

fn is_transient_launch_error(message: &str) -> bool {
    let lower = message.to_lowercase();
    lower.contains("mount")
        || lower.contains("bootstrap")
        || lower.contains("snapshot")
        || lower.contains("internalerror")
}

fn extract_container_error(stderr: &str, stdout: &str, exit_code: Option<i32>) -> String {
    let raw = if !stderr.trim().is_empty() { stderr } else { stdout };
    let mut cleaned: Vec<String> = Vec::new();
    for line in raw.lines() {
        let last_seg = line
            .split('\r')
            .rev()
            .map(|s| s.trim_start_matches(|c: char| is_spinner_char(c) || c.is_whitespace()).trim())
            .find(|s| !s.is_empty());
        if let Some(text) = last_seg {
            if !is_progress_line(text) {
                cleaned.push(text.to_string());
            }
        }
    }
    let selected: Vec<&str> = if let Some(idx) = cleaned
        .iter()
        .rposition(|l| l.len() >= 6 && l[..6].eq_ignore_ascii_case("error:"))
    {
        cleaned[idx..].iter().map(String::as_str).collect()
    } else {
        let start = cleaned.len().saturating_sub(4);
        cleaned[start..].iter().map(String::as_str).collect()
    };
    let mut message = selected.join(" — ");
    if message.is_empty() {
        message = format!("container run exited with {}", exit_code.unwrap_or(-1));
    }
    let lower = message.to_lowercase();
    if lower.contains("kernel") && !message.contains("container system kernel") {
        message.push_str(" — run: container system kernel set --recommended");
    }
    if (lower.contains("apiserver")
        || lower.contains("system start")
        || lower.contains("connection invalid")
        || lower.contains("not running"))
        && !message.contains("container system start")
    {
        message.push_str(" — run: container system start");
    }
    truncate_chars(&message, 420)
}

fn truncate_chars(text: &str, max: usize) -> String {
    let trimmed = text.trim();
    if trimmed.chars().count() <= max {
        trimmed.to_string()
    } else {
        let mut out: String = trimmed.chars().take(max).collect();
        out.push('…');
        out
    }
}

fn truncate_output(text: &str, max_bytes: usize) -> (String, bool) {
    if text.len() <= max_bytes {
        return (text.to_string(), false);
    }
    let mut end = max_bytes;
    while end > 0 && !text.is_char_boundary(end) {
        end -= 1;
    }
    (format!("{}…", &text[..end]), true)
}

fn tail_text(text: &str, lines: usize) -> String {
    let all: Vec<&str> = text.lines().collect();
    let start = all.len().saturating_sub(lines);
    all[start..].join("\n")
}

fn tail_file(path: &Path, lines: usize) -> String {
    match fs::read_to_string(path) {
        Ok(text) => tail_text(&text, lines),
        Err(_) => String::new(),
    }
}

fn env_port() -> u16 {
    std::env::var("VZRMCP_VM_BRIDGE_PORT")
        .ok()
        .and_then(|v| v.trim().parse::<u16>().ok())
        .filter(|p| *p >= 1024)
        .unwrap_or(BRIDGE_PORT)
}

fn default_vm_dir() -> PathBuf {
    if let Ok(explicit) = std::env::var("VZRMCP_VM_DIR") {
        if !explicit.trim().is_empty() {
            return PathBuf::from(explicit);
        }
    }
    let home = std::env::var("HOME").unwrap_or_else(|_| ".".into());
    PathBuf::from(home).join("Library/Application Support/vzrmcp/VirtualMachine")
}

fn is_executable(path: &Path) -> bool {
    fs::metadata(path).map(|m| m.is_file()).unwrap_or(false)
}

fn find_container_bin() -> Option<PathBuf> {
    if let Ok(explicit) = std::env::var("VZRMCP_CONTAINER_BIN") {
        let path = PathBuf::from(explicit);
        if is_executable(&path) {
            return Some(path);
        }
    }
    for candidate in ["/opt/homebrew/bin/container", "/usr/local/bin/container", "/usr/bin/container"] {
        let path = PathBuf::from(candidate);
        if is_executable(&path) {
            return Some(path);
        }
    }
    if let Ok(path_var) = std::env::var("PATH") {
        for dir in path_var.split(':') {
            let candidate = PathBuf::from(dir).join("container");
            if is_executable(&candidate) {
                return Some(candidate);
            }
        }
    }
    None
}

fn find_bytes(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    haystack.windows(needle.len()).position(|w| w == needle)
}

fn http_get(port: u16, path: &str, connect_ms: u64, read_ms: u64) -> Result<(String, Vec<u8>), String> {
    let addr = SocketAddr::from(([127, 0, 0, 1], port));
    let mut stream = TcpStream::connect_timeout(&addr, Duration::from_millis(connect_ms)).map_err(|e| e.to_string())?;
    let _ = stream.set_read_timeout(Some(Duration::from_millis(read_ms)));
    let _ = stream.set_write_timeout(Some(Duration::from_millis(600)));
    let request = format!("GET {path} HTTP/1.0\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n");
    stream.write_all(request.as_bytes()).map_err(|e| e.to_string())?;
    let mut buf: Vec<u8> = Vec::new();
    let mut chunk = [0u8; 16_384];
    loop {
        match stream.read(&mut chunk) {
            Ok(0) => break,
            Ok(n) => {
                buf.extend_from_slice(&chunk[..n]);
                if buf.len() > 8 * 1024 * 1024 {
                    break;
                }
            }
            Err(e) => return Err(format!("The browser bridge closed unexpectedly: {e}")),
        }
    }
    let split = find_bytes(&buf, b"\r\n\r\n").ok_or_else(|| "Malformed response from the browser bridge".to_string())?;
    let head = String::from_utf8_lossy(&buf[..split]).to_string();
    let body = buf[split + 4..].to_vec();
    Ok((head, body))
}

fn http_post_json(port: u16, path: &str, body: &str) -> Result<JsonValue, String> {
    let addr = SocketAddr::from(([127, 0, 0, 1], port));
    let mut stream = TcpStream::connect_timeout(&addr, Duration::from_millis(700)).map_err(|_| {
        "The browser is not answering inside the Linux VM yet. Make sure vm_status says running.".to_string()
    })?;
    let _ = stream.set_read_timeout(Some(Duration::from_millis(30_000)));
    let _ = stream.set_write_timeout(Some(Duration::from_millis(3_000)));
    let request = format!(
        "POST {path} HTTP/1.0\r\nHost: 127.0.0.1:{port}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    );
    stream.write_all(request.as_bytes()).map_err(|e| e.to_string())?;
    let mut buf: Vec<u8> = Vec::new();
    let mut chunk = [0u8; 16_384];
    loop {
        match stream.read(&mut chunk) {
            Ok(0) => break,
            Ok(n) => {
                buf.extend_from_slice(&chunk[..n]);
                if buf.len() > 2 * 1024 * 1024 {
                    break;
                }
            }
            Err(e) => return Err(format!("The browser bridge closed unexpectedly: {e}")),
        }
    }
    let split = find_bytes(&buf, b"\r\n\r\n").ok_or_else(|| "Malformed response from the browser bridge".to_string())?;
    let body = String::from_utf8_lossy(&buf[split + 4..]).to_string();
    json::parse(body.trim()).map_err(|e| format!("The browser bridge returned invalid JSON: {e}"))
}

struct RunOutput {
    exit_code: Option<i32>,
    timed_out: bool,
    duration_ms: u64,
    stdout: Vec<u8>,
    stderr: Vec<u8>,
}

fn run_with_timeout(mut cmd: Command, timeout: Duration) -> Result<RunOutput, String> {
    cmd.stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped());
    let mut child = cmd.spawn().map_err(|e| format!("Couldn't run the container CLI: {e}"))?;
    let stdout = child.stdout.take().ok_or_else(|| "Couldn't read the command's output".to_string())?;
    let stderr = child.stderr.take().ok_or_else(|| "Couldn't read the command's errors".to_string())?;
    let out_buf = Arc::new(Mutex::new(Vec::<u8>::new()));
    let err_buf = Arc::new(Mutex::new(Vec::<u8>::new()));
    let ob = Arc::clone(&out_buf);
    let eb = Arc::clone(&err_buf);
    let t_out = thread::spawn(move || read_capped(stdout, ob, 400_000));
    let t_err = thread::spawn(move || read_capped(stderr, eb, 200_000));
    let started = Instant::now();
    let (exit_code, timed_out);
    loop {
        match child.try_wait() {
            Ok(Some(status)) => {
                exit_code = status.code();
                timed_out = false;
                break;
            }
            Ok(None) => {
                if started.elapsed() >= timeout {
                    let _ = child.kill();
                    let _ = child.wait();
                    exit_code = None;
                    timed_out = true;
                    break;
                }
                thread::sleep(Duration::from_millis(10));
            }
            Err(e) => {
                let _ = child.kill();
                let _ = child.wait();
                let _ = t_out.join();
                let _ = t_err.join();
                return Err(format!("Couldn't wait for the command: {e}"));
            }
        }
    }
    let _ = t_out.join();
    let _ = t_err.join();
    let stdout = lock_unpoison(&out_buf).clone();
    let stderr = lock_unpoison(&err_buf).clone();
    Ok(RunOutput {
        exit_code,
        timed_out,
        duration_ms: started.elapsed().as_millis() as u64,
        stdout,
        stderr,
    })
}

fn read_capped<R: Read>(mut reader: R, sink: Arc<Mutex<Vec<u8>>>, cap: usize) {
    let mut chunk = [0u8; 8192];
    loop {
        match reader.read(&mut chunk) {
            Ok(0) | Err(_) => break,
            Ok(n) => {
                let mut guard = sink.lock().unwrap();
                if guard.len() < cap {
                    let take = (cap - guard.len()).min(n);
                    guard.extend_from_slice(&chunk[..take]);
                }
            }
        }
    }
}

// MARK: - Tests

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::BTreeSet;
    use std::os::unix::fs::PermissionsExt;

    fn temp_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("vzrmcp-vm-{}-{}", tag, std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn fake_cli(dir: &Path) -> (PathBuf, PathBuf) {
        // A fake `container` CLI: `list` reports vzrmcp-linux-vm while started.marker
        // exists; `image list` reports the image; `run` records argv and writes the
        // marker; `stop` removes it; `exec` echoes a Linux line.
        let marker = dir.join("started.marker");
        let argv_log = dir.join("container-argv.log");
        let script = dir.join("container");
        fs::write(
            &script,
            format!(
                "#!/bin/sh\n\
                 echo \"$@\" >> '{log}'\n\
                 case \"$1\" in\n\
                 list) if [ -f '{marker}' ]; then printf '[{{\"id\":\"{name}\",\"configuration\":{{\"id\":\"{name}\"}}}}]'; else printf '[]'; fi ;;\n\
                 image) printf '[{{\"configuration\":{{\"name\":\"localhost/{name}:latest\"}}}}]' ;;\n\
                 run) touch '{marker}'; printf '%s\\n' '{name}' ;;\n\
                 stop) rm -f '{marker}' ;;\n\
                 delete) rm -f '{marker}' ;;\n\
                 exec) printf 'Linux vzrmcp-linux-vm 6.18.0 aarch64 GNU/Linux\\n' ;;\n\
                 build) exit 0 ;;\n\
                 esac\n",
                log = argv_log.display(),
                marker = marker.display(),
                name = CONTAINER_NAME,
            ),
        )
        .unwrap();
        let mut perms = fs::metadata(&script).unwrap().permissions();
        perms.set_mode(0o755);
        fs::set_permissions(&script, perms).unwrap();
        (script, argv_log)
    }

    #[test]
    fn safe_paths_stay_inside_the_workspace() {
        assert_eq!(safe_rel_path("notes/todo.txt").unwrap(), PathBuf::from("notes/todo.txt"));
        assert_eq!(safe_rel_path("./a//b.txt").unwrap(), PathBuf::from("a/b.txt"));
        assert!(safe_rel_path("/etc/passwd").is_err());
        assert!(safe_rel_path("../outside.txt").is_err());
        assert!(safe_rel_path("a/../../b").is_err());
        assert!(safe_rel_path("a\\b").is_err());
    }

    #[test]
    fn status_without_container_cli_is_honest() {
        let dir = temp_dir("no-cli");
        let mut host = LinuxVmHost::with_options(dir.clone(), 9391, None);
        host.explicit_container_bin = true;
        *lock_unpoison(&host.container_bin) = None;
        let status = host.status_json();
        assert_eq!(status.get("backend").and_then(|v| v.as_str()), Some("apple-container"));
        assert_eq!(status.get("runtime").and_then(|r| r.get("available")).and_then(|v| v.as_bool()), Some(false));
        let machine = status.get("machine").unwrap();
        assert_eq!(machine.get("state").and_then(|v| v.as_str()), Some("not_created"));
        assert_eq!(machine.get("cpus").and_then(|v| v.as_u64()), Some(DEFAULT_CPUS as u64));
        assert_eq!(machine.get("memory_mb").and_then(|v| v.as_u64()), Some(DEFAULT_MEMORY_MB));
        assert_eq!(machine.get("workspace_path").and_then(|v| v.as_str()), Some(WORKSPACE_MOUNT));
        assert_eq!(machine.get("screen_rev").and_then(|v| v.as_u64()), Some(0));
        assert!(host.exec(&json::parse(r#"{"command":"uname -a"}"#).unwrap())
            .get("error")
            .and_then(|v| v.as_str())
            .unwrap()
            .contains("not running"));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn fake_cli_drives_start_exec_files_and_stop() {
        let dir = temp_dir("fake-cli");
        let (script, argv_log) = fake_cli(&dir);
        let vm_dir = dir.join("vm");
        let host = Arc::new(LinuxVmHost::with_options(vm_dir.clone(), 9392, Some(script.clone())));

        let before = host.status_json();
        assert_eq!(before.get("machine").and_then(|m| m.get("state")).and_then(|v| v.as_str()), Some("stopped"));

        let started = host.start();
        assert_eq!(started.get("ok").and_then(|v| v.as_bool()), Some(true));
        let deadline = Instant::now() + Duration::from_secs(2);
        while Instant::now() < deadline {
            let argv_now = fs::read_to_string(&argv_log).unwrap_or_default();
            if argv_now.contains("run -d") && host.container_running_uncached() {
                break;
            }
            thread::sleep(Duration::from_millis(20));
        }
        let argv = fs::read_to_string(&argv_log).unwrap();
        assert!(argv.contains("run -d --rm --platform linux/arm64 --name vzrmcp-linux-vm"), "argv: {argv}");
        assert!(argv.contains("127.0.0.1:9392:9392"), "bridge must be loopback-only: {argv}");
        assert!(argv.contains("--dns 1.1.1.1"), "argv: {argv}");
        assert!(argv.contains("--progress none"), "argv: {argv}");
        assert!(argv.contains("python3 /workspace/.vzrmcp/browser_bridge.py"), "argv: {argv}");
        assert!(vm_dir.join("workspace/.vzrmcp/browser_bridge.py").exists());
        assert!(vm_dir.join("Dockerfile").exists());

        // Running container, bridge not answering yet => starting (the test has no browser bridge).
        let running = host.status_json();
        assert_eq!(running.get("machine").and_then(|m| m.get("state")).and_then(|v| v.as_str()), Some("starting"));
        assert_eq!(running.get("machine").and_then(|m| m.get("browser_url")).and_then(|v| v.as_str()), Some(""));

        let exec = host.exec(&json::parse(r#"{"command":"uname -a"}"#).unwrap());
        assert_eq!(exec.get("ok").and_then(|v| v.as_bool()), Some(true));
        assert!(exec.get("stdout").and_then(|v| v.as_str()).unwrap().contains("Linux vzrmcp-linux-vm"));
        assert_eq!(exec.get("success").and_then(|v| v.as_bool()), Some(true));
        let argv = fs::read_to_string(&argv_log).unwrap();
        assert!(argv.contains("exec -w /workspace vzrmcp-linux-vm sh -lc uname -a"), "argv: {argv}");

        let write = host.write_file(&json::parse(r#"{"path":"notes/hello.txt","content":"hello from tests"}"#).unwrap());
        assert_eq!(write.get("ok").and_then(|v| v.as_bool()), Some(true));
        let edit = host.edit_file(&json::parse(r#"{"path":"notes/hello.txt","old_text":"tests","new_text":"vzrmcp"}"#).unwrap());
        assert_eq!(edit.get("ok").and_then(|v| v.as_bool()), Some(true));
        let read = host.read_file(&json::parse(r#"{"path":"notes/hello.txt"}"#).unwrap());
        assert_eq!(read.get("text").and_then(|v| v.as_str()), Some("hello from vzrmcp"));
        let bad_del = host.delete_file(&json::parse(r#"{"path":".vzrmcp/browser_bridge.py"}"#).unwrap());
        assert_eq!(bad_del.get("ok").and_then(|v| v.as_bool()), Some(false));
        let del = host.delete_file(&json::parse(r#"{"path":"notes/hello.txt"}"#).unwrap());
        assert_eq!(del.get("ok").and_then(|v| v.as_bool()), Some(true));
        let write_again = host.write_file(&json::parse(r#"{"path":"notes/hello.txt","content":"hello from tests"}"#).unwrap());
        assert_eq!(write_again.get("ok").and_then(|v| v.as_bool()), Some(true));
        let read = host.read_file(&json::parse(r#"{"path":"notes/hello.txt"}"#).unwrap());
        assert_eq!(read.get("text").and_then(|v| v.as_str()), Some("hello from tests"));
        let traversal = host.read_file(&json::parse(r#"{"path":"../secret"}"#).unwrap());
        assert_eq!(traversal.get("ok").and_then(|v| v.as_bool()), Some(false));
        let list = host.list_files(&json::parse(r#"{"path":""}"#).unwrap());
        let entries = list.get("entries").and_then(|v| v.as_array()).unwrap();
        let paths: Vec<&str> = entries.iter().filter_map(|e| e.get("path").and_then(|v| v.as_str())).collect();
        assert!(paths.contains(&"notes/hello.txt"), "entries: {paths:?}");
        assert!(!paths.iter().any(|p| p.contains(".vzrmcp")), "hidden helper files must not be listed: {paths:?}");

        // History has the newest first: write_file, edit_file, delete_file, write_file.
        let history = host.status_json();
        let items = history.get("machine").and_then(|m| m.get("history")).and_then(|v| v.as_array()).unwrap();
        assert_eq!(items.len(), 5);
        // Oldest first, so `history.last` is the newest command.
        assert_eq!(items[0].get("source").and_then(|v| v.as_str()), Some("shell"));
        assert_eq!(items[4].get("source").and_then(|v| v.as_str()), Some("write_file"));

        let browser = host.browser("open", &json::parse(r#"{"url":"example.com"}"#).unwrap());
        assert_eq!(browser.get("ok").and_then(|v| v.as_bool()), Some(false), "no bridge in tests");

        let stopped = host.stop();
        assert_eq!(stopped.get("ok").and_then(|v| v.as_bool()), Some(true));
        let after = host.status_json();
        assert_eq!(after.get("machine").and_then(|m| m.get("state")).and_then(|v| v.as_str()), Some("stopped"));

        // The recent commands survive a new host over the same folder (a bridge restart).
        let reopened = LinuxVmHost::with_options(vm_dir.clone(), 9392, Some(script.clone()));
        let reopened_status = reopened.status_json();
        let kept = reopened_status.get("machine").and_then(|m| m.get("history")).and_then(|v| v.as_array()).unwrap();
        assert_eq!(kept.len(), 5);
        assert_eq!(kept[0].get("command").and_then(|v| v.as_str()), Some("uname -a"));
        assert_eq!(kept[4].get("command").and_then(|v| v.as_str()).map(|c| c.contains("notes/hello.txt")), Some(true));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn tool_names_are_exactly_the_vm_and_browser_family() {
        for name in TOOL_NAMES {
            assert!(
                name.starts_with("vm_") || name.starts_with("browser_"),
                "unexpected tool name {name}"
            );
        }
        assert!(TOOL_NAMES.contains(&"vm_exec"));
        assert!(TOOL_NAMES.contains(&"browser_open"));
        let unique: BTreeSet<&str> = TOOL_NAMES.iter().copied().collect();
        assert_eq!(unique.len(), TOOL_NAMES.len());
    }

    #[test]
    fn status_json_caches_container_cli_calls_within_ttl() {
        let dir = temp_dir("cache-ttl");
        let (script, argv_log) = fake_cli(&dir);
        let vm_dir = dir.join("vm");
        let host = LinuxVmHost::with_options(vm_dir, 9393, Some(script));

        for _ in 0..5 {
            let status = host.status_json();
            assert_eq!(
                status.get("machine").and_then(|m| m.get("state")).and_then(|v| v.as_str()),
                Some("stopped")
            );
        }
        let log = fs::read_to_string(&argv_log).unwrap();
        let calls: Vec<&str> = log.lines().collect();
        // First status_json invokes `list` once and `image list` once; the next 4 calls hit cache.
        assert_eq!(calls.len(), 2, "expected 2 cached CLI calls, got {}: {:?}", calls.len(), calls);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn workspace_blocks_symlink_escape() {
        let dir = temp_dir("symlink");
        let secret = dir.join("host_secret.txt");
        fs::write(&secret, "top-secret-host-data").unwrap();
        let vm_dir = dir.join("vm");
        let ws = vm_dir.join("workspace");
        fs::create_dir_all(&ws).unwrap();
        std::os::unix::fs::symlink(&secret, ws.join("escape.txt")).unwrap();

        let host = LinuxVmHost::with_options(vm_dir, 9394, None);
        let read = host.read_file(&json::parse(r#"{"path":"escape.txt"}"#).unwrap());
        assert_eq!(read.get("ok").and_then(|v| v.as_bool()), Some(false));
        let write = host.write_file(&json::parse(r#"{"path":"escape.txt","content":"pwned"}"#).unwrap());
        assert_eq!(write.get("ok").and_then(|v| v.as_bool()), Some(false));
        assert_eq!(fs::read_to_string(&secret).unwrap(), "top-secret-host-data");
        let list = host.list_files(&json::parse(r#"{"path":""}"#).unwrap());
        let entries = list.get("entries").and_then(|v| v.as_array()).unwrap();
        assert!(entries.is_empty(), "symlinks must not be listed: {entries:?}");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn extract_container_error_strips_progress_and_keeps_real_error() {
        let stderr = "\
\u{280b} [0/6] [0s]\r\u{2819} [1/6] Fetching image [0s]\r[2/6] Unpacking image [0s]\n\
[3/6] Fetching kernel [0s]\n\
[4/6] Fetching init image [0s]\n\
[5/6] Unpacking init image [0s]\n\
\u{280b} [6/6] Starting container [0s]\r\u{2819} [6/6] Starting container [8s]\n\
Error: internalError: \"failed to bootstrap container vzrmcp-linux-vm\" (cause: \"mount\")\n";
        let msg = extract_container_error(stderr, "", Some(1));
        assert!(msg.contains("failed to bootstrap"), "got: {msg}");
        assert!(!msg.contains("[0/6]"), "progress leaked into error: {msg}");
        assert!(!msg.contains("[6/6] Starting container"), "progress leaked into error: {msg}");
    }

    #[test]
    fn load_prebuilt_image_invalidates_stale_cache() {
        let dir = temp_dir("prebuilt-cache");
        let vm_dir = dir.join("vm");
        fs::create_dir_all(&vm_dir).unwrap();
        let tar = vm_dir.join(PREBUILT_IMAGE_TAR);
        fs::write(&tar, b"fake-oci-tar").unwrap();
        let loaded_marker = dir.join("image-loaded.marker");
        let argv_log = dir.join("container-argv.log");
        let script = dir.join("container");
        fs::write(
            &script,
            format!(
                "#!/bin/sh\n\
                 echo \"$@\" >> '{log}'\n\
                 case \"$1\" in\n\
                 list) printf '[]' ;;\n\
                 image)\n\
                   if [ \"$2\" = \"load\" ]; then touch '{loaded}'; exit 0; fi\n\
                   if [ -f '{loaded}' ]; then printf '[{{\"configuration\":{{\"name\":\"{image}\"}}}}]'; else printf '[]'; fi\n\
                   ;;\n\
                 esac\n",
                log = argv_log.display(),
                loaded = loaded_marker.display(),
                image = IMAGE_TAG,
            ),
        )
        .unwrap();
        let mut perms = fs::metadata(&script).unwrap().permissions();
        perms.set_mode(0o755);
        fs::set_permissions(&script, perms).unwrap();

        let host = LinuxVmHost::with_options(vm_dir.clone(), 9395, Some(script));
        // Populate stale `false` cache entry.
        assert!(!host.image_present_uncached());
        let log = vm_dir.join("image-build.log");
        assert!(host.load_prebuilt_image(&log), "expected load_prebuilt_image to refresh stale cache");
        let argv = fs::read_to_string(&argv_log).unwrap();
        assert!(argv.contains("image load --input"), "argv: {argv}");
        assert!(!argv.contains("build"), "must not fall back to build: {argv}");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn launch_retries_once_on_transient_mount_error() {
        let dir = temp_dir("retry-mount");
        let vm_dir = dir.join("vm");
        let marker = dir.join("started.marker");
        let run_count = dir.join("run.count");
        let argv_log = dir.join("container-argv.log");
        let script = dir.join("container");
        fs::write(
            &script,
            format!(
                "#!/bin/sh\n\
                 echo \"$@\" >> '{log}'\n\
                 case \"$1\" in\n\
                 list) if [ -f '{marker}' ]; then printf '[{{\"id\":\"{name}\",\"configuration\":{{\"id\":\"{name}\"}}}}]'; else printf '[]'; fi ;;\n\
                 image) printf '[{{\"configuration\":{{\"name\":\"{image}\"}}}}]' ;;\n\
                 stop|delete) rm -f '{marker}' ;;\n\
                 run)\n\
                   if [ ! -f '{count}' ]; then\n\
                     echo 1 > '{count}'\n\
                     echo 'Error: internalError: \"mount\"' >&2\n\
                     exit 1\n\
                   fi\n\
                   echo 2 > '{count}'\n\
                   touch '{marker}'\n\
                   printf '%s\\n' '{name}'\n\
                   ;;\n\
                 esac\n",
                log = argv_log.display(),
                marker = marker.display(),
                count = run_count.display(),
                name = CONTAINER_NAME,
                image = IMAGE_TAG,
            ),
        )
        .unwrap();
        let mut perms = fs::metadata(&script).unwrap().permissions();
        perms.set_mode(0o755);
        fs::set_permissions(&script, perms).unwrap();

        let host = Arc::new(LinuxVmHost::with_options(vm_dir, 9396, Some(script)));
        let started = host.start();
        assert_eq!(started.get("ok").and_then(|v| v.as_bool()), Some(true));
        let deadline = Instant::now() + Duration::from_secs(6);
        while Instant::now() < deadline {
            if host.container_running_uncached() && matches!(*lock_unpoison(&host.activity), Activity::Idle) {
                break;
            }
            thread::sleep(Duration::from_millis(50));
        }
        assert!(host.container_running_uncached(), "expected container running after retry");
        assert_eq!(fs::read_to_string(&run_count).unwrap().trim(), "2", "expected exactly 2 run attempts");
        let _ = fs::remove_dir_all(&dir);
    }
}
