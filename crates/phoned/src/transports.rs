//! Host-side pluggable live device transports:
//! - ContinuityMirrorTransport: Real macOS iPhone Mirroring via `continuity-adapter` (ScreenCaptureKit + Vision OCR + CGEvent)
//! - SimCtlTransport: Real booted iOS Simulator via `xcrun simctl` + `continuity-adapter` Vision OCR & actuation
//! - CoreDeviceTransport: Real USB/Wi-Fi iOS 17–27 phones via `xcrun devicectl` (+ optional LeanAXSidecar HTTP bridge)
//! - VirtualDemoTransport: Deterministic built-in demo phone for offline testing & CI

use std::env;
use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdout, Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

static TMP_SEQ: AtomicU64 = AtomicU64::new(1);

fn unique_temp_path(prefix: &str, ext: &str) -> PathBuf {
    let n = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let pid = std::process::id();
    std::env::temp_dir().join(format!("{prefix}_{pid}_{n}.{ext}"))
}

use phonecore::json::{self, JsonValue};
use phonecore::redactor;
use phonecore::schema::{
    ActionCommand, ActionTarget, CapabilityFlags, ElementSource, NormalizedRect, ScreenSnapshot,
    UiElement,
};
use phonecore::tile_hash::TileGridHash;
use phonecore::transport::{ActionOutcome, DeviceDescriptor, DeviceTransport, TransportError};

/// Locates the bundled or locally compiled `continuity-adapter` macOS helper binary.
pub fn find_continuity_adapter() -> Option<PathBuf> {
    if let Ok(explicit) = env::var("VZRMCP_CONTINUITY_ADAPTER") {
        let p = PathBuf::from(explicit);
        if p.is_file() {
            return Some(p);
        }
    }
    if let Ok(exe) = env::current_exe() {
        if let Some(dir) = exe.parent() {
            let sibling = dir.join("continuity-adapter");
            if sibling.is_file() {
                return Some(sibling);
            }
        }
    }
    let candidates = [
        "apple/PhoneUseKit/.build/release/continuity-adapter",
        "apple/PhoneUseKit/.build/debug/continuity-adapter",
    ];
    for c in candidates {
        let p = PathBuf::from(c);
        if p.is_file() {
            return Some(p);
        }
    }
    None
}

/// Locates `pymobiledevice3`, which drives the physical iPhone's CoreDevice HID
/// (touch, drag, buttons, keyboard) over Xcode's tunnel without Screen Recording
/// or Accessibility TCC permissions and without a DeviceHub / Mirroring window.
pub fn find_pymobiledevice3() -> Option<PathBuf> {
    if let Ok(explicit) = env::var("VZRMCP_PYMOBILEDEVICE3") {
        let p = PathBuf::from(explicit);
        if p.is_file() {
            return Some(p);
        }
    }
    if let Ok(home) = env::var("HOME") {
        let p = PathBuf::from(home).join(".local/bin/pymobiledevice3");
        if p.is_file() {
            return Some(p);
        }
    }
    for c in [
        "/opt/homebrew/bin/pymobiledevice3",
        "/usr/local/bin/pymobiledevice3",
        "/usr/bin/pymobiledevice3",
    ] {
        let p = PathBuf::from(c);
        if p.is_file() {
            return Some(p);
        }
    }
    if let Ok(path) = env::var("PATH") {
        for dir in path.split(':') {
            let p = PathBuf::from(dir).join("pymobiledevice3");
            if p.is_file() {
                return Some(p);
            }
        }
    }
    None
}

struct TempPathGuard(PathBuf);
impl Drop for TempPathGuard {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.0);
    }
}

struct HidWorker {
    device_udid: Option<String>,
    child: Child,
    stdin: std::process::ChildStdin,
    stdout: BufReader<ChildStdout>,
}

impl Drop for HidWorker {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

static HID_WORKER: OnceLock<Mutex<Option<HidWorker>>> = OnceLock::new();

fn pym3_python(bin: &Path) -> Option<PathBuf> {
    let first = std::fs::read_to_string(bin).ok()?.lines().next()?.trim().to_string();
    let shebang = first.strip_prefix("#!")?.trim();
    let interpreter = shebang.split_whitespace().next()?;
    let path = PathBuf::from(interpreter);
    if path.is_file() && interpreter.contains("python") { Some(path) } else { None }
}

/// Sends one JSON-line command to the warm CoreDevice HID worker, spawning it
/// lazily. Returns Err so callers can fall back to the one-shot CLI path.
fn run_hid_worker(request: &str, device_udid: Option<&str>) -> Result<(), String> {
    let slot = HID_WORKER.get_or_init(|| Mutex::new(None));
    let mut guard = slot.lock().unwrap_or_else(|e| e.into_inner());
    let desired_udid = device_udid.filter(|s| !s.is_empty()).map(str::to_string);
    let mut needs_spawn = guard.is_none();
    if !needs_spawn {
        if let Some(worker) = guard.as_mut() {
            if worker.device_udid != desired_udid {
                needs_spawn = true;
            } else if matches!(worker.child.try_wait(), Ok(Some(_)) | Err(_)) {
                needs_spawn = true;
            }
        }
    }
    if needs_spawn {
        // Dropping the old worker kills and reaps it via HidWorker::drop.
        *guard = None;
        let bin = find_pymobiledevice3().ok_or_else(|| "pymobiledevice3 not found".to_string())?;
        let python = pym3_python(&bin).ok_or_else(|| "pymobiledevice3 python not found".to_string())?;
        let script = env::temp_dir().join(format!("vzrmcp-hid-worker-{}.py", std::process::id()));
        std::fs::write(&script, include_str!("../assets/hid_worker.py"))
            .map_err(|e| format!("Couldn't write the HID worker script: {e}"))?;
        let mut cmd = Command::new(&python);
        cmd.arg(&script)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null());
        if let Some(ref udid) = desired_udid {
            cmd.env("VZRMCP_DEVICE_UDID", udid);
        }
        let mut child = cmd
            .spawn()
            .map_err(|e| format!("Couldn't start the HID worker: {e}"))?;
        let stdin = match child.stdin.take() {
            Some(s) => s,
            None => {
                let _ = child.kill();
                let _ = child.wait();
                return Err("HID worker has no stdin".to_string());
            }
        };
        let stdout = match child.stdout.take() {
            Some(s) => s,
            None => {
                let _ = child.kill();
                let _ = child.wait();
                return Err("HID worker has no stdout".to_string());
            }
        };
        let mut reader = BufReader::new(stdout);
        let mut ready = String::new();
        if let Err(e) = reader.read_line(&mut ready) {
            let _ = child.kill();
            let _ = child.wait();
            return Err(format!("HID worker did not start: {e}"));
        }
        if !ready.contains("\"ready\": true") && !ready.contains("\"ready\":true") {
            let _ = child.kill();
            let _ = child.wait();
            return Err(format!("HID worker did not become ready: {}", ready.trim()));
        }
        *guard = Some(HidWorker {
            device_udid: desired_udid,
            child,
            stdin,
            stdout: reader,
        });
    }
    let response_result: Result<String, String> = {
        let Some(worker) = guard.as_mut() else { return Err("HID worker missing".into()); };
        if let Err(e) = writeln!(worker.stdin, "{request}").and_then(|_| worker.stdin.flush()) {
            Err(format!("HID worker write failed: {e}"))
        } else {
            let mut line = String::new();
            match worker.stdout.read_line(&mut line) {
                Ok(0) => Err("HID worker closed".into()),
                Ok(_) => Ok(line),
                Err(e) => Err(format!("HID worker read failed: {e}")),
            }
        }
    };
    let response = match response_result {
        Ok(line) => line,
        Err(err) => {
            // Clear and reap broken worker so the next call respawns cleanly.
            *guard = None;
            return Err(err);
        }
    };
    if response.contains("\"ok\": true") || response.contains("\"ok\":true") {
        Ok(())
    } else {
        *guard = None;
        Err(format!("HID worker error: {}", response.trim()))
    }
}

