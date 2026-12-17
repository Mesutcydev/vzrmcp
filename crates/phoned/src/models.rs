//! Linux VM model host — local GGUF models running in Apple `container` micro-VMs.
//!
//! Each model runs in its own Linux VM (`container run`, Apple's Virtualization-based
//! container platform — no Docker), serving llama.cpp's OpenAI-compatible HTTP API on
//! a published port (default 7755) protected by the bridge bearer token.
//! The daemon only orchestrates the `container` CLI and `curl`; nothing here needs
//! external Rust crates.

use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, OpenOptions};
use std::io::{Read, Write};
use std::net::TcpStream;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

use phonecore::json::{self, JsonValue};

/// The llama.cpp server image, pulled for linux/arm64 on first use.
pub const IMAGE: &str = "ghcr.io/ggml-org/llama.cpp:server";
pub const DEFAULT_PORT: u16 = 7755;
pub const CONTAINER_PREFIX: &str = "vzrmcp-model-";
const PLATFORM: &str = "linux/arm64";

pub struct ModelSpec {
    pub id: &'static str,
    pub name: &'static str,
    pub family: &'static str,
    pub params: &'static str,
    pub quant: &'static str,
    pub file: &'static str,
    pub url: &'static str,
    pub bytes: u64,
    pub memory_mb: u64,
    pub cpus: u32,
    pub context: u32,
    pub alias: &'static str,
    pub summary: &'static str,
    pub license: &'static str,
}

/// Small, tool-calling-capable instruct models that fit a 16 GB Apple silicon Mac.
/// Sizes are the exact Hugging Face blob lengths so downloads can show real progress.
pub const CATALOG: &[ModelSpec] = &[
    ModelSpec {
        id: "qwen2.5-1.5b",
        name: "Qwen2.5 1.5B Instruct",
        family: "Qwen2.5",
        params: "1.5B",
        quant: "Q4_K_M",
        file: "qwen2.5-1.5b-instruct-q4_k_m.gguf",
        url: "https://huggingface.co/Qwen/Qwen2.5-1.5B-Instruct-GGUF/resolve/main/qwen2.5-1.5b-instruct-q4_k_m.gguf",
        bytes: 1_117_320_736,
        memory_mb: 4096,
        cpus: 4,
        context: 8192,
        alias: "qwen2.5-1.5b-instruct",
        summary: "Smallest and fastest — a good pick for quick chats and tool calls on any Mac.",
        license: "Apache-2.0",
    },
    ModelSpec {
        id: "qwen2.5-3b",
        name: "Qwen2.5 3B Instruct",
        family: "Qwen2.5",
        params: "3B",
        quant: "Q4_K_M",
        file: "qwen2.5-3b-instruct-q4_k_m.gguf",
        url: "https://huggingface.co/Qwen/Qwen2.5-3B-Instruct-GGUF/resolve/main/qwen2.5-3b-instruct-q4_k_m.gguf",
        bytes: 2_104_932_768,
        memory_mb: 5120,
        cpus: 4,
        context: 8192,
        alias: "qwen2.5-3b-instruct",
        summary: "Balanced quality and speed for answers, summaries and multi-step tool use.",
        license: "Apache-2.0",
    },
    ModelSpec {
        id: "qwen2.5-7b",
        name: "Qwen2.5 7B Instruct",
        family: "Qwen2.5",
        params: "7B",
        quant: "Q4_K_M",
        file: "Qwen2.5-7B-Instruct-Q4_K_M.gguf",
        url: "https://huggingface.co/bartowski/Qwen2.5-7B-Instruct-GGUF/resolve/main/Qwen2.5-7B-Instruct-Q4_K_M.gguf",
        bytes: 4_683_074_240,
        memory_mb: 7168,
        cpus: 4,
        context: 8192,
        alias: "qwen2.5-7b-instruct",
        summary: "Better reasoning and writing; needs about 5 GB of free memory and a few GB of disk.",
        license: "Apache-2.0",
    },
];

#[derive(Clone, Debug)]
enum Activity {
    Idle,
    Downloading { expected: u64, part: PathBuf, log: PathBuf, pid: u32 },
    PullingImage { log: PathBuf },
    Failed { message: String, log: Option<PathBuf> },
}

pub struct ModelHost {
    models_dir: PathBuf,
    port: u16,
    container_bin: Option<PathBuf>,
    api_key: Mutex<String>,
    activity: Mutex<BTreeMap<String, Activity>>,
    cancelled: Mutex<BTreeSet<String>>,
}

impl ModelHost {
    pub fn new() -> Self {
        Self::with_options(default_models_dir(), env_port(), None)
    }

