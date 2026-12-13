//! Host-side pluggable device transports:
//! - DeviceCtlTransport (Xcode 27 CoreDevice physical iPhone discovery + app launch)
//! - SimCtlTransport (iOS Simulator control via xcrun simctl)
//! - ContinuityBridgeTransport (macOS iPhone Mirroring via our clean-room Swift ContinuityAdapter)
//! - VirtualDemoTransport (offline deterministic mock phone for testing & Web Console demos)

use std::process::Command;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Mutex;

use phonecore::json;
use phonecore::redactor;
use phonecore::schema::{
    ActionCommand, ActionTarget, CapabilityFlags, ElementSource, NormalizedRect, ScreenSnapshot,
    UiElement,
};
use phonecore::tile_hash::TileGridHash;
use phonecore::transport::{ActionOutcome, DeviceDescriptor, DeviceTransport, TransportError};

/// Deterministic virtual iPhone for offline testing, CI, and instant Web Console demo.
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
            name: "Virtual iPhone (Demo / CI)".into(),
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
                    bounds: NormalizedRect::new(40, 80, 340, 130),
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

/// Discovers real physical iPhones via Xcode 27 `xcrun devicectl list devices`.
pub fn discover_coredevice_phones() -> Vec<DeviceDescriptor> {
    let tmp = std::env::temp_dir().join("phoneloom_devicectl.json");
    let status = Command::new("xcrun")
        .args([
            "devicectl",
            "list",
            "devices",
            "--json-output",
            tmp.to_string_lossy().as_ref(),
        ])
        .output();

    let Ok(out) = status else {
        return vec![];
    };
    if !out.status.success() {
        return vec![];
    }
    let Ok(raw) = std::fs::read_to_string(&tmp) else {
        return vec![];
    };
    let _ = std::fs::remove_file(&tmp);

    let Ok(parsed) = json::parse(&raw) else {
        return vec![];
    };
    let Some(devices) = parsed
        .get("result")
        .and_then(|r| r.get("devices"))
        .and_then(|d| d.as_array())
    else {
        return vec![];
    };

    let mut found = Vec::new();
    for dev in devices {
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
        let platform = dev
            .get("hardwareProperties")
            .and_then(|p| p.get("platform"))
            .and_then(|n| n.as_str())
            .unwrap_or("");
        if !platform.eq_ignore_ascii_case("iOS") {
            continue;
        }
        let tunnel_state = dev
            .get("connectionProperties")
            .and_then(|p| p.get("tunnelState"))
            .and_then(|n| n.as_str())
            .unwrap_or("");
        let connected = tunnel_state.eq_ignore_ascii_case("connected")
            || tunnel_state.eq_ignore_ascii_case("available");

        found.push(DeviceDescriptor {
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
        });
    }
    found
}

/// Discovers booted iOS Simulators via `xcrun simctl list devices booted -j`.
pub fn discover_booted_simulators() -> Vec<DeviceDescriptor> {
    let Ok(out) = Command::new("xcrun")
        .args(["simctl", "list", "devices", "booted", "-j"])
        .output()
    else {
        return vec![];
    };
    if !out.status.success() {
        return vec![];
    }
    let Ok(text) = String::from_utf8(out.stdout) else {
        return vec![];
    };
    let Ok(parsed) = json::parse(&text) else {
        return vec![];
    };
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
                let udid = item
                    .get("udid")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string();
                let name = item
                    .get("name")
                    .and_then(|v| v.as_str())
                    .unwrap_or("iOS Simulator")
                    .to_string();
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
                        ax_tree: true,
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
    found
}