fn run_pym3(args: &[String], label: &str) -> Result<String, TransportError> {
    let bin = find_pymobiledevice3().ok_or_else(|| {
        TransportError::NotConnected(
            "pymobiledevice3 not found (install with: pipx install pymobiledevice3)".into(),
        )
    })?;
    let out = Command::new(&bin)
        .args(args)
        .output()
        .map_err(|e| TransportError::ExecutionFailed(format!("Failed to launch pymobiledevice3: {e}")))?;
    let stdout = String::from_utf8_lossy(&out.stdout).trim().to_string();
    let stderr = String::from_utf8_lossy(&out.stderr).trim().to_string();
    if !out.status.success() {
        let detail = if !stderr.is_empty() { stderr } else { stdout };
        let tail: Vec<&str> = detail.lines().rev().take(2).collect();
        let mut tail: Vec<&str> = tail.into_iter().rev().collect();
        if tail.is_empty() {
            tail.push("no error output");
        }
        let msg: String = tail.join(" | ").chars().take(260).collect();
        return Err(TransportError::ExecutionFailed(format!("{label} failed: {msg}")));
    }
    Ok(stdout)
}

fn norm_to_unit(v: u16) -> String {
    format!("{:.3}", (v.min(1000) as f64) / 1000.0)
}

/// Runs a CoreDevice HID action through pymobiledevice3. Returns `Ok(None)` for
/// actions that pymobiledevice3 does not cover (caller falls back to adapter).
fn run_pym3_coredevice(
    action: &ActionCommand,
    latest: Option<&ScreenSnapshot>,
    seq: u64,
    device_udid: Option<&str>,
) -> Result<Option<ActionOutcome>, TransportError> {
    if find_pymobiledevice3().is_none() {
        return Ok(None);
    }
    let arg = |s: &str| s.to_string();
    match action {
        ActionCommand::Tap { target } => {
            let (x, y) = resolve_target_point(target, latest)?;
            let warm = format!("{{\"op\":\"tap\",\"x\":{},\"y\":{},\"hold\":0.05}}", norm_to_unit(x), norm_to_unit(y));
            if run_hid_worker(&warm, device_udid).is_err() {
                let args = vec![
                    arg("developer"), arg("core-device"), arg("hid"), arg("tap"),
                    norm_to_unit(x), norm_to_unit(y),
                ];
                run_pym3(&args, "CoreDevice tap")?;
            }
            Ok(Some(ActionOutcome {
                ok: true,
                message: format!("Tapped ({x}, {y}) on physical iPhone via CoreDevice HID."),
                frame_seq: seq,
            }))
        }
        ActionCommand::LongPress { target, duration_ms } => {
            let (x, y) = resolve_target_point(target, latest)?;
            let hold = format!("{:.2}", (*duration_ms as f64 / 1000.0).clamp(0.05, 5.0));
            let warm = format!("{{\"op\":\"tap\",\"x\":{},\"y\":{},\"hold\":{hold}}}", norm_to_unit(x), norm_to_unit(y));
            if run_hid_worker(&warm, device_udid).is_err() {
                let args = vec![
                    arg("developer"), arg("core-device"), arg("hid"), arg("tap"),
                    arg("--hold"), hold.clone(), norm_to_unit(x), norm_to_unit(y),
                ];
                run_pym3(&args, "CoreDevice long press")?;
            }
            Ok(Some(ActionOutcome {
                ok: true,
                message: format!("Long-pressed ({x}, {y}) for {duration_ms}ms."),
                frame_seq: seq,
            }))
        }
        ActionCommand::Swipe { from_x, from_y, to_x, to_y, duration_ms } => {
            let secs = format!("{:.2}", (*duration_ms as f64 / 1000.0).clamp(0.05, 3.0));
            let warm = format!(
                "{{\"op\":\"drag\",\"x1\":{},\"y1\":{},\"x2\":{},\"y2\":{},\"duration\":{secs}}}",
                norm_to_unit(*from_x), norm_to_unit(*from_y), norm_to_unit(*to_x), norm_to_unit(*to_y)
            );
            if run_hid_worker(&warm, device_udid).is_err() {
                let args = vec![
                    arg("developer"), arg("core-device"), arg("hid"), arg("drag"),
                    arg("--duration"), secs, norm_to_unit(*from_x), norm_to_unit(*from_y),
                    norm_to_unit(*to_x), norm_to_unit(*to_y),
                ];
                run_pym3(&args, "CoreDevice swipe")?;
            }
            Ok(Some(ActionOutcome {
                ok: true,
                message: format!("Swiped ({from_x},{from_y}) -> ({to_x},{to_y}) on physical iPhone."),
                frame_seq: seq,
            }))
        }
        ActionCommand::TypeText { text, submit } => {
            let mut payload = text.clone();
            if *submit {
                payload.push('\n');
            }
            let args = vec![
                arg("developer"), arg("core-device"), arg("universal-hid-service"),
                arg("type"), arg("--"), payload,
            ];
            run_pym3(&args, "CoreDevice type")?;
            Ok(Some(ActionOutcome {
                ok: true,
                message: format!("Typed {} chars on physical iPhone (submit={submit}).", text.chars().count()),
                frame_seq: seq,
            }))
        }
        ActionCommand::PressButton { button } => {
            let name = match button {
                phonecore::schema::HardwareButton::Home => "home",
                phonecore::schema::HardwareButton::Lock => "lock",
                phonecore::schema::HardwareButton::VolumeUp => "volume-up",
                phonecore::schema::HardwareButton::VolumeDown => "volume-down",
                phonecore::schema::HardwareButton::Siri => "siri",
                phonecore::schema::HardwareButton::Action => return Ok(None),
            };
            let warm = format!("{{\"op\":\"button\",\"name\":\"{name}\"}}");
            if run_hid_worker(&warm, device_udid).is_err() {
                let args = vec![
                    arg("developer"), arg("core-device"), arg("hid"), arg("button"),
                    arg(name), arg("press"),
                ];
                run_pym3(&args, "CoreDevice button")?;
            }
            Ok(Some(ActionOutcome {
                ok: true,
                message: format!("Pressed physical button '{name}' on iPhone."),
                frame_seq: seq,
            }))
        }
        _ => Ok(None),
    }
}