    pub fn with_options(models_dir: PathBuf, port: u16, container_bin: Option<PathBuf>) -> Self {
        Self {
            models_dir,
            port,
            container_bin: container_bin.or_else(find_container_bin),
            api_key: Mutex::new(String::new()),
            activity: Mutex::new(BTreeMap::new()),
            cancelled: Mutex::new(BTreeSet::new()),
        }
    }

    pub fn set_api_key(&self, key: &str) {
        if !key.trim().is_empty() {
            *self.api_key.lock().unwrap() = key.trim().to_string();
        }
    }

    fn effective_key(&self) -> String {
        let key = self.api_key.lock().unwrap().clone();
        if key.is_empty() { "vzrmcp-local".to_string() } else { key }
    }

    pub fn port(&self) -> u16 {
        self.port
    }

    pub fn models_dir(&self) -> &Path {
        &self.models_dir
    }

    fn container(&self) -> Result<&Path, String> {
        self.container_bin
            .as_deref()
            .ok_or_else(|| "Apple container CLI not found. Install it with: brew install container".to_string())
    }

    // MARK: - Container queries

    fn running_containers(&self) -> Vec<String> {
        let Some(bin) = self.container_bin.as_deref() else { return Vec::new() };
        let Ok(out) = Command::new(bin).args(["list", "--format", "json"]).output() else { return Vec::new() };
        if !out.status.success() {
            return Vec::new();
        }
        let text = String::from_utf8_lossy(&out.stdout);
        let Ok(JsonValue::Array(items)) = json::parse(&text) else { return Vec::new() };
        items
            .iter()
            .filter_map(|it| {
                it.get("configuration")
                    .and_then(|c| c.get("id"))
                    .and_then(|v| v.as_str())
                    .or_else(|| it.get("id").and_then(|v| v.as_str()))
                    .map(|s| s.to_string())
            })
            .collect()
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
                .map(|c| format!("{} {}", c.get("name").and_then(|v| v.as_str()).unwrap_or(""), c.get("reference").and_then(|v| v.as_str()).unwrap_or("")))
                .unwrap_or_default();
            let reference = it.get("id").and_then(|v| v.as_str()).unwrap_or("");
            (configured.contains("llama.cpp") && configured.contains("server")) || reference.contains("llama.cpp")
        })
    }

    /// True when the llama.cpp server inside the VM answers `/v1/models` with 200
    /// using our bridge token.
    fn probe_ready(&self) -> bool {
        let Ok(addr) = format!("127.0.0.1:{}", self.port).parse() else { return false };
        let Ok(mut stream) = TcpStream::connect_timeout(&addr, Duration::from_millis(350)) else { return false };
        let _ = stream.set_read_timeout(Some(Duration::from_millis(700)));
        let _ = stream.set_write_timeout(Some(Duration::from_millis(400)));
        let request = format!(
            "GET /v1/models HTTP/1.1\r\nHost: 127.0.0.1:{}\r\nAuthorization: Bearer {}\r\nConnection: close\r\n\r\n",
            self.port,
            self.effective_key()
        );
        if stream.write_all(request.as_bytes()).is_err() {
            return false;
        }
        let mut buf = [0u8; 64];
        let Ok(n) = stream.read(&mut buf) else { return false };
        let head = String::from_utf8_lossy(&buf[..n]);
        head.starts_with("HTTP/1.1 200") || head.starts_with("HTTP/1.0 200")
    }

    fn gguf_path(&self, spec: &ModelSpec) -> PathBuf {
        self.models_dir.join(spec.file)
    }

    fn downloaded_bytes(&self, spec: &ModelSpec) -> u64 {
        fs::metadata(self.gguf_path(spec)).map(|m| m.len()).unwrap_or(0)
    }

    fn gguf_ready(&self, spec: &ModelSpec) -> bool {
        self.downloaded_bytes(spec) >= spec.bytes
    }

    // MARK: - Status

    fn model_entry(&self, spec: &ModelSpec, running: &[String], ready: bool, activity: Option<&Activity>) -> JsonValue {
        let container = container_name(spec.id);
        let is_running = running.iter().any(|n| n == &container);
        let downloaded = self.gguf_ready(spec);
        let mut state = "not_downloaded";
        let mut detail = String::new();
        let mut progress: Option<f64> = None;
        let mut reported_bytes = if downloaded { spec.bytes } else { 0 };

        match activity {
            Some(Activity::Downloading { expected, part, .. }) if !is_running => {
                let have = fs::metadata(part).map(|m| m.len()).unwrap_or(0);
                state = "downloading";
                reported_bytes = have;
                let pct = if *expected > 0 { (have as f64 / *expected as f64).clamp(0.0, 1.0) } else { 0.0 };
                progress = Some(pct);
                detail = format!("Downloading {} — {:.0}%", fmt_gb(*expected), pct * 100.0);
            }
            Some(Activity::PullingImage { .. }) if !is_running => {
                state = "pulling_image";
                reported_bytes = if downloaded { spec.bytes } else { 0 };
                detail = "Pulling the llama.cpp server image for the first Linux VM (one time).".to_string();
            }
            Some(Activity::Failed { message, .. }) if !is_running => {
                state = "error";
                reported_bytes = if downloaded { spec.bytes } else { 0 };
                detail = message.clone();
            }
            _ => {
                if is_running {
                    if ready {
                        state = "ready";
                        detail = format!("Ready — OpenAI-compatible endpoint on port {}.", self.port);
                    } else {
                        state = "starting";
                        detail = "Linux VM is up; llama.cpp is loading the model.".to_string();
                    }
                } else if downloaded {
                    state = "stopped";
                    detail = "Downloaded and stopped. Start it to open the Linux VM.".to_string();
                } else {
                    state = "not_downloaded";
                    detail = format!("Not downloaded yet — {} on first start.", fmt_gb(spec.bytes));
                }
            }
        }

        let mut entry = JsonValue::object(vec![
            ("id", JsonValue::String(spec.id.into())),
            ("name", JsonValue::String(spec.name.into())),
            ("family", JsonValue::String(spec.family.into())),
            ("params", JsonValue::String(spec.params.into())),
            ("quant", JsonValue::String(spec.quant.into())),
            ("file", JsonValue::String(spec.file.into())),
            ("alias", JsonValue::String(spec.alias.into())),
            ("summary", JsonValue::String(spec.summary.into())),
            ("license", JsonValue::String(spec.license.into())),
            ("bytes", JsonValue::Number(spec.bytes as f64)),
            ("memory_mb", JsonValue::Number(spec.memory_mb as f64)),
            ("context", JsonValue::Number(spec.context as f64)),
            ("cpus", JsonValue::Number(spec.cpus as f64)),
            ("container", JsonValue::String(container)),
            ("state", JsonValue::String(state.into())),
            ("detail", JsonValue::String(detail)),
            ("downloaded", JsonValue::Bool(downloaded)),
            ("downloaded_bytes", JsonValue::Number(reported_bytes as f64)),
            ("running", JsonValue::Bool(is_running)),
            ("ready", JsonValue::Bool(state == "ready")),
        ]);
        if let (JsonValue::Object(map)) = &mut entry {
            map.insert("progress".into(), progress.map(JsonValue::Number).unwrap_or(JsonValue::Null));
        }
        entry
    }

    pub fn status_json(&self) -> JsonValue {
        let running = self.running_containers();
        let ready = if running.is_empty() { false } else { self.probe_ready() };
        let activity = self.activity.lock().unwrap().clone();
        let models: Vec<JsonValue> = CATALOG
            .iter()
            .map(|spec| self.model_entry(spec, &running, ready, activity.get(spec.id)))
            .collect();
        let lan_ip = lan_ip();
        let bin_present = self.container_bin.is_some();
        let any_ready = models.iter().any(|m| m.get("ready").and_then(|v| v.as_bool()).unwrap_or(false));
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
                    ("image", JsonValue::String(IMAGE.into())),
                    ("image_present", JsonValue::Bool(self.image_present())),
                    ("port", JsonValue::Number(self.port as f64)),
                    ("models_dir", JsonValue::String(self.models_dir.display().to_string())),
                    ("lan_ip", JsonValue::String(lan_ip.clone())),
                    ("hint", JsonValue::String("Apple containers run each model in its own Linux VM. First start downloads the GGUF and the llama.cpp image. If `container run` mentions a kernel, run: container system kernel set --recommended".into())),
                ]),
            ),
            ("openai_base_url", JsonValue::String(format!("http://{}:{}/v1", lan_ip, self.port))),
            ("loopback_base_url", JsonValue::String(format!("http://127.0.0.1:{}/v1", self.port))),
            ("api_key_hint", JsonValue::String("Use the vzrmcp bearer token as the OpenAI API key.".into())),
            ("any_ready", JsonValue::Bool(any_ready)),
            ("models", JsonValue::Array(models)),
        ])
    }

    // MARK: - Start

    pub fn start(self: &Arc<Self>, args: &JsonValue) -> JsonValue {
        let Some(spec) = resolve_spec(args) else {
            return error_with_catalog("Unknown model id. Use one of the catalog ids from model_vm_list.");
        };

        if let Err(message) = self.container() {
            let mut status = self.status_json();
            attach(&mut status, "action", JsonValue::String("start".into()));
            attach(&mut status, "message", JsonValue::String(message.clone()));
            attach(&mut status, "error", JsonValue::String(message));
            return status;
        }

        let container = container_name(spec.id);
        let running = self.running_containers();
        let is_running = running.iter().any(|n| n == &container);

        // Already running or still busy from an earlier call: report and let the caller poll.
        {
            let act = self.activity.lock().unwrap();
            match act.get(spec.id) {
                Some(Activity::Downloading { .. }) | Some(Activity::PullingImage { .. }) => {
                    drop(act);
                    let mut status = self.status_json();
                    attach(&mut status, "action", JsonValue::String("start".into()));
                    attach(&mut status, "already", JsonValue::Bool(true));
                    attach(&mut status, "message", JsonValue::String("Already starting — the download and Linux VM boot continue in the background.".into()));
                    return status;
                }
                _ => {}
            }
        }
        if is_running {
            let mut status = self.status_json();
            attach(&mut status, "action", JsonValue::String("start".into()));
            attach(&mut status, "already", JsonValue::Bool(true));
            attach(&mut status, "message", JsonValue::String("This model is already running in its Linux VM.".into()));
            return status;
        }

        self.activity.lock().unwrap().insert(spec.id.to_string(), Activity::Idle);

        // Fresh download: curl into <file>.part, then rename and launch.
        if !self.gguf_ready(spec) {
            if let Err(message) = self.spawn_download(spec) {
                self.activity.lock().unwrap().insert(
                    spec.id.to_string(),
                    Activity::Failed { message: message.clone(), log: None },
                );
                let mut status = self.status_json();
                attach(&mut status, "action", JsonValue::String("start".into()));
                attach(&mut status, "error", JsonValue::String(message));
                return status;
            }
            thread::sleep(Duration::from_millis(60));
            let mut status = self.status_json();
            attach(&mut status, "action", JsonValue::String("start".into()));
            attach(&mut status, "message", JsonValue::String(format!(
                "Downloading {} ({}) and starting its Linux VM. Poll model_vm_list until state is ready.",
                spec.name,
                fmt_gb(spec.bytes)
            )));
            return status;
        }

        // Model file is here; get the image if this is the first VM, then launch.
        if !self.image_present() {
            let log = self.models_dir.join("image-pull.log");
            self.activity.lock().unwrap().insert(spec.id.to_string(), Activity::PullingImage { log: log.clone() });
            let host = Arc::clone(self);
            thread::spawn(move || host.pull_image_then_launch(spec, &log));
            let mut status = self.status_json();
            attach(&mut status, "action", JsonValue::String("start".into()));
            attach(&mut status, "message", JsonValue::String("Pulling the llama.cpp server image (one time), then booting the Linux VM.".into()));
            return status;
        }

        let launched = self.launch(spec);
        match launched {
            Ok(()) => {
                let mut status = self.status_json();
                attach(&mut status, "action", JsonValue::String("start".into()));
                attach(&mut status, "message", JsonValue::String(format!(
                    "Linux VM booting with {}. Poll model_vm_list until state is ready.",
                    spec.name
                )));
                status
            }
            Err(message) => {
                self.activity.lock().unwrap().insert(
                    spec.id.to_string(),
                    Activity::Failed { message: message.clone(), log: None },
                );
                let mut status = self.status_json();
                attach(&mut status, "action", JsonValue::String("start".into()));
                attach(&mut status, "error", JsonValue::String(message));
                status
            }
        }
    }

    fn spawn_download(self: &Arc<Self>, spec: &'static ModelSpec) -> Result<(), String> {
        fs::create_dir_all(&self.models_dir).map_err(|e| format!("Couldn't create the models folder: {e}"))?;
        let part = self.models_dir.join(format!("{}.part", spec.file));
        let log = self.models_dir.join(format!("{}-download.log", spec.id));
        let log_file = OpenOptions::new().create(true).write(true).truncate(true).open(&log).map_err(|e| format!("Couldn't open the download log: {e}"))?;
        let err_file = log_file.try_clone().map_err(|e| format!("Couldn't open the download log: {e}"))?;
        let child: Child = Command::new("/usr/bin/curl")
            .args(["-L", "--fail", "--retry", "3", "-C", "-", "-sS", "-o"])
            .arg(&part)
            .arg(spec.url)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::from(err_file))
            .spawn()
            .map_err(|e| format!("Couldn't start curl: {e}"))?;
        let pid = child.id();
        self.cancelled.lock().unwrap().remove(spec.id);
        self.activity.lock().unwrap().insert(
            spec.id.to_string(),
            Activity::Downloading { expected: spec.bytes, part: part.clone(), log: log.clone(), pid },
        );
        let host = Arc::clone(self);
        thread::spawn(move || {
            let mut child = child;
            let status = child.wait();
            let cancelled = host.cancelled.lock().unwrap().remove(spec.id);
            if cancelled {
                let _ = fs::remove_file(&part);
                host.activity.lock().unwrap().insert(spec.id.to_string(), Activity::Idle);
                return;
            }
            let ok = matches!(status, Ok(s) if s.success());
            if !ok {
                let _ = fs::remove_file(&part);
                let tail = tail_file(&log, 4);
                let code = status.ok().and_then(|s| s.code()).unwrap_or(-1);
                let message = if tail.is_empty() {
                    format!("Download failed (curl exit {code}).")
                } else {
                    format!("Download failed (curl exit {code}): {tail}")
                };
                host.activity.lock().unwrap().insert(
                    spec.id.to_string(),
                    Activity::Failed { message, log: Some(log.clone()) },
                );
                return;
            }
            let dest = host.gguf_path(spec);
            if let Err(e) = fs::rename(&part, &dest) {
                host.activity.lock().unwrap().insert(
                    spec.id.to_string(),
                    Activity::Failed { message: format!("Couldn't move the downloaded model into place: {e}"), log: Some(log.clone()) },
                );
                return;
            }
            host.finish_launch(spec);
        });
        Ok(())
    }

    /// Called on a background thread once the GGUF is present.
    fn finish_launch(self: &Arc<Self>, spec: &'static ModelSpec) {
        if !self.image_present() {
            let log = self.models_dir.join("image-pull.log");
            self.activity.lock().unwrap().insert(spec.id.to_string(), Activity::PullingImage { log: log.clone() });
            self.pull_image_then_launch(spec, &log);
            return;
        }
        self.activity.lock().unwrap().insert(spec.id.to_string(), Activity::Idle);
        if let Err(message) = self.launch(spec) {
            self.activity.lock().unwrap().insert(
                spec.id.to_string(),
                Activity::Failed { message, log: None },
            );
        }
    }

    fn pull_image_then_launch(self: &Arc<Self>, spec: &'static ModelSpec, log: &Path) {
        match self.pull_image(log) {
            Ok(()) => {
                self.activity.lock().unwrap().insert(spec.id.to_string(), Activity::Idle);
                if let Err(message) = self.launch(spec) {
                    self.activity.lock().unwrap().insert(
                        spec.id.to_string(),
                        Activity::Failed { message, log: None },
                    );
                }
            }
            Err(message) => {
                self.activity.lock().unwrap().insert(
                    spec.id.to_string(),
                    Activity::Failed { message, log: Some(log.to_path_buf()) },
                );
            }
        }
    }

    fn pull_image(&self, log: &Path) -> Result<(), String> {
        let bin = self.container()?;
        let out = Command::new(bin)
            .args(["image", "pull", "--platform", PLATFORM, "--progress", "none", IMAGE])
            .output()
            .map_err(|e| format!("Couldn't run container image pull: {e}"))?;
        let mut text = String::from_utf8_lossy(&out.stdout).to_string();
        let err = String::from_utf8_lossy(&out.stderr).to_string();
        if !err.trim().is_empty() {
            if !text.is_empty() && !text.ends_with('\n') {
                text.push('\n');
            }
            text.push_str(&err);
        }
        let _ = fs::write(log, &text);
        if out.status.success() {
            Ok(())
        } else {
            let tail = tail_text(&text, 3);
            Err(if tail.is_empty() {
                format!("Pulling the llama.cpp server image failed (exit {}).", out.status.code().unwrap_or(-1))
            } else {
                format!("Pulling the llama.cpp server image failed: {tail}")
            })
        }
    }

    fn launch(&self, spec: &'static ModelSpec) -> Result<(), String> {
        let bin = self.container()?;
        let key = self.effective_key();
        let name = container_name(spec.id);
        // Clear a stale container with the same name (stopped containers are removed by --rm).
        let _ = Command::new(bin).args(["stop", &name]).stdout(Stdio::null()).stderr(Stdio::null()).status();
        let mount = format!("type=bind,source={},target=/models,readonly", self.models_dir.display());
        let cpus = spec.cpus.to_string();
        let mem = format!("{}M", spec.memory_mb);
        let publish = format!("{}:8080", self.port);
        let model_path = format!("/models/{}", spec.file);
        let ctx = spec.context.to_string();
        let out = Command::new(bin)
            .args(["run", "-d", "--rm", "--platform", PLATFORM, "--name", &name, "-c", &cpus, "-m", &mem, "-p", &publish, "--mount", &mount, IMAGE, "-m", &model_path, "--host", "0.0.0.0", "--port", "8080", "--alias", spec.alias, "--api-key", &key, "-c", &ctx, "--jinja", "-np", "1"])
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

    // MARK: - Stop

    pub fn stop(self: &Arc<Self>, args: &JsonValue) -> JsonValue {
        let Some(spec) = resolve_spec(args) else {
            return error_with_catalog("Unknown model id. Use model_vm_list to see the catalog.");
        };

        let current = self.activity.lock().unwrap().get(spec.id).cloned();
        let message: String;
        if let Some(Activity::Downloading { pid, part, .. }) = current {
            self.cancelled.lock().unwrap().insert(spec.id.to_string());
            let _ = Command::new("/bin/kill").args(["-TERM", &pid.to_string()]).stdout(Stdio::null()).stderr(Stdio::null()).status();
            thread::sleep(Duration::from_millis(120));
            let _ = fs::remove_file(&part);
            self.activity.lock().unwrap().insert(spec.id.to_string(), Activity::Idle);
            message = "Download cancelled.".to_string();
        } else {
            let name = container_name(spec.id);
            if let Ok(bin) = self.container() {
                let _ = Command::new(bin).args(["stop", &name]).stdout(Stdio::null()).stderr(Stdio::null()).status();
            }
            self.activity.lock().unwrap().insert(spec.id.to_string(), Activity::Idle);
            message = format!("Stopped {}. The downloaded model file stays on this Mac.", spec.name);
        }

        let mut status = self.status_json();
        attach(&mut status, "action", JsonValue::String("stop".into()));
        attach(&mut status, "message", JsonValue::String(message));
        status
    }

    // MARK: - Logs

    pub fn logs(&self, args: &JsonValue) -> JsonValue {
        let Some(spec) = resolve_spec(args) else {
            return error_with_catalog("Unknown model id. Use model_vm_list to see the catalog.");
        };
        let lines = args.get("lines").and_then(|v| v.as_u64()).unwrap_or(40).clamp(1, 400) as usize;
        let current = self.activity.lock().unwrap().get(spec.id).cloned();
        let mut source = String::new();
        let text: String;
        match current {
            Some(Activity::Downloading { log, .. }) | Some(Activity::PullingImage { log }) => {
                source = log.display().to_string();
                text = tail_file(&log, lines);
            }
            Some(Activity::Failed { log: Some(log), .. }) => {
                source = log.display().to_string();
                text = tail_file(&log, lines);
            }
            _ => {
                let name = container_name(spec.id);
                if let Ok(bin) = self.container() {
                    match Command::new(bin).args(["logs", &name]).output() {
                        Ok(out) if out.status.success() => {
                            source = format!("container logs {name}");
                            text = tail_text(&format!("{}{}", String::from_utf8_lossy(&out.stdout), String::from_utf8_lossy(&out.stderr)), lines);
                        }
                        Ok(out) => {
                            source = format!("container logs {name}");
                            let combined = format!("{}{}", String::from_utf8_lossy(&out.stdout), String::from_utf8_lossy(&out.stderr));
                            text = if combined.trim().is_empty() { "No logs yet — the Linux VM is not running for this model.".into() } else { tail_text(&combined, lines) };
                        }
                        Err(e) => {
                            source = "unavailable".into();
                            text = format!("Couldn't read container logs: {e}");
                        }
                    }
                } else {
                    text = "Apple container CLI not found. Install it with: brew install container".into();
                }
            }
        }
        JsonValue::object(vec![
            ("ok", JsonValue::Bool(true)),
            ("id", JsonValue::String(spec.id.into())),
            ("source", JsonValue::String(source)),
            ("logs", JsonValue::String(text)),
        ])
    }
}

