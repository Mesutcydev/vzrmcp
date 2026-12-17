//! Linux VM machine — a persistent Linux sandbox in an Apple `container` VM.
//!
//! One micro-VM per Mac (no Docker) with Python 3.12, a shell and headless
//! Chromium (Playwright) inside; a `/workspace` folder shared with the Mac; and
//! a small HTTP browser bridge published on the host's loopback only. Vezir's
//! API models and on-device models drive it through the `vm_*` / `browser_*`
//! MCP tools, and the macOS app shows its browser screen and command history.
//! Nothing here needs external Rust crates.

use std::fs::{self, OpenOptions};
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use phonecore::json::{self, JsonValue};

pub const IMAGE_TAG: &str = "vzrmcp-linux-vm:latest";
pub const CONTAINER_NAME: &str = "vzrmcp-linux-vm";
pub const BRIDGE_PORT: u16 = 9223;
pub const DEFAULT_DNS: &str = "1.1.1.1";
pub const WORKSPACE_MOUNT: &str = "/workspace";
pub const DEFAULT_CPUS: u32 = 2;
pub const DEFAULT_MEMORY_MB: u64 = 1024;
pub const DEFAULT_TIMEOUT_S: u64 = 30;
pub const MAX_TIMEOUT_S: u64 = 120;
pub const MAX_OUTPUT_BYTES: usize = 24_000;
pub const MAX_FILE_BYTES: usize = 200_000;
pub const HISTORY_LIMIT: usize = 8;

const DOCKERFILE: &str = include_str!("../assets/linux_vm/Dockerfile");
const BRIDGE_PY: &str = include_str!("../assets/linux_vm/browser_bridge.py");

pub const TOOL_NAMES: &[&str] = &[
    "vm_status",
    "vm_start",
    "vm_stop",
    "vm_exec",
    "vm_read_file",
    "vm_write_file",
    "vm_list_files",
    "browser_open",
    "browser_read",
    "browser_click",
    "browser_type",
    "browser_scroll",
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
    Failed { message: String },
}

pub struct LinuxVmHost {
    vm_dir: PathBuf,
    workspace: PathBuf,
    bridge_port: u16,
    container_bin: Option<PathBuf>,
    activity: Mutex<Activity>,
    history: Mutex<Vec<HistoryEntry>>,
    screen: Mutex<Option<(Vec<u8>, Instant)>>,
    /// Milliseconds timestamp of the last screen-changing browser action, so
    /// clients polling the preview card only refetch the screenshot when the
    /// page could have changed.
    screen_rev: Mutex<u64>,
}

impl LinuxVmHost {
    pub fn new() -> Self {
        Self::with_options(default_vm_dir(), env_port(), None)
    }

    pub fn with_options(vm_dir: PathBuf, bridge_port: u16, container_bin: Option<PathBuf>) -> Self {
        let workspace = vm_dir.join("workspace");
        let host = Self {
            vm_dir,
            workspace,
            bridge_port,
            container_bin: container_bin.or_else(find_container_bin),
            activity: Mutex::new(Activity::Idle),
            history: Mutex::new(Vec::new()),
            screen: Mutex::new(None),
            screen_rev: Mutex::new(0),
        };
        let loaded = host.load_history();
        *host.history.lock().unwrap() = loaded;
        host
    }