fn parse_adapter_snapshot(
    raw_json: &str,
    fallback_device: &str,
    fallback_transport: &str,
    seq: u64,
    last_hash: &Mutex<Option<TileGridHash>>,
) -> Result<ScreenSnapshot, TransportError> {
    let parsed = json::parse(raw_json)
        .map_err(|e| TransportError::ExecutionFailed(format!("Invalid adapter JSON: {e}")))?;
    if let Some(err) = parsed.get("error").and_then(|v| v.as_str()) {
        return Err(TransportError::NotConnected(err.to_string()));
    }

    let mut elements = Vec::new();
    if let Some(arr) = parsed.get("elements").and_then(|v| v.as_array()) {
        for item in arr {
            let ref_id = item.get("ref").and_then(|v| v.as_str()).unwrap_or("e0").to_string();
            let role = item.get("role").and_then(|v| v.as_str()).unwrap_or("text").to_string();
            let label = item.get("label").and_then(|v| v.as_str()).unwrap_or("").to_string();
            let is_secure = item.get("isSecure").or_else(|| item.get("is_secure")).and_then(|v| v.as_bool()).unwrap_or(false);
            let source = match item.get("source").and_then(|v| v.as_str()).unwrap_or("ocr") {
                "ax" => ElementSource::Accessibility,
                "contour" => ElementSource::VisionContour,
                "intent" => ElementSource::AppIntent,
                _ => ElementSource::Ocr,
            };
            let box_arr = item.get("box").and_then(|v| v.as_array());
            let bounds = if let Some(b) = box_arr {
                if b.len() == 4 {
                    NormalizedRect::new(
                        b[0].as_u64().unwrap_or(0) as u16,
                        b[1].as_u64().unwrap_or(0) as u16,
                        b[2].as_u64().unwrap_or(0) as u16,
                        b[3].as_u64().unwrap_or(0) as u16,
                    )
                } else {
                    NormalizedRect::new(0, 0, 0, 0)
                }
            } else {
                NormalizedRect::new(0, 0, 0, 0)
            };

            elements.push(UiElement {
                ref_id,
                role,
                label,
                value: None,
                bounds,
                source,
                is_secure,
                enabled: true,
            });
        }
    }

    let screenshot_b64 = parsed
        .get("screenshot_b64")
        .and_then(|v| v.as_str())
        .map(|s| s.to_string());

    let hash_inputs: Vec<(NormalizedRect, &str)> = elements
        .iter()
        .map(|e| (e.bounds, e.label.as_str()))
        .collect();
    let grid = TileGridHash::from_elements(&hash_inputs);
    let mut prev = last_hash.lock().unwrap();
    let changed_tiles = match prev.as_ref() {
        Some(old) => old.diff(&grid, 0, true),
        None => vec![],
    };
    let screen_hash = grid.compact_fingerprint(true);
    *prev = Some(grid);

    let mut snap = ScreenSnapshot {
        version: "1.0".into(),
        device_id: parsed
            .get("device_id")
            .and_then(|v| v.as_str())
            .unwrap_or(fallback_device)
            .to_string(),
        transport: parsed
            .get("transport")
            .and_then(|v| v.as_str())
            .unwrap_or(fallback_transport)
            .to_string(),
        frame_seq: seq,
        screen_hash,
        changed_tiles,
        active_app: None,
        elements,
        redactions: vec![],
        screenshot_b64,
    };
    redactor::redact_snapshot(&mut snap, true);
    Ok(snap)
}

fn resolve_target_point(target: &ActionTarget, latest: Option<&ScreenSnapshot>) -> Result<(u16, u16), TransportError> {
    match target {
        ActionTarget::Point { x, y } => Ok((*x, *y)),
        ActionTarget::Ref(ref_id) => {
            let snap = latest.ok_or_else(|| TransportError::ExecutionFailed("No snapshot available to resolve ref".into()))?;
            let el = snap
                .find_by_ref(ref_id)
                .ok_or_else(|| TransportError::ExecutionFailed(format!("Element ref '{ref_id}' not found")))?;
            Ok(el.bounds.center())
        }
    }
}

fn run_adapter_act(
    adapter: &PathBuf,
    target_flag: &str,
    action: &ActionCommand,
    latest: Option<&ScreenSnapshot>,
    seq: u64,
) -> Result<ActionOutcome, TransportError> {
    let mut cmd = Command::new(adapter);
    match action {
        ActionCommand::Tap { target } => {
            let (x, y) = resolve_target_point(target, latest)?;
            cmd.args(["tap", &x.to_string(), &y.to_string(), "--target", target_flag]);
        }
        ActionCommand::LongPress { target, duration_ms } => {
            let (x, y) = resolve_target_point(target, latest)?;
            let dur = (*duration_ms).clamp(150, 5000);
            cmd.args([
                "swipe",
                &x.to_string(),
                &y.to_string(),
                &x.to_string(),
                &y.to_string(),
                &dur.to_string(),
                "--target",
                target_flag,
            ]);
        }
        ActionCommand::Swipe {
            from_x,
            from_y,
            to_x,
            to_y,
            duration_ms,
        } => {
            cmd.args([
                "swipe",
                &from_x.to_string(),
                &from_y.to_string(),
                &to_x.to_string(),
                &to_y.to_string(),
                &duration_ms.to_string(),
                "--target",
                target_flag,
            ]);
        }
        ActionCommand::TypeText { text, submit } => {
            cmd.args(["type", text, "--target", target_flag]);
            if *submit {
                cmd.arg("--submit");
            }
        }
        ActionCommand::PressButton { button } => {
            cmd.args(["button", button.as_str(), "--target", target_flag]);
        }
        ActionCommand::Wait { duration_ms } => {
            std::thread::sleep(std::time::Duration::from_millis((*duration_ms).min(10_000) as u64));
            return Ok(ActionOutcome {
                ok: true,
                message: format!("Waited {duration_ms}ms."),
                frame_seq: seq,
            });
        }
        ActionCommand::Observe => {
            return Ok(ActionOutcome {
                ok: true,
                message: "Observed.".into(),
                frame_seq: seq,
            });
        }
        other => {
            return Err(TransportError::Unsupported(format!(
                "Action '{}' not supported on {target_flag} adapter",
                other.kind_name()
            )));
        }
    }

    let out = cmd
        .output()
        .map_err(|e| TransportError::ExecutionFailed(format!("Failed to launch continuity-adapter: {e}")))?;
    let stdout = String::from_utf8_lossy(&out.stdout).trim().to_string();
    let parsed: Option<JsonValue> = json::parse(&stdout).ok();
    let ok = parsed
        .as_ref()
        .and_then(|v| v.get("ok"))
        .and_then(|v| v.as_bool())
        .unwrap_or(out.status.success());
    let msg = parsed
        .as_ref()
        .and_then(|v| v.get("message").or_else(|| v.get("error")))
        .and_then(|v| v.as_str())
        .unwrap_or(if ok { "Action executed." } else { "Action failed." })
        .to_string();

    if !ok {
        return Err(TransportError::ExecutionFailed(msg));
    }
    Ok(ActionOutcome {
        ok: true,
        message: msg,
        frame_seq: seq,
    })
}