// MARK: - Helpers

pub fn container_name(id: &str) -> String {
    let mut out = String::from(CONTAINER_PREFIX);
    for ch in id.chars() {
        if ch.is_ascii_alphanumeric() {
            out.push(ch.to_ascii_lowercase());
        } else if !out.ends_with('-') {
            out.push('-');
        }
    }
    while out.ends_with('-') {
        out.pop();
    }
    out
}

fn resolve_spec(args: &JsonValue) -> Option<&'static ModelSpec> {
    let raw = args.get("id").and_then(|v| v.as_str()).unwrap_or("").trim();
    if raw.is_empty() {
        return None;
    }
    CATALOG
        .iter()
        .find(|s| s.id.eq_ignore_ascii_case(raw) || s.alias.eq_ignore_ascii_case(raw) || s.file.eq_ignore_ascii_case(raw))
}

fn attach(status: &mut JsonValue, key: &str, value: JsonValue) {
    if let JsonValue::Object(map) = status {
        map.insert(key.to_string(), value);
    }
}

fn error_with_catalog(message: &str) -> JsonValue {
    JsonValue::object(vec![
        ("ok", JsonValue::Bool(false)),
        ("error", JsonValue::String(message.into())),
        (
            "available",
            JsonValue::Array(CATALOG.iter().map(|s| JsonValue::String(s.id.into())).collect()),
        ),
    ])
}