    fn history_path(&self) -> PathBuf {
        self.vm_dir.join("history.json")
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

    fn container(&self) -> Result<&Path, String> {
        self.container_bin
            .as_deref()
            .ok_or_else(|| "Apple container CLI not found. Install it with: brew install container".to_string())
    }

    // MARK: - Container queries

    fn container_running(&self) -> bool {
        let Some(bin) = self.container_bin.as_deref() else { return false };
        let Ok(out) = Command::new(bin).args(["list", "--format", "json"]).output() else { return false };
        if !out.status.success() {
            return false;
        }
        let text = String::from_utf8_lossy(&out.stdout);
        let Ok(JsonValue::Array(items)) = json::parse(&text) else { return false };
        items.iter().any(|it| {
            it.get("configuration")
                .and_then(|c| c.get("id"))
                .and_then(|v| v.as_str())
                .or_else(|| it.get("id").and_then(|v| v.as_str()))
                .map(|id| id == CONTAINER_NAME)
                .unwrap_or(false)
        })
    }

    fn image_present(&self) -> bool {
        let Some(bin) = self.container_bin.as_deref() else { return false };
        let Ok(out) = Command::new(bin).args(["image", "list", "--format", "json"]).output() else { return false };
        if !out.status.success() {
            return false;
        }
        let text = String::from_utf8_lossy(&out.stdout);
        let Ok(JsonValue::Array(items)) = json::parse(&text) else { return false };
        items.iter().any(|it| {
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
        })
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
        let running = self.container_running();
        let health = if running { self.bridge_health() } else { None };
        let browser_ready = health.is_some();
        let activity = self.activity.lock().unwrap().clone();
        let image_present = self.image_present();

        let (state, detail) = match &activity {
            Activity::BuildingImage { .. } if !running => (
                "building_image",
                "Building the Linux VM image (Python 3.12 + Chromium) — one time, a few minutes.".to_string(),
            ),
            Activity::Failed { message } if !running => ("error", message.clone()),
            _ => {
                if running {
                    if browser_ready {
                        ("running", "Linux VM is up — Chromium and the shell are ready.".to_string())
                    } else {
                        ("starting", "The Linux VM is booting; its browser and shell come up in a few seconds.".to_string())
                    }
                } else if image_present {
                    ("stopped", "Stopped. The /workspace files stay on this Mac.".to_string())
                } else {
                    ("not_created", "No Linux VM yet. Start it to build its image (one time, a few minutes).".to_string())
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
        let bin_present = self.container_bin.is_some();

        let history: Vec<JsonValue> = {
            let h = self.history.lock().unwrap();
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
            ("os", JsonValue::String("Linux arm64 · Debian (Python 3.12)".into())),
            ("runtime", JsonValue::String("Apple container".into())),
            ("image", JsonValue::String(IMAGE_TAG.into())),
            ("cpus", JsonValue::Number(DEFAULT_CPUS as f64)),
            ("memory_mb", JsonValue::Number(DEFAULT_MEMORY_MB as f64)),
            ("browser", JsonValue::String("Chromium headless · Playwright".into())),
            ("browser_ready", JsonValue::Bool(browser_ready)),
            ("browser_url", JsonValue::String(browser_url)),
            ("browser_title", JsonValue::String(browser_title)),
            ("screen_available", JsonValue::Bool(screen_available)),
            ("screen_rev", JsonValue::Number(self.screen_rev.lock().unwrap().clone() as f64)),
            ("workspace_path", JsonValue::String(WORKSPACE_MOUNT.into())),
            ("workspace_host", JsonValue::String(self.workspace.display().to_string())),
            ("history", JsonValue::Array(history)),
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
                        self.container_bin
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
        if let Err(message) = self.container() {
            let mut status = self.status_json();
            attach(&mut status, "action", JsonValue::String("start".into()));
            attach(&mut status, "error", JsonValue::String(message));
            return status;
        }
        if self.container_running() {
            let mut status = self.status_json();
            attach(&mut status, "action", JsonValue::String("start".into()));
            attach(&mut status, "already", JsonValue::Bool(true));
            attach(&mut status, "message", JsonValue::String("The Linux VM is already running.".into()));
            return status;
        }
        if matches!(*self.activity.lock().unwrap(), Activity::BuildingImage { .. }) {
            let mut status = self.status_json();
            attach(&mut status, "action", JsonValue::String("start".into()));
            attach(&mut status, "already", JsonValue::Bool(true));
            attach(&mut status, "message", JsonValue::String("The Linux VM image is still building.".into()));
            return status;
        }

        if let Err(e) = self.prepare_files() {
            let message = format!("Couldn't prepare the Linux VM folder: {e}");
            *self.activity.lock().unwrap() = Activity::Failed { message: message.clone() };
            let mut status = self.status_json();
            attach(&mut status, "action", JsonValue::String("start".into()));
            attach(&mut status, "error", JsonValue::String(message));
            return status;
        }

        if !self.image_present() {
            let log = self.vm_dir.join("image-build.log");
            *self.activity.lock().unwrap() = Activity::BuildingImage { log: log.clone() };
            let host = Arc::clone(self);
            thread::spawn(move || host.build_image_then_launch(&log));
            let mut status = self.status_json();
            attach(&mut status, "action", JsonValue::String("start".into()));
            attach(&mut status, "message", JsonValue::String(
                "Building the Linux VM image (Python 3.12 + Chromium) — one time, a few minutes. Poll vm_status until state is running.".into(),
            ));
            return status;
        }

        *self.activity.lock().unwrap() = Activity::Idle;
        match self.launch() {
            Ok(()) => {
                let mut status = self.status_json();
                attach(&mut status, "action", JsonValue::String("start".into()));
                attach(&mut status, "message", JsonValue::String(
                    "Linux VM is booting. Poll vm_status until state is running.".into(),
                ));
                status
            }
            Err(message) => {
                *self.activity.lock().unwrap() = Activity::Failed { message: message.clone() };
                let mut status = self.status_json();
                attach(&mut status, "action", JsonValue::String("start".into()));
                attach(&mut status, "error", JsonValue::String(message));
                status
            }
        }
    }

    pub fn stop(&self) -> JsonValue {
        let message: String;
        if self.container_running() {
            if let Ok(bin) = self.container() {
                let _ = Command::new(bin)
                    .args(["stop", CONTAINER_NAME])
                    .stdout(Stdio::null())
                    .stderr(Stdio::null())
                    .status();
            }
            message = "Linux VM stopped. The /workspace files stay on this Mac.".to_string();
        } else {
            message = "The Linux VM is not running.".to_string();
        }
        *self.activity.lock().unwrap() = Activity::Idle;
        if let Ok(mut s) = self.screen.lock() {
            *s = None;
        }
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

    fn build_image_then_launch(self: &Arc<Self>, log: &Path) {
        match self.build_image(log) {
            Ok(()) => {
                *self.activity.lock().unwrap() = Activity::Idle;
                if let Err(message) = self.launch() {
                    *self.activity.lock().unwrap() = Activity::Failed { message };
                }
            }
            Err(message) => {
                *self.activity.lock().unwrap() = Activity::Failed { message: message.clone() };
            }
        }
    }

    fn build_image(&self, log: &Path) -> Result<(), String> {
        let bin = self.container()?;
        let err_log = OpenOptions::new().create(true).write(true).truncate(true).open(log).ok();
        let mut out_file = OpenOptions::new().create(true).write(true).truncate(true).open(log).ok();
        let mut cmd = Command::new(bin);
        cmd.args([
            "build",
            "--dns",
            DEFAULT_DNS,
            "--platform",
            "linux/arm64",
            "-t",
            IMAGE_TAG,
            "-f",
            "Dockerfile",
        ])
        .arg(&self.vm_dir)
        .stdin(Stdio::null());
        if let Some(f) = out_file.take() {
            if let Ok(clone) = f.try_clone() {
                cmd.stdout(Stdio::from(f)).stderr(Stdio::from(clone));
            }
        }
        if err_log.is_none() {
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

    fn launch(&self) -> Result<(), String> {
        let bin = self.container()?;
        // Clear a stale container with the same name (stopped containers are removed by --rm).
        let _ = Command::new(bin)
            .args(["stop", CONTAINER_NAME])
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status();
        let mount = format!("type=bind,source={},target={}", self.workspace.display(), WORKSPACE_MOUNT);
        let publish = format!("127.0.0.1:{}:{}", self.bridge_port, self.bridge_port);
        let cpus = DEFAULT_CPUS.to_string();
        let mem = format!("{}M", DEFAULT_MEMORY_MB);
        let out = Command::new(bin)
            .args([
                "run", "-d", "--rm", "--platform", "linux/arm64", "--name", CONTAINER_NAME, "-c", &cpus,
                "-m", &mem, "-p", &publish, "--dns", DEFAULT_DNS, "--mount", &mount, IMAGE_TAG,
                "python3", "/workspace/.vzrmcp/browser_bridge.py",
            ])
            .output()
            .map_err(|e| format!("Couldn't run the Apple container CLI: {e}"))?;
        if out.status.success() {
            return Ok(());
        }
        let stderr = String::from_utf8_lossy(&out.stderr).trim().to_string();
        let stdout = String::from_utf8_lossy(&out.stdout).trim().to_string();
        let mut message = if stderr.is_empty() { stdout } else { stderr };
        if message.is_empty() {
            message = format!("container run exited with {}", out.status.code().unwrap_or(-1));
        }
        if message.to_lowercase().contains("kernel") && !message.contains("container system kernel") {
            message.push_str(" — run: container system kernel set --recommended");
        }
        Err(format!("Linux VM failed to start: {}", truncate_chars(&message, 420)))
    }

    // MARK: - History

    #[allow(clippy::too_many_arguments)]
    fn record(&self, source: &str, command: &str, exit_code: Option<i32>, duration_ms: u64, timed_out: bool, ok: bool, output: &str) {
        let mut h = self.history.lock().unwrap();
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
        let snapshot = h.clone();
        drop(h);
        self.save_history(&snapshot);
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

    // MARK: - Workspace files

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
        let target = self.workspace.join(&rel);
        if let Some(parent) = target.parent() {
            if let Err(e) = fs::create_dir_all(parent) {
                return error(&format!("Couldn't create the folder: {e}"));
            }
        }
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
        let target = self.workspace.join(&rel);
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

    pub fn list_files(&self, args: &JsonValue) -> JsonValue {
        let raw_path = args.get("path").and_then(|v| v.as_str()).unwrap_or("");
        let rel = match safe_rel_path(raw_path) {
            Ok(p) => p,
            Err(e) => return error(&e),
        };
        let root = if rel.as_os_str().is_empty() { self.workspace.clone() } else { self.workspace.join(&rel) };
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
                let Ok(meta) = fs::metadata(&path) else { continue };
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
                    if ok && (action == "open" || action == "click" || action == "type" || action == "back" || action == "reload" || action == "scroll" || action == "eval") {
                        if let Ok(mut s) = self.screen.lock() {
                            *s = None;
                        }
                        if let Ok(mut rev) = self.screen_rev.lock() {
                            *rev = now_millis();
                        }
                    }
                }
                value
            }
            Err(e) => error(&e),
        }
    }

    /// The VM's browser screen as PNG, cached for a moment so a polling card
    /// does not hammer the bridge.
    pub fn screen_png(&self) -> Option<Vec<u8>> {
        if !self.container_running() {
            return None;
        }
        {
            let cached = self.screen.lock().unwrap();
            if let Some((bytes, at)) = cached.as_ref() {
                if at.elapsed() < Duration::from_millis(450) {
                    return Some(bytes.clone());
                }
            }
        }
        let (head, body) = http_get(self.bridge_port, "/screenshot", 600, 8000).ok()?;
        if !head.contains(" 200 ") || body.is_empty() {
            return None;
        }
        let mut cached = self.screen.lock().unwrap();
        *cached = Some((body.clone(), Instant::now()));
        Some(body)
    }
}

// MARK: - Helpers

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
            Err(_) => break,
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
                thread::sleep(Duration::from_millis(40));
            }
            Err(e) => return Err(format!("Couldn't wait for the command: {e}")),
        }
    }
    let _ = t_out.join();
    let _ = t_err.join();
    let stdout = out_buf.lock().unwrap().clone();
    let stderr = err_buf.lock().unwrap().clone();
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
        let host = LinuxVmHost::with_options(dir.clone(), 9391, None);
        let mut host = host;
        host.container_bin = None;
        let status = host.status_json();
        assert_eq!(status.get("backend").and_then(|v| v.as_str()), Some("apple-container"));
        assert_eq!(status.get("runtime").and_then(|r| r.get("available")).and_then(|v| v.as_bool()), Some(false));
        let machine = status.get("machine").unwrap();
        assert_eq!(machine.get("state").and_then(|v| v.as_str()), Some("not_created"));
        assert_eq!(machine.get("cpus").and_then(|v| v.as_u64()), Some(DEFAULT_CPUS as u64));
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
        let argv = fs::read_to_string(&argv_log).unwrap();
        assert!(argv.contains("run -d --rm --platform linux/arm64 --name vzrmcp-linux-vm"), "argv: {argv}");
        assert!(argv.contains("127.0.0.1:9392:9392"), "bridge must be loopback-only: {argv}");
        assert!(argv.contains("--dns 1.1.1.1"), "argv: {argv}");
        assert!(argv.contains("python3 /workspace/.vzrmcp/browser_bridge.py"), "argv: {argv}");
        assert_eq!(started.get("ok").and_then(|v| v.as_bool()), Some(true));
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
        let read = host.read_file(&json::parse(r#"{"path":"notes/hello.txt"}"#).unwrap());
        assert_eq!(read.get("text").and_then(|v| v.as_str()), Some("hello from tests"));
        let traversal = host.read_file(&json::parse(r#"{"path":"../secret"}"#).unwrap());
        assert_eq!(traversal.get("ok").and_then(|v| v.as_bool()), Some(false));
        let list = host.list_files(&json::parse(r#"{"path":""}"#).unwrap());
        let entries = list.get("entries").and_then(|v| v.as_array()).unwrap();
        let paths: Vec<&str> = entries.iter().filter_map(|e| e.get("path").and_then(|v| v.as_str())).collect();
        assert!(paths.contains(&"notes/hello.txt"), "entries: {paths:?}");
        assert!(!paths.iter().any(|p| p.contains(".vzrmcp")), "hidden helper files must not be listed: {paths:?}");

        // History has the newest first: write_file, then exec.
        let history = host.status_json();
        let items = history.get("machine").and_then(|m| m.get("history")).and_then(|v| v.as_array()).unwrap();
        assert_eq!(items.len(), 2);
        // Oldest first, so `history.last` is the newest command.
        assert_eq!(items[0].get("source").and_then(|v| v.as_str()), Some("shell"));
        assert_eq!(items[1].get("source").and_then(|v| v.as_str()), Some("write_file"));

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
        assert_eq!(kept.len(), 2);
        assert_eq!(kept[0].get("command").and_then(|v| v.as_str()), Some("uname -a"));
        assert_eq!(kept[1].get("command").and_then(|v| v.as_str()).map(|c| c.contains("notes/hello.txt")), Some(true));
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
}