// MARK: - 1. macOS Continuity Mirroring Transport (Live Physical iPhone, Zero Installs)

pub struct ContinuityMirrorTransport {
    frame_seq: AtomicU64,
    last_hash: Mutex<Option<TileGridHash>>,
}

impl ContinuityMirrorTransport {
    pub fn new() -> Self {
        Self {
            frame_seq: AtomicU64::new(0),
            last_hash: Mutex::new(None),
        }
    }

    pub fn is_window_visible() -> bool {
        const TTL: Duration = Duration::from_secs(3);
        static CACHE: OnceLock<Mutex<Option<(Instant, bool)>>> = OnceLock::new();
        static FETCH_LOCK: OnceLock<Mutex<()>> = OnceLock::new();
        let cache = CACHE.get_or_init(|| Mutex::new(None));
        if let Ok(guard) = cache.lock() {
            if let Some((ts, visible)) = *guard {
                if ts.elapsed() < TTL {
                    return visible;
                }
            }
        }
        let _fetch = FETCH_LOCK.get_or_init(|| Mutex::new(())).lock().unwrap_or_else(|e| e.into_inner());
        if let Ok(guard) = cache.lock() {
            if let Some((ts, visible)) = *guard {
                if ts.elapsed() < TTL {
                    return visible;
                }
            }
        }
        let visible = find_continuity_adapter()
            .and_then(|adapter| Command::new(adapter).args(["locate", "--target", "mirror"]).output().ok())
            .and_then(|out| {
                let text = String::from_utf8_lossy(&out.stdout);
                json::parse(text.trim()).ok()
            })
            .and_then(|v| v.get("found").and_then(|f| f.as_bool()))
            .unwrap_or(false);
        if let Ok(mut guard) = cache.lock() {
            *guard = Some((Instant::now(), visible));
        }
        visible
    }

    pub fn capture_frame_jpeg(&self) -> Result<Vec<u8>, TransportError> {
        let adapter = find_continuity_adapter().ok_or_else(|| {
            TransportError::NotConnected("continuity-adapter helper not found".into())
        })?;
        let out = Command::new(adapter)
            .args(["frame", "--target", "mirror"])
            .output()
            .map_err(|e| TransportError::ExecutionFailed(e.to_string()))?;
        if !out.status.success() || out.stdout.is_empty() {
            return Err(TransportError::NotConnected("iPhone Mirroring window not visible".into()));
        }
        Ok(out.stdout)
    }
}

impl DeviceTransport for ContinuityMirrorTransport {
    fn descriptor(&self) -> DeviceDescriptor {
        DeviceDescriptor {
            device_id: "continuity-mirror".into(),
            name: "iPhone Mirroring (Live Mac Continuity)".into(),
            transport_name: "macos_continuity_mirror".into(),
            os_version: "iOS 18–27".into(),
            capabilities: CapabilityFlags {
                display_stream: true,
                hid_touch: true,
                ax_tree: false,
                ocr_local: true,
                app_launch: false,
                app_intents: false,
                hardware_buttons: true,
                app_store_safe: true,
                zero_phone_install: true,
                on_device_runtime: false,
            },
            connected: Self::is_window_visible(),
        }
    }

    fn observe(&self) -> Result<ScreenSnapshot, TransportError> {
        let adapter = find_continuity_adapter().ok_or_else(|| {
            TransportError::NotConnected("continuity-adapter helper not found".into())
        })?;
        let out = Command::new(adapter)
            .args(["observe", "--target", "mirror", "--with-image"])
            .output()
            .map_err(|e| TransportError::ExecutionFailed(e.to_string()))?;
        let raw = String::from_utf8_lossy(&out.stdout);
        let seq = self.frame_seq.fetch_add(1, Ordering::SeqCst) + 1;
        parse_adapter_snapshot(raw.trim(), "continuity-mirror", "macos_continuity_mirror", seq, &self.last_hash)
    }

    fn execute(
        &self,
        action: &ActionCommand,
        latest: Option<&ScreenSnapshot>,
    ) -> Result<ActionOutcome, TransportError> {
        let adapter = find_continuity_adapter().ok_or_else(|| {
            TransportError::NotConnected("continuity-adapter helper not found".into())
        })?;
        let seq = self.frame_seq.load(Ordering::SeqCst);
        run_adapter_act(&adapter, "mirror", action, latest, seq)
    }
}

// MARK: - 2. Real Booted iOS Simulator Transport (`xcrun simctl` + Vision OCR)

pub struct SimCtlTransport {
    frame_seq: AtomicU64,
    last_hash: Mutex<Option<TileGridHash>>,
    selected_id: Mutex<Option<String>>,
}

impl SimCtlTransport {
    pub fn new() -> Self {
        Self {
            frame_seq: AtomicU64::new(0),
            last_hash: Mutex::new(None),
            selected_id: Mutex::new(None),
        }
    }

    pub fn select_device(&self, query: &str) -> Option<DeviceDescriptor> {
        let q = query.trim();
        if q.is_empty() {
            return None;
        }
        let found = discover_booted_simulators()
            .into_iter()
            .find(|p| p.device_id.eq_ignore_ascii_case(q) || p.name.eq_ignore_ascii_case(q))?;
        *self.selected_id.lock().unwrap_or_else(|e| e.into_inner()) = Some(found.device_id.clone());
        Some(found)
    }

    fn target_udid(&self) -> String {
        if let Some(id) = self.selected_id.lock().unwrap_or_else(|e| e.into_inner()).clone() {
            if discover_booted_simulators().iter().any(|p| p.device_id == id) {
                return id;
            }
        }
        "booted".to_string()
    }

    pub fn capture_frame_jpeg(&self) -> Result<Vec<u8>, TransportError> {
        let jpg = unique_temp_path("vzrmcp_sim_stream", "jpg");
        let _guard = TempPathGuard(jpg.clone());
        let target = self.target_udid();
        let shot = Command::new("xcrun")
            .args([
                "simctl",
                "io",
                &target,
                "screenshot",
                "--type=jpeg",
                jpg.to_string_lossy().as_ref(),
            ])
            .output()
            .map_err(|e| TransportError::ExecutionFailed(e.to_string()))?;
        if !shot.status.success() {
            return Err(TransportError::NotConnected("No booted iOS Simulator found.".into()));
        }
        std::fs::read(&jpg).map_err(|e| TransportError::ExecutionFailed(e.to_string()))
    }
}

impl DeviceTransport for SimCtlTransport {
    fn descriptor(&self) -> DeviceDescriptor {
        let booted = discover_booted_simulators();
        if let Some(id) = self.selected_id.lock().unwrap_or_else(|e| e.into_inner()).clone() {
            if let Some(found) = booted.iter().find(|p| p.device_id == id) {
                return found.clone();
            }
        }
        if let Some(first) = booted.into_iter().next() {
            return first;
        }
        DeviceDescriptor {
            device_id: "ios-simulator".into(),
            name: "iOS Simulator (Not Booted)".into(),
            transport_name: "simctl".into(),
            os_version: "27.x".into(),
            capabilities: CapabilityFlags {
                display_stream: true,
                hid_touch: true,
                ax_tree: false,
                ocr_local: true,
                app_launch: true,
                app_intents: false,
                hardware_buttons: true,
                app_store_safe: true,
                zero_phone_install: true,
                on_device_runtime: false,
            },
            connected: false,
        }
    }

