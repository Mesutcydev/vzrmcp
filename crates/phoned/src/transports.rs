//! Host-side pluggable live device transports:
//! - ContinuityMirrorTransport: Real macOS iPhone Mirroring via `continuity-adapter` (ScreenCaptureKit + Vision OCR + CGEvent)
//! - SimCtlTransport: Real booted iOS Simulator via `xcrun simctl` + `continuity-adapter` Vision OCR & actuation
//! - CoreDeviceTransport: Real USB/Wi-Fi iOS 17–27 phones via `xcrun devicectl` (+ optional LeanAXSidecar HTTP bridge)
//! - VirtualDemoTransport: Deterministic built-in demo phone for offline testing & CI

use std::env;
use std::path::PathBuf;
use std::process::Command;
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
    if let Ok(explicit) = env::var("PHONELOOM_CONTINUITY_ADAPTER") {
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
        "/Users/m/.gemini/antigravity/scratch/phoneloom/apple/PhoneUseKit/.build/release/continuity-adapter",
        "/Users/m/.gemini/antigravity/scratch/phoneloom/apple/PhoneUseKit/.build/debug/continuity-adapter",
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
        ActionCommand::Tap { target } | ActionCommand::LongPress { target, .. } => {
            let (x, y) = resolve_target_point(target, latest)?;
            cmd.args(["tap", &x.to_string(), &y.to_string(), "--target", target_flag]);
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
        let Some(adapter) = find_continuity_adapter() else {
            return false;
        };
        let Ok(out) = Command::new(adapter).args(["locate", "--target", "mirror"]).output() else {
            return false;
        };
        let text = String::from_utf8_lossy(&out.stdout);
        json::parse(text.trim())
            .ok()
            .and_then(|v| v.get("found").and_then(|f| f.as_bool()))
            .unwrap_or(false)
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
}

impl SimCtlTransport {
    pub fn new() -> Self {
        Self {
            frame_seq: AtomicU64::new(0),
            last_hash: Mutex::new(None),
        }
    }

    pub fn capture_frame_jpeg(&self) -> Result<Vec<u8>, TransportError> {
        let jpg = unique_temp_path("phoneloom_sim_stream", "jpg");
        let shot = Command::new("xcrun")
            .args([
                "simctl",
                "io",
                "booted",
                "screenshot",
                "--type=jpeg",
                jpg.to_string_lossy().as_ref(),
            ])
            .output()
            .map_err(|e| TransportError::ExecutionFailed(e.to_string()))?;
        if !shot.status.success() {
            let _ = std::fs::remove_file(&jpg);
            return Err(TransportError::NotConnected("No booted iOS Simulator found.".into()));
        }
        let bytes = std::fs::read(&jpg)
            .map_err(|e| TransportError::ExecutionFailed(e.to_string()))?;
        let _ = std::fs::remove_file(&jpg);
        Ok(bytes)
    }
}

impl DeviceTransport for SimCtlTransport {
    fn descriptor(&self) -> DeviceDescriptor {
        let booted = discover_booted_simulators();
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
        let tmp = unique_temp_path("phoneloom_sim_frame", "png");
        let shot = Command::new("xcrun")
            .args(["simctl", "io", "booted", "screenshot", tmp.to_string_lossy().as_ref()])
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
        let _ = std::fs::remove_file(&tmp);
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
        if let ActionCommand::OpenUrl { url } = action {
            let out = Command::new("xcrun")
                .args(["simctl", "openurl", "booted", url])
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
                .args(["simctl", "launch", "booted", bundle_id])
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
}

impl CoreDeviceTransport {
    pub fn new() -> Self {
        Self {
            frame_seq: AtomicU64::new(0),
            last_hash: Mutex::new(None),
        }
    }

    pub fn is_devicehub_visible() -> bool {
        let Some(adapter) = find_continuity_adapter() else {
            return false;
        };
        let Ok(out) = Command::new(adapter).args(["locate", "--target", "devicehub"]).output() else {
            return false;
        };
        let text = String::from_utf8_lossy(&out.stdout);
        json::parse(text.trim())
            .ok()
            .and_then(|v| v.get("found").and_then(|f| f.as_bool()))
            .unwrap_or(false)
    }

    pub fn capture_frame_jpeg(&self) -> Result<Vec<u8>, TransportError> {
        let desc = self.descriptor();
        if !desc.connected {
            return Err(TransportError::NotConnected(
                "No paired physical iPhone reachable via CoreDevice.".into(),
            ));
        }
        let png = unique_temp_path("phoneloom_cd_stream", "png");
        let jpg = unique_temp_path("phoneloom_cd_stream", "jpg");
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
            let _ = std::fs::remove_file(&png);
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
        let _ = std::fs::remove_file(&png);
        if !matches!(conv, Ok(ref o) if o.status.success()) {
            let _ = std::fs::remove_file(&jpg);
            return Err(TransportError::ExecutionFailed("sips JPEG conversion failed".into()));
        }
        let bytes = std::fs::read(&jpg)
            .map_err(|e| TransportError::ExecutionFailed(e.to_string()))?;
        let _ = std::fs::remove_file(&jpg);
        Ok(bytes)
    }
}

impl DeviceTransport for CoreDeviceTransport {
    fn descriptor(&self) -> DeviceDescriptor {
        let phones = discover_coredevice_phones();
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
        let tmp = unique_temp_path("phoneloom_coredevice_frame", "png");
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
        let _ = std::fs::remove_file(&tmp);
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
        if let Some(adapter) = find_continuity_adapter() {
            if Self::is_devicehub_visible() {
                return run_adapter_act(&adapter, "devicehub", action, latest, seq);
            }
            if ContinuityMirrorTransport::is_window_visible() {
                return run_adapter_act(&adapter, "mirror", action, latest, seq);
            }
        }
        Err(TransportError::NotConnected(format!(
            "Observed physical iPhone '{}' natively via CoreDevice! To inject touch/type events, open Xcode's DeviceHub.app (or iPhone Mirroring.app) for '{}' on your Mac.",
            desc.name, desc.name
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
            active_app: Some("com.phoneloom.demo".into()),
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

pub fn discover_coredevice_phones() -> Vec<DeviceDescriptor> {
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

    let Ok(out) = status else { return vec![]; };
    if !out.status.success() {
        return vec![];
    }
    let raw = String::from_utf8_lossy(&out.stdout);

    let Ok(parsed) = json::parse(&raw) else { return vec![]; };
    let Some(devices) = parsed
        .get("result")
        .and_then(|r| r.get("devices"))
        .and_then(|d| d.as_array())
    else {
        return vec![];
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
    let Ok(out) = Command::new("xcrun")
        .args(["simctl", "list", "devices", "booted", "-j"])
        .output()
    else {
        return vec![];
    };
    if !out.status.success() {
        return vec![];
    }
    let Ok(text) = String::from_utf8(out.stdout) else { return vec![]; };
    let Ok(parsed) = json::parse(&text) else { return vec![]; };
    let Some(runtimes) = parsed.get("devices").and_then(|d| d.as_object()) else {
        return vec![];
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