fn fmt_gb(bytes: u64) -> String {
    format!("{:.2} GB", bytes as f64 / 1_000_000_000.0)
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
    std::env::var("VZRMCP_MODEL_PORT")
        .ok()
        .and_then(|v| v.trim().parse::<u16>().ok())
        .filter(|p| *p >= 1024)
        .unwrap_or(DEFAULT_PORT)
}

fn default_models_dir() -> PathBuf {
    if let Ok(explicit) = std::env::var("VZRMCP_MODELS_DIR") {
        if !explicit.trim().is_empty() {
            return PathBuf::from(explicit);
        }
    }
    let home = std::env::var("HOME").unwrap_or_else(|_| ".".into());
    PathBuf::from(home).join("Library/Application Support/vzrmcp/Models")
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

/// The Mac's LAN IPv4 address, so iPhones on the same Wi-Fi can reach the model.
fn lan_ip() -> String {
    if let Ok(explicit) = std::env::var("VZRMCP_LAN_IP") {
        if !explicit.trim().is_empty() {
            return explicit.trim().to_string();
        }
    }
    for iface in ["en0", "en1"] {
        if let Ok(out) = Command::new("/usr/sbin/ipconfig").args(["getifaddr", iface]).output() {
            if out.status.success() {
                let ip = String::from_utf8_lossy(&out.stdout).trim().to_string();
                if !ip.is_empty() {
                    return ip;
                }
            }
        }
    }
    "127.0.0.1".to_string()
}

// MARK: - Tests

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write as _;
    use std::os::unix::fs::PermissionsExt;

    fn temp_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("vzrmcp-models-{}-{}", tag, std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn catalog_ids_aliases_files_and_sizes_are_consistent() {
        let mut ids = BTreeSet::new();
        let mut aliases = BTreeSet::new();
        let mut files = BTreeSet::new();
        for spec in CATALOG {
            assert!(ids.insert(spec.id), "duplicate id {}", spec.id);
            assert!(aliases.insert(spec.alias), "duplicate alias {}", spec.alias);
            assert!(files.insert(spec.file), "duplicate file {}", spec.file);
            assert!(spec.url.starts_with("https://"), "{} must use https", spec.id);
            assert!(spec.bytes > 100_000_000, "{} size looks wrong", spec.id);
            assert!(spec.memory_mb >= 2048 && spec.cpus >= 1 && spec.context >= 4096);
            assert!(spec.id.chars().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '.' || c == '-'));
            assert_eq!(container_name(spec.id).chars().filter(|c| *c == '-').count() >= 1, true);
        }
    }

    #[test]
    fn container_names_are_dns_safe() {
        assert_eq!(container_name("qwen2.5-1.5b"), "vzrmcp-model-qwen2-5-1-5b");
        assert_eq!(container_name("Qwen 3"), "vzrmcp-model-qwen-3");
        assert!(container_name("x").starts_with(CONTAINER_PREFIX));
    }

    #[test]
    fn status_without_container_cli_reports_unavailable_and_catalog_states() {
        let dir = temp_dir("no-cli");
        let host = ModelHost::with_options(dir.clone(), 7799, None);
        // with_options(None) falls back to PATH lookup; force the missing case explicitly.
        let host = if host.container_bin.is_some() {
            let mut h = ModelHost::with_options(dir.clone(), 7799, None);
            h.container_bin = None;
            h
        } else {
            host
        };
        host.set_api_key("test-token");
        let status = host.status_json();
        assert_eq!(status.get("backend").and_then(|v| v.as_str()), Some("apple-container"));
        assert_eq!(status.get("runtime").and_then(|r| r.get("available")).and_then(|v| v.as_bool()), Some(false));
        assert!(status.get("openai_base_url").and_then(|v| v.as_str()).unwrap().ends_with(":7799/v1"));
        let models = status.get("models").and_then(|v| v.as_array()).unwrap();
        assert_eq!(models.len(), CATALOG.len());
        for m in models {
            assert_eq!(m.get("state").and_then(|v| v.as_str()), Some("not_downloaded"));
            assert_eq!(m.get("ready").and_then(|v| v.as_bool()), Some(false));
        }
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn fake_container_cli_drives_start_ready_stop_cycle() {
        // A fake `container` CLI: `list` reports the model VM once started.marker exists;
        // `image list` reports the llama.cpp image; `run` records its argv and writes the marker.
        let dir = temp_dir("fake-cli");
        let marker = dir.join("started.marker");
        let argv_log = dir.join("container-argv.log");
        let script = dir.join("container");
        fs::write(
            &script,
            format!(
                "#!/bin/sh\n\
                 echo \"$@\" >> '{log}'\n\
                 case \"$1\" in\n\
                 list) if [ -f '{marker}' ]; then printf '[{{\"id\":\"vzrmcp-model-qwen2-5-1-5b\",\"configuration\":{{\"id\":\"vzrmcp-model-qwen2-5-1-5b\"}}}}]'; else printf '[]'; fi ;;\n\
                 image) printf '[{{\"configuration\":{{\"name\":\"ghcr.io/ggml-org/llama.cpp:server\"}}}}]' ;;\n\
                 run) if [ \"$2\" = \"-d\" ]; then touch '{marker}'; fi; printf 'vzrmcp-model-qwen2-5-1-5b\\n' ;;\n\
                 stop) rm -f '{marker}' ;;\n\
                 logs) printf 'llama server listening on http://0.0.0.0:8080\\n' ;;\n\
                 esac\n",
                log = argv_log.display(),
                marker = marker.display(),
            ),
        )
        .unwrap();
        let mut perms = fs::metadata(&script).unwrap().permissions();
        perms.set_mode(0o755);
        fs::set_permissions(&script, perms).unwrap();

        // Sparse 1 GiB file stands in for the downloaded GGUF without using disk.
        let spec = &CATALOG[0];
        let gguf = dir.join(spec.file);
        let f = fs::File::create(&gguf).unwrap();
        f.set_len(spec.bytes).unwrap();
        let _ = std::io::Write::flush(&mut &f);

        let host = Arc::new(ModelHost::with_options(dir.clone(), 7798, Some(script.clone())));
        host.set_api_key("secret-bridge-token");

        let before = host.status_json();
        let models = before.get("models").and_then(|v| v.as_array()).unwrap();
        assert_eq!(models[0].get("state").and_then(|v| v.as_str()), Some("stopped"));
        assert_eq!(before.get("runtime").and_then(|r| r.get("image_present")).and_then(|v| v.as_bool()), Some(true));

        let args = json::parse(r#"{"id":"qwen2.5-1.5b"}"#).unwrap();
        let started = host.start(&args);
        assert_eq!(started.get("ok").and_then(|v| v.as_bool()), Some(true));
        let argv = fs::read_to_string(&argv_log).unwrap();
        assert!(argv.contains("run -d --rm --platform linux/arm64 --name vzrmcp-model-qwen2-5-1-5b"), "argv: {argv}");
        assert!(argv.contains("--api-key secret-bridge-token"), "argv: {argv}");
        assert!(argv.contains("linux/arm64") && argv.contains("qwen2.5-1.5b-instruct-q4_k_m.gguf"));
        assert!(argv.contains("-m /models/qwen2.5-1.5b-instruct-q4_k_m.gguf"));
        assert!(argv.contains("--alias qwen2.5-1.5b-instruct"));

        // Running container + nothing listening on 7798 => "starting".
        let running = host.status_json();
        let m = &running.get("models").and_then(|v| v.as_array()).unwrap()[0];
        assert_eq!(m.get("state").and_then(|v| v.as_str()), Some("starting"));
        assert_eq!(m.get("running").and_then(|v| v.as_bool()), Some(true));

        let logs = host.logs(&args);
        assert!(logs.get("logs").and_then(|v| v.as_str()).unwrap().contains("llama server listening"));

        let stopped = host.stop(&args);
        assert_eq!(stopped.get("ok").and_then(|v| v.as_bool()), Some(true));
        let after = host.status_json();
        let m2 = &after.get("models").and_then(|v| v.as_array()).unwrap()[0];
        assert_eq!(m2.get("state").and_then(|v| v.as_str()), Some("stopped"));
        assert_eq!(m2.get("ready").and_then(|v| v.as_bool()), Some(false));

        let unknown = host.start(&json::parse(r#"{"id":"nope"}"#).unwrap());
        assert_eq!(unknown.get("ok").and_then(|v| v.as_bool()), Some(false));
        assert!(unknown.get("available").and_then(|v| v.as_array()).map(|a| !a.is_empty()).unwrap_or(false));
        let _ = fs::remove_dir_all(&dir);
    }
}