    fn observe(&self) -> Result<ScreenSnapshot, TransportError> {
        let adapter = find_continuity_adapter().ok_or_else(|| {
            TransportError::NotConnected("continuity-adapter helper required for Vision OCR".into())
        })?;
        let tmp = unique_temp_path("vzrmcp_sim_frame", "png");
        let _guard = TempPathGuard(tmp.clone());
        let target = self.target_udid();
        let shot = Command::new("xcrun")
            .args(["simctl", "io", &target, "screenshot", tmp.to_string_lossy().as_ref()])
            .output()
            .map_err(|e| TransportError::ExecutionFailed(format!("simctl screenshot failed: {e}")))?;
        if !shot.status.success() {
            return Err(TransportError::NotConnected(
                "No booted iOS Simulator found (xcrun simctl io booted screenshot failed).".into(),
            ));
        }

        let ocr = Command::new(adapter)
            .args(["ocr-file", tmp.to_string_lossy().as_ref(), "--with-image"])
            .output()
            .map_err(|e| TransportError::ExecutionFailed(e.to_string()))?;
        let raw = String::from_utf8_lossy(&ocr.stdout);
        let seq = self.frame_seq.fetch_add(1, Ordering::SeqCst) + 1;
        parse_adapter_snapshot(raw.trim(), "ios-simulator", "simctl", seq, &self.last_hash)
    }

    fn execute(
        &self,
        action: &ActionCommand,
        latest: Option<&ScreenSnapshot>,
    ) -> Result<ActionOutcome, TransportError> {
        let seq = self.frame_seq.load(Ordering::SeqCst);
        let target = self.target_udid();
        if let ActionCommand::OpenUrl { url } = action {
            let out = Command::new("xcrun")
                .args(["simctl", "openurl", &target, url])
                .output()
                .map_err(|e| TransportError::ExecutionFailed(e.to_string()))?;
            if !out.status.success() {
                return Err(TransportError::ExecutionFailed(
                    String::from_utf8_lossy(&out.stderr).trim().to_string(),
                ));
            }
            return Ok(ActionOutcome {
                ok: true,
                message: format!("Opened {url} in booted iOS Simulator."),
                frame_seq: seq,
            });
        }
        if let ActionCommand::LaunchApp { bundle_id } = action {
            let out = Command::new("xcrun")
                .args(["simctl", "launch", &target, bundle_id])
                .output()
                .map_err(|e| TransportError::ExecutionFailed(e.to_string()))?;
            if !out.status.success() {
                return Err(TransportError::ExecutionFailed(
                    String::from_utf8_lossy(&out.stderr).trim().to_string(),
                ));
            }
            return Ok(ActionOutcome {
                ok: true,
                message: format!("Launched {bundle_id} in booted iOS Simulator."),
                frame_seq: seq,
            });
        }
        let adapter = find_continuity_adapter().ok_or_else(|| {
            TransportError::NotConnected("continuity-adapter helper not found".into())
        })?;
        run_adapter_act(&adapter, "simulator", action, latest, seq)
    }
}

// MARK: - 3. Real Physical iPhone CoreDevice Transport (`xcrun devicectl` + Vision OCR + DeviceHub/Mirroring)

pub struct CoreDeviceTransport {
    frame_seq: AtomicU64,
    last_hash: Mutex<Option<TileGridHash>>,
    /// Optional CoreDevice UDID chosen with `phone_select_transport` (`device_id`).
    selected_id: Mutex<Option<String>>,
}

impl CoreDeviceTransport {
    pub fn new() -> Self {
        Self {
            frame_seq: AtomicU64::new(0),
            last_hash: Mutex::new(None),
            selected_id: Mutex::new(None),
        }
    }

    /// Chooses one of the paired physical iPhones (by UDID or name). Returns the
    /// matched descriptor, or None when no connected phone matches.
    pub fn select_device(&self, query: &str) -> Option<DeviceDescriptor> {
        let q = query.trim();
        if q.is_empty() {
            return None;
        }
        let phones = discover_coredevice_phones();
        let found = phones.into_iter().find(|p| {
            p.connected && (p.device_id.eq_ignore_ascii_case(q) || p.name.eq_ignore_ascii_case(q))
        })?;
        *self.selected_id.lock().unwrap() = Some(found.device_id.clone());
        Some(found)
    }

    fn preferred_phone(&self, phones: Vec<DeviceDescriptor>) -> Option<DeviceDescriptor> {
        if let Some(id) = self.selected_id.lock().unwrap().clone() {
            if let Some(p) = phones.iter().find(|p| p.device_id == id && p.connected) {
                return Some(p.clone());
            }
        }
        None
    }

    pub fn is_devicehub_visible() -> bool {
        const TTL: Duration = Duration::from_secs(3);
        static CACHE: OnceLock<Mutex<Option<(Instant, bool)>>> = OnceLock::new();
        static FETCH_LOCK: OnceLock<Mutex<()>> = OnceLock::new();
        let cache = CACHE.get_or_init(|| Mutex::new(None));
        if let Ok(guard) = cache.lock() {
            if let Some((ts, visible)) = *guard {
                if ts.elapsed() < TTL {
                    return visible;
                }
            }
        }
        let _fetch = FETCH_LOCK.get_or_init(|| Mutex::new(())).lock().unwrap_or_else(|e| e.into_inner());
        if let Ok(guard) = cache.lock() {
            if let Some((ts, visible)) = *guard {
                if ts.elapsed() < TTL {
                    return visible;
                }
            }
        }
        let visible = find_continuity_adapter()
            .and_then(|adapter| Command::new(adapter).args(["locate", "--target", "devicehub"]).output().ok())
            .and_then(|out| {
                let text = String::from_utf8_lossy(&out.stdout);
                json::parse(text.trim()).ok()
            })
            .and_then(|v| v.get("found").and_then(|f| f.as_bool()))
            .unwrap_or(false);
        if let Ok(mut guard) = cache.lock() {
            *guard = Some((Instant::now(), visible));
        }
        visible
    }

    pub fn capture_frame_jpeg(&self) -> Result<Vec<u8>, TransportError> {
        let desc = self.descriptor();
        if !desc.connected {
            return Err(TransportError::NotConnected(
                "No paired physical iPhone reachable via CoreDevice.".into(),
            ));
        }
        let png = unique_temp_path("vzrmcp_cd_stream", "png");
        let jpg = unique_temp_path("vzrmcp_cd_stream", "jpg");
        let _png_guard = TempPathGuard(png.clone());
        let _jpg_guard = TempPathGuard(jpg.clone());
        let shot = Command::new("xcrun")
            .args([
                "devicectl",
                "device",
                "capture",
                "screenshot",
                "--device",
                &desc.device_id,
                "--destination",
                png.to_string_lossy().as_ref(),
            ])
            .output()
            .map_err(|e| TransportError::ExecutionFailed(format!("devicectl screenshot failed: {e}")))?;
        if !shot.status.success() {
            let err = String::from_utf8_lossy(&shot.stderr).trim().to_string();
            return Err(TransportError::ExecutionFailed(format!(
                "CoreDevice screenshot failed on '{}': {err}",
                desc.name
            )));
        }
        let conv = Command::new("sips")
            .args([
                "-s",
                "format",
                "jpeg",
                "-s",
                "formatOptions",
                "74",
                "-Z",
                "800",
                png.to_string_lossy().as_ref(),
                "--out",
                jpg.to_string_lossy().as_ref(),
            ])
            .output();
        if !matches!(conv, Ok(ref o) if o.status.success()) {
            return Err(TransportError::ExecutionFailed("sips JPEG conversion failed".into()));
        }
        std::fs::read(&jpg).map_err(|e| TransportError::ExecutionFailed(e.to_string()))
    }
}

impl DeviceTransport for CoreDeviceTransport {
    fn descriptor(&self) -> DeviceDescriptor {
        let phones = discover_coredevice_phones();
        if let Some(chosen) = self.preferred_phone(phones.clone()) {
            return chosen;
        }
        if let Some(connected) = phones.iter().find(|p| p.connected) {
            return connected.clone();
        }
        if let Some(first) = phones.into_iter().next() {
            return first;
        }
        DeviceDescriptor {
            device_id: "coredevice-none".into(),
            name: "CoreDevice iPhone (Disconnected)".into(),
            transport_name: "coredevice".into(),
            os_version: "27.x".into(),
            capabilities: CapabilityFlags {
                display_stream: true,
                hid_touch: true,
                ocr_local: true,
                app_launch: true,
                hardware_buttons: true,
                zero_phone_install: true,
                ..Default::default()
            },
            connected: false,
        }
    }

    fn observe(&self) -> Result<ScreenSnapshot, TransportError> {
        let desc = self.descriptor();
        if !desc.connected {
            return Err(TransportError::NotConnected(
                "No paired physical iPhone reachable via CoreDevice.".into(),
            ));
        }
        let adapter = find_continuity_adapter().ok_or_else(|| {
            TransportError::NotConnected("continuity-adapter helper required for Vision OCR".into())
        })?;
        let tmp = unique_temp_path("vzrmcp_coredevice_frame", "png");
        let _tmp_guard = TempPathGuard(tmp.clone());
        let shot = Command::new("xcrun")
            .args([
                "devicectl",
                "device",
                "capture",
                "screenshot",
                "--device",
                &desc.device_id,
                "--destination",
                tmp.to_string_lossy().as_ref(),
            ])
            .output()
            .map_err(|e| TransportError::ExecutionFailed(format!("devicectl screenshot failed: {e}")))?;

        if !shot.status.success() {
            let err = String::from_utf8_lossy(&shot.stderr).trim().to_string();
            return Err(TransportError::ExecutionFailed(format!(
                "CoreDevice screenshot failed on '{}': {err}",
                desc.name
            )));
        }

        let ocr = Command::new(adapter)
            .args(["ocr-file", tmp.to_string_lossy().as_ref(), "--with-image"])
            .output()
            .map_err(|e| TransportError::ExecutionFailed(e.to_string()))?;
        let raw = String::from_utf8_lossy(&ocr.stdout);
        let seq = self.frame_seq.fetch_add(1, Ordering::SeqCst) + 1;
        let mut snap = parse_adapter_snapshot(
            raw.trim(),
            &desc.device_id,
            "coredevice",
            seq,
            &self.last_hash,
        )?;
        snap.device_id = desc.device_id;
        snap.transport = "coredevice".into();
        Ok(snap)
    }

    fn execute(
        &self,
        action: &ActionCommand,
        latest: Option<&ScreenSnapshot>,
    ) -> Result<ActionOutcome, TransportError> {
        let desc = self.descriptor();
        if !desc.connected {
            return Err(TransportError::NotConnected(
                "No paired physical iPhone reachable via CoreDevice.".into(),
            ));
        }
        let seq = self.frame_seq.load(Ordering::SeqCst);
        if let ActionCommand::OpenUrl { url } = action {
            let out = Command::new("xcrun")
                .args([
                    "devicectl",
                    "device",
                    "process",
                    "launch",
                    "--device",
                    &desc.device_id,
                    "--payload-url",
                    url,
                    "com.apple.mobilesafari",
                ])
                .output()
                .map_err(|e| TransportError::ExecutionFailed(e.to_string()))?;
            if !out.status.success() {
                return Err(TransportError::ExecutionFailed(
                    String::from_utf8_lossy(&out.stderr).trim().to_string(),
                ));
            }
            return Ok(ActionOutcome {
                ok: true,
                message: format!("Opened {url} in Safari on physical iPhone '{}'.", desc.name),
                frame_seq: seq,
            });
        }
        if let ActionCommand::LaunchApp { bundle_id } = action {
            let out = Command::new("xcrun")
                .args([
                    "devicectl",
                    "device",
                    "process",
                    "launch",
                    "--device",
                    &desc.device_id,
                    bundle_id,
                ])
                .output()
                .map_err(|e| TransportError::ExecutionFailed(e.to_string()))?;
            if !out.status.success() {
                return Err(TransportError::ExecutionFailed(
                    String::from_utf8_lossy(&out.stderr).trim().to_string(),
                ));
            }
            return Ok(ActionOutcome {
                ok: true,
                message: format!("Launched {bundle_id} on physical iPhone '{}'.", desc.name),
                frame_seq: seq,
            });
        }
        // Prefer pymobiledevice3 CoreDevice HID (works headlessly over Xcode's tunnel,
        // no Screen Recording / Accessibility permission and no DeviceHub window).
        match run_pym3_coredevice(action, latest, seq, Some(desc.device_id.as_str())) {
            Ok(Some(outcome)) => return Ok(outcome),
            Ok(None) => {}
            Err(e) => {
                if !Self::is_devicehub_visible() && !ContinuityMirrorTransport::is_window_visible() {
                    return Err(e);
                }
            }
        }
        if let Some(adapter) = find_continuity_adapter() {
            if Self::is_devicehub_visible() {
                return run_adapter_act(&adapter, "devicehub", action, latest, seq);
            }
            if ContinuityMirrorTransport::is_window_visible() {
                return run_adapter_act(&adapter, "mirror", action, latest, seq);
            }
        }
        Err(TransportError::NotConnected(format!(
            "Physical iPhone '{}' is reachable over CoreDevice, but touch/typing needs `pymobiledevice3` (pipx install pymobiledevice3) or an open DeviceHub / iPhone Mirroring window.",
            desc.name
        )))
    }
}

// MARK: - 4. Virtual Demo Transport (Offline Safe Testing & CI)

pub struct VirtualDemoTransport {
    frame_seq: AtomicU64,
    last_hash: Mutex<Option<TileGridHash>>,
    screen_state: Mutex<String>,
}

impl VirtualDemoTransport {
    pub fn new() -> Self {
        Self {
            frame_seq: AtomicU64::new(0),
            last_hash: Mutex::new(None),
            screen_state: Mutex::new("home".into()),
        }
    }
}

impl Default for VirtualDemoTransport {
    fn default() -> Self {
        Self::new()
    }
}

impl DeviceTransport for VirtualDemoTransport {
    fn descriptor(&self) -> DeviceDescriptor {
        DeviceDescriptor {
            device_id: "virtual-iphone-27".into(),
            name: "Virtual iPhone (Safe Sandbox Demo)".into(),
            transport_name: "virtual_demo".into(),
            os_version: "27.2".into(),
            capabilities: CapabilityFlags {
                display_stream: true,
                hid_touch: true,
                ax_tree: true,
                ocr_local: true,
                app_launch: true,
                app_intents: true,
                hardware_buttons: true,
                app_store_safe: true,
                zero_phone_install: true,
                on_device_runtime: false,
            },
            connected: true,
        }
    }

    fn observe(&self) -> Result<ScreenSnapshot, TransportError> {
        let seq = self.frame_seq.fetch_add(1, Ordering::SeqCst) + 1;
        let state = self.screen_state.lock().unwrap().clone();

        let elements = if state == "checkout" {
            vec![
                UiElement {
                    ref_id: "e1".into(),
                    role: "button".into(),
                    label: "Back to Store".into(),
                    value: None,
                    bounds: NormalizedRect::new(40, 80, 380, 135),
                    source: ElementSource::Accessibility,
                    is_secure: false,
                    enabled: true,
                },
                UiElement {
                    ref_id: "e2".into(),
                    role: "text".into(),
                    label: "Bank verification code: 739104".into(),
                    value: None,
                    bounds: NormalizedRect::new(60, 260, 940, 330),
                    source: ElementSource::Ocr,
                    is_secure: false,
                    enabled: true,
                },
                UiElement {
                    ref_id: "e3".into(),
                    role: "secure_text_field".into(),
                    label: "Card CVV Password".into(),
                    value: Some("942".into()),
                    bounds: NormalizedRect::new(60, 410, 940, 490),
                    source: ElementSource::Accessibility,
                    is_secure: true,
                    enabled: true,
                },
                UiElement {
                    ref_id: "e4".into(),
                    role: "button".into(),
                    label: "Pay $49.99 Now".into(),
                    value: None,
                    bounds: NormalizedRect::new(80, 780, 920, 870),
                    source: ElementSource::Accessibility,
                    is_secure: false,
                    enabled: true,
                },
            ]
        } else {
            vec![
                UiElement {
                    ref_id: "e1".into(),
                    role: "button".into(),
                    label: "Search Catalog".into(),
                    value: None,
                    bounds: NormalizedRect::new(60, 140, 940, 220),
                    source: ElementSource::Accessibility,
                    is_secure: false,
                    enabled: true,
                },
                UiElement {
                    ref_id: "e2".into(),
                    role: "button".into(),
                    label: "Open Cart & Checkout".into(),
                    value: None,
                    bounds: NormalizedRect::new(60, 320, 940, 410),
                    source: ElementSource::Accessibility,
                    is_secure: false,
                    enabled: true,
                },
                UiElement {
                    ref_id: "e3".into(),
                    role: "button".into(),
                    label: "Delete Account".into(),
                    value: None,
                    bounds: NormalizedRect::new(80, 780, 920, 860),
                    source: ElementSource::Accessibility,
                    is_secure: false,
                    enabled: true,
                },
            ]
        };

        let hash_inputs: Vec<(NormalizedRect, &str)> = elements
            .iter()
            .map(|e| (e.bounds, e.label.as_str()))
            .collect();
        let grid = TileGridHash::from_elements(&hash_inputs);
        let mut last = self.last_hash.lock().unwrap();
        let changed_tiles = match last.as_ref() {
            Some(prev) => prev.diff(&grid, 0, true),
            None => vec![],
        };
        let screen_hash = grid.compact_fingerprint(true);
        *last = Some(grid);

        let mut snap = ScreenSnapshot {
            version: "1.0".into(),
            device_id: "virtual-iphone-27".into(),
            transport: "virtual_demo".into(),
            frame_seq: seq,
            screen_hash,
            changed_tiles,
            active_app: Some("com.vzrmcp.demo".into()),
            elements,
            redactions: vec![],
            screenshot_b64: None,
        };
        redactor::redact_snapshot(&mut snap, true);
        Ok(snap)
    }

    fn execute(
        &self,
        action: &ActionCommand,
        latest: Option<&ScreenSnapshot>,
    ) -> Result<ActionOutcome, TransportError> {
        let mut state = self.screen_state.lock().unwrap();
        let msg = match action {
            ActionCommand::Tap {
                target: ActionTarget::Ref(r),
            } => {
                let label = latest
                    .and_then(|s| s.find_by_ref(r))
                    .map(|e| e.label.clone())
                    .unwrap_or_else(|| r.clone());
                if label.contains("Checkout") {
                    *state = "checkout".into();
                } else if label.contains("Back") {
                    *state = "home".into();
                }
                format!("Tapped '{label}' ({r}).")
            }
            ActionCommand::Tap {
                target: ActionTarget::Point { x, y },
            } => format!("Tapped normalized ({x}, {y})."),
            ActionCommand::Swipe {
                from_x,
                from_y,
                to_x,
                to_y,
                ..
            } => format!("Swiped ({from_x},{from_y}) -> ({to_x},{to_y})."),
            ActionCommand::TypeText { text, submit } => {
                format!("Typed {} chars (submit={submit}).", text.len())
            }
            ActionCommand::LaunchApp { bundle_id } => format!("Launched {bundle_id}."),
            ActionCommand::OpenUrl { url } => format!("Opened {url} in Safari."),
            ActionCommand::PressButton { button } => format!("Pressed {}.", button.as_str()),
            ActionCommand::LongPress { .. } => "Executed long press.".into(),
            ActionCommand::RunIntent { intent_name, .. } => format!("Ran AppIntent {intent_name}."),
            ActionCommand::Wait { duration_ms } => format!("Waited {duration_ms}ms."),
            ActionCommand::Observe => "Observed.".into(),
        };
        let seq = self.frame_seq.load(Ordering::SeqCst);
        Ok(ActionOutcome {
            ok: true,
            message: msg,
            frame_seq: seq,
        })
    }
}

// MARK: - Device Discovery Helpers (10s TTL Cache to avoid subprocess contention)

const DISCOVERY_CACHE_TTL: Duration = Duration::from_secs(10);

fn coredevice_cache() -> &'static Mutex<Option<(Instant, Vec<DeviceDescriptor>)>> {
    static CACHE: OnceLock<Mutex<Option<(Instant, Vec<DeviceDescriptor>)>>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(None))
}

fn simulator_cache() -> &'static Mutex<Option<(Instant, Vec<DeviceDescriptor>)>> {
    static CACHE: OnceLock<Mutex<Option<(Instant, Vec<DeviceDescriptor>)>>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(None))
}

fn coredevice_fetch_lock() -> &'static Mutex<()> {
    static LOCK: OnceLock<Mutex<()>> = OnceLock::new();
    LOCK.get_or_init(|| Mutex::new(()))
}

fn simulator_fetch_lock() -> &'static Mutex<()> {
    static LOCK: OnceLock<Mutex<()>> = OnceLock::new();
    LOCK.get_or_init(|| Mutex::new(()))
}

pub fn discover_coredevice_phones() -> Vec<DeviceDescriptor> {
    if let Ok(guard) = coredevice_cache().lock() {
        if let Some((ts, ref cached)) = *guard {
            if ts.elapsed() < DISCOVERY_CACHE_TTL {
                return cached.clone();
            }
        }
    }
    let _fetch = coredevice_fetch_lock().lock().unwrap_or_else(|e| e.into_inner());
    if let Ok(guard) = coredevice_cache().lock() {
        if let Some((ts, ref cached)) = *guard {
            if ts.elapsed() < DISCOVERY_CACHE_TTL {
                return cached.clone();
            }
        }
    }

    let status = Command::new("xcrun")
        .args(["devicectl", "list", "devices", "--json-output", "-"])
        .output();

    let cache_empty = || {
        if let Ok(mut guard) = coredevice_cache().lock() {
            *guard = Some((Instant::now(), vec![]));
        }
        vec![]
    };

    let Ok(out) = status else { return cache_empty(); };
    if !out.status.success() {
        return cache_empty();
    }
    let raw = String::from_utf8_lossy(&out.stdout);

    let Ok(parsed) = json::parse(&raw) else { return cache_empty(); };
    let Some(devices) = parsed
        .get("result")
        .and_then(|r| r.get("devices"))
        .and_then(|d| d.as_array())
    else {
        return cache_empty();
    };

    let mut found: Vec<(String, DeviceDescriptor)> = Vec::new();
    for dev in devices {
        let reality = dev
            .get("hardwareProperties")
            .and_then(|p| p.get("reality"))
            .and_then(|n| n.as_str())
            .unwrap_or("");
        // Only return real PHYSICAL iPhones here; Simulators belong in SimCtlTransport.
        if !reality.eq_ignore_ascii_case("physical") {
            continue;
        }
        let platform = dev
            .get("hardwareProperties")
            .and_then(|p| p.get("platform"))
            .and_then(|n| n.as_str())
            .unwrap_or("");
        if !platform.eq_ignore_ascii_case("iOS") {
            continue;
        }
        let name = dev
            .get("deviceProperties")
            .and_then(|p| p.get("name"))
            .and_then(|n| n.as_str())
            .unwrap_or("iOS Device")
            .to_string();
        let os_version = dev
            .get("deviceProperties")
            .and_then(|p| p.get("osVersionNumber"))
            .and_then(|n| n.as_str())
            .unwrap_or("unknown")
            .to_string();
        let udid = dev
            .get("hardwareProperties")
            .and_then(|p| p.get("udid"))
            .and_then(|n| n.as_str())
            .or_else(|| dev.get("identifier").and_then(|n| n.as_str()))
            .unwrap_or("unknown")
            .to_string();
        let pairing = dev
            .get("connectionProperties")
            .and_then(|p| p.get("pairingState"))
            .and_then(|n| n.as_str())
            .unwrap_or("");
        let tunnel_state = dev
            .get("connectionProperties")
            .and_then(|p| p.get("tunnelState"))
            .and_then(|n| n.as_str())
            .unwrap_or("");
        let has_transport = dev
            .get("connectionProperties")
            .and_then(|p| p.get("transportType"))
            .and_then(|n| n.as_str())
            .is_some();
        let last_seen = dev
            .get("connectionProperties")
            .and_then(|p| p.get("lastConnectionDate"))
            .and_then(|n| n.as_str())
            .unwrap_or("")
            .to_string();

        let connected = pairing.eq_ignore_ascii_case("paired")
            && !tunnel_state.eq_ignore_ascii_case("unavailable")
            && (has_transport || tunnel_state.eq_ignore_ascii_case("connected"));

        found.push((
            last_seen,
            DeviceDescriptor {
                device_id: udid,
                name,
                transport_name: "coredevice".into(),
                os_version,
                capabilities: CapabilityFlags {
                    display_stream: true,
                    hid_touch: true,
                    ax_tree: false,
                    ocr_local: true,
                    app_launch: true,
                    app_intents: false,
                    hardware_buttons: true,
                    app_store_safe: false,
                    zero_phone_install: true,
                    on_device_runtime: false,
                },
                connected,
            },
        ));
    }
    // Sort most-recently active connected physical iPhone first (e.g. xoxo7).
    found.sort_by(|a, b| b.1.connected.cmp(&a.1.connected).then_with(|| b.0.cmp(&a.0)));
    let result: Vec<DeviceDescriptor> = found.into_iter().map(|(_, d)| d).collect();
    if let Ok(mut guard) = coredevice_cache().lock() {
        *guard = Some((Instant::now(), result.clone()));
    }
    result
}

pub fn discover_booted_simulators() -> Vec<DeviceDescriptor> {
    if let Ok(guard) = simulator_cache().lock() {
        if let Some((ts, ref cached)) = *guard {
            if ts.elapsed() < DISCOVERY_CACHE_TTL {
                return cached.clone();
            }
        }
    }
    let _fetch = simulator_fetch_lock().lock().unwrap_or_else(|e| e.into_inner());
    if let Ok(guard) = simulator_cache().lock() {
        if let Some((ts, ref cached)) = *guard {
            if ts.elapsed() < DISCOVERY_CACHE_TTL {
                return cached.clone();
            }
        }
    }
    let cache_empty = || {
        if let Ok(mut guard) = simulator_cache().lock() {
            *guard = Some((Instant::now(), vec![]));
        }
        vec![]
    };
    let Ok(out) = Command::new("xcrun")
        .args(["simctl", "list", "devices", "booted", "-j"])
        .output()
    else {
        return cache_empty();
    };
    if !out.status.success() {
        return cache_empty();
    }
    let Ok(text) = String::from_utf8(out.stdout) else { return cache_empty(); };
    let Ok(parsed) = json::parse(&text) else { return cache_empty(); };
    let Some(runtimes) = parsed.get("devices").and_then(|d| d.as_object()) else {
        return cache_empty();
    };

    let mut found = Vec::new();
    for (runtime, arr) in runtimes {
        if !runtime.contains("iOS") {
            continue;
        }
        if let Some(items) = arr.as_array() {
            for item in items {
                let udid = item.get("udid").and_then(|v| v.as_str()).unwrap_or("").to_string();
                let name = item.get("name").and_then(|v| v.as_str()).unwrap_or("iOS Simulator").to_string();
                if udid.is_empty() {
                    continue;
                }
                found.push(DeviceDescriptor {
                    device_id: udid,
                    name,
                    transport_name: "simctl".into(),
                    os_version: runtime.clone(),
                    capabilities: CapabilityFlags {
                        display_stream: true,
                        hid_touch: true,
                        ax_tree: false,
                        ocr_local: true,
                        app_launch: true,
                        app_intents: false,
                        hardware_buttons: true,
                        app_store_safe: true,
                        zero_phone_install: true,
                        on_device_runtime: false,
                    },
                    connected: true,
                });
            }
        }
    }
    if let Ok(mut guard) = simulator_cache().lock() {
        *guard = Some((Instant::now(), found.clone()));
    }
    found
}
