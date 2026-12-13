//! Multi-transport DaemonController + Model Context Protocol (MCP 2025-06-18) router.

use std::io::{self, BufRead, Write};
use std::sync::{Arc, Mutex};

use phonecore::json::{self, JsonValue};
use phonecore::policy::{PolicyConfig, PolicyFirewall, PolicyVerdict};
use phonecore::schema::{ActionCommand, ActionTarget, HardwareButton, RiskTier, ScreenSnapshot, VezirEnvelope};
use phonecore::transport::{DeviceDescriptor, DeviceTransport, FrameSlot};

use crate::transports::{
    ContinuityMirrorTransport, CoreDeviceTransport, SimCtlTransport, VirtualDemoTransport,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ActiveTransportKind {
    ContinuityMirror,
    SimCtl,
    CoreDevice,
    VirtualDemo,
}

impl ActiveTransportKind {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::ContinuityMirror => "macos_continuity_mirror",
            Self::SimCtl => "simctl",
            Self::CoreDevice => "coredevice",
            Self::VirtualDemo => "virtual_demo",
        }
    }

    pub fn from_str(s: &str) -> Option<Self> {
        match s.to_ascii_lowercase().as_str() {
            "mirror" | "continuity" | "macos_continuity_mirror" => Some(Self::ContinuityMirror),
            "sim" | "simctl" | "simulator" => Some(Self::SimCtl),
            "coredevice" | "devicectl" | "usb" => Some(Self::CoreDevice),
            "demo" | "virtual" | "virtual_demo" => Some(Self::VirtualDemo),
            _ => None,
        }
    }
}

pub struct DaemonController {
    mirror: ContinuityMirrorTransport,
    simctl: SimCtlTransport,
    coredevice: CoreDeviceTransport,
    demo: VirtualDemoTransport,
    active: Mutex<ActiveTransportKind>,
    firewall: Mutex<PolicyFirewall>,
    frame_slot: FrameSlot,
}

impl DaemonController {
    pub fn new(initial: Option<ActiveTransportKind>) -> Self {
        let mirror = ContinuityMirrorTransport::new();
        let simctl = SimCtlTransport::new();
        let coredevice = CoreDeviceTransport::new();
        let demo = VirtualDemoTransport::new();

        let chosen = initial.unwrap_or_else(|| {
            // Always prefer a real physical iPhone over Simulators!
            if coredevice.descriptor().connected {
                ActiveTransportKind::CoreDevice
            } else if ContinuityMirrorTransport::is_window_visible() {
                ActiveTransportKind::ContinuityMirror
            } else if !crate::transports::discover_booted_simulators().is_empty() {
                ActiveTransportKind::SimCtl
            } else {
                ActiveTransportKind::VirtualDemo
            }
        });

        Self {
            mirror,
            simctl,
            coredevice,
            demo,
            active: Mutex::new(chosen),
            firewall: Mutex::new(PolicyFirewall::new(PolicyConfig::default())),
            frame_slot: FrameSlot::new(),
        }
    }

    fn current_transport(&self) -> &dyn DeviceTransport {
        match *self.active.lock().unwrap() {
            ActiveTransportKind::ContinuityMirror => &self.mirror,
            ActiveTransportKind::SimCtl => &self.simctl,
            ActiveTransportKind::CoreDevice => &self.coredevice,
            ActiveTransportKind::VirtualDemo => &self.demo,
        }
    }

    pub fn active_kind(&self) -> ActiveTransportKind {
        *self.active.lock().unwrap()
    }

    pub fn select_transport(&self, name: &str) -> JsonValue {
        if let Some(kind) = ActiveTransportKind::from_str(name) {
            *self.active.lock().unwrap() = kind;
            JsonValue::object(vec![
                ("ok", JsonValue::Bool(true)),
                ("active_transport", JsonValue::String(kind.as_str().into())),
                ("device", self.descriptor().to_json()),
            ])
        } else {
            JsonValue::object(vec![
                ("ok", JsonValue::Bool(false)),
                (
                    "error",
                    JsonValue::String(format!(
                        "Unknown transport '{name}'. Use: macos_continuity_mirror, simctl, coredevice, or virtual_demo."
                    )),
                ),
            ])
        }
    }

    pub fn devices_json(&self) -> JsonValue {
        let mut drivers = vec![
            self.mirror.descriptor(),
            self.simctl.descriptor(),
            self.coredevice.descriptor(),
            self.demo.descriptor(),
        ];
        // Also append additional discovered CoreDevice phones beyond the primary one.
        let extra_phones = crate::transports::discover_coredevice_phones();
        for p in extra_phones {
            if !drivers.iter().any(|d| d.device_id == p.device_id) {
                drivers.push(p);
            }
        }

        let active_name = self.active_kind().as_str().to_string();
        let selected = self.descriptor().to_json();

        JsonValue::object(vec![
            ("active_transport", JsonValue::String(active_name)),
            ("selected", selected),
            (
                "devices",
                JsonValue::Array(drivers.into_iter().map(|d| d.to_json()).collect()),
            ),
        ])
    }

    pub fn descriptor(&self) -> DeviceDescriptor {
        self.current_transport().descriptor()
    }

    pub fn observe(&self) -> Result<ScreenSnapshot, String> {
        let snap = self.current_transport().observe().map_err(|e| e.to_string())?;
        self.frame_slot.publish(snap.clone());
        Ok(snap)
    }

    pub fn capture_frame_jpeg(&self) -> Result<Vec<u8>, String> {
        match *self.active.lock().unwrap() {
            ActiveTransportKind::ContinuityMirror => self.mirror.capture_frame_jpeg().map_err(|e| e.to_string()),
            ActiveTransportKind::SimCtl => self.simctl.capture_frame_jpeg().map_err(|e| e.to_string()),
            ActiveTransportKind::CoreDevice => self.coredevice.capture_frame_jpeg().map_err(|e| e.to_string()),
            ActiveTransportKind::VirtualDemo => Err("VirtualDemo renders vector UI without MJPEG stream".into()),
        }
    }

    pub fn act(&self, cmd: ActionCommand, approval_ticket_id: Option<&str>) -> JsonValue {
        let latest = self.frame_slot.latest().map(|(_, s)| s);
        let verdict = {
            let mut fw = self.firewall.lock().unwrap();
            fw.evaluate(&cmd, latest.as_ref(), approval_ticket_id)
        };

        match &verdict {
            PolicyVerdict::Allow { .. } => match self.current_transport().execute(&cmd, latest.as_ref()) {
                Ok(outcome) => JsonValue::object(vec![
                    ("executed", JsonValue::Bool(true)),
                    ("verdict", verdict.to_json()),
                    ("outcome", outcome.to_json()),
                ]),
                Err(err) => JsonValue::object(vec![
                    ("executed", JsonValue::Bool(false)),
                    ("verdict", verdict.to_json()),
                    ("error", JsonValue::String(err.to_string())),
                ]),
            },
            PolicyVerdict::RequireApproval { .. } | PolicyVerdict::Deny { .. } => JsonValue::object(vec![
                ("executed", JsonValue::Bool(false)),
                ("verdict", verdict.to_json()),
            ]),
        }
    }

    pub fn list_pending_approvals(&self) -> JsonValue {
        let pending = self.firewall.lock().unwrap().list_pending_tickets();
        JsonValue::object(vec![(
            "pending",
            JsonValue::Array(pending.into_iter().map(|t| t.to_json()).collect()),
        )])
    }

    pub fn decide_approval(&self, ticket_id: &str, approve: bool) -> JsonValue {
        let updated = self.firewall.lock().unwrap().decide_ticket(ticket_id, approve);
        match updated {
            Some(ticket) => JsonValue::object(vec![
                ("ok", JsonValue::Bool(true)),
                ("ticket", ticket.to_json()),
            ]),
            None => JsonValue::object(vec![
                ("ok", JsonValue::Bool(false)),
                ("error", JsonValue::String(format!("Unknown ticket: {ticket_id}"))),
            ]),
        }
    }

    pub fn handle_vezir_envelope(&self, req: &JsonValue) -> JsonValue {
        let kind = req.get("type").and_then(|v| v.as_str()).unwrap_or("");
        let id = req
            .get("id")
            .and_then(|v| v.as_str())
            .unwrap_or("req-0")
            .to_string();

        match kind {
            "heartbeat" => VezirEnvelope {
                version: "1.0".into(),
                kind: "heartbeat".into(),
                request_id: id,
                risk_level: RiskTier::SafeRead,
                payload: JsonValue::object(vec![
                    ("status", JsonValue::String("alive".into())),
                    ("active_transport", JsonValue::String(self.active_kind().as_str().into())),
                ]),
            }
            .to_json(),
            "tools_list" => VezirEnvelope {
                version: "1.0".into(),
                kind: "tools_list".into(),
                request_id: id,
                risk_level: RiskTier::SafeRead,
                payload: mcp_tool_definitions(),
            }
            .to_json(),
            "tool_call" => {
                let tool_name = req
                    .get("payload")
                    .and_then(|p| p.get("name"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("");
                let args = req
                    .get("payload")
                    .and_then(|p| p.get("arguments"))
                    .cloned()
                    .unwrap_or(JsonValue::object(vec![]));
                let result = self.call_tool(tool_name, &args);
                VezirEnvelope {
                    version: "1.0".into(),
                    kind: "tool_result".into(),
                    request_id: id,
                    risk_level: RiskTier::LowRiskAction,
                    payload: result,
                }
                .to_json()
            }
            _ => VezirEnvelope {
                version: "1.0".into(),
                kind: "error".into(),
                request_id: id,
                risk_level: RiskTier::SafeRead,
                payload: JsonValue::object(vec![(
                    "message",
                    JsonValue::String(format!("Unsupported Vezir envelope type '{kind}'.")),
                )]),
            }
            .to_json(),
        }
    }

    pub fn call_tool(&self, name: &str, args: &JsonValue) -> JsonValue {
        match name {
            "phone_list_devices" => self.devices_json(),
            "phone_select_transport" => {
                let target = args.get("transport").and_then(|v| v.as_str()).unwrap_or("");
                self.select_transport(target)
            }
            "phone_observe" => match self.observe() {
                Ok(mut snap) => {
                    // Omit heavy base64 image in text MCP responses to keep LLM tokens ultra-low;
                    // the Web Console receives the full JPEG over /api/v1/observe.
                    snap.screenshot_b64 = None;
                    snap.to_json()
                }
                Err(e) => JsonValue::object(vec![("error", JsonValue::String(e))]),
            },
            "phone_act" => {
                let ticket = args.get("approval_ticket_id").and_then(|v| v.as_str());
                match parse_action_command(args) {
                    Ok(cmd) => self.act(cmd, ticket),
                    Err(e) => JsonValue::object(vec![("error", JsonValue::String(e))]),
                }
            }
            "phone_approve" => {
                let tid = args.get("ticket_id").and_then(|v| v.as_str()).unwrap_or("");
                let approve = args.get("approve").and_then(|v| v.as_bool()).unwrap_or(false);
                self.decide_approval(tid, approve)
            }
            "phone_policy_status" => self.list_pending_approvals(),
            _ => JsonValue::object(vec![(
                "error",
                JsonValue::String(format!("Unknown tool: {name}")),
            )]),
        }
    }
}

pub fn parse_action_command(args: &JsonValue) -> Result<ActionCommand, String> {
    let action = args
        .get("action")
        .and_then(|v| v.as_str())
        .ok_or_else(|| "Missing 'action' field.".to_string())?;

    match action {
        "observe" => Ok(ActionCommand::Observe),
        "tap" => {
            if let Some(r) = args.get("ref").and_then(|v| v.as_str()) {
                Ok(ActionCommand::Tap {
                    target: ActionTarget::Ref(r.to_string()),
                })
            } else {
                let x = args.get("x").and_then(|v| v.as_u64()).ok_or("Missing x or ref")? as u16;
                let y = args.get("y").and_then(|v| v.as_u64()).ok_or("Missing y or ref")? as u16;
                Ok(ActionCommand::Tap {
                    target: ActionTarget::Point { x, y },
                })
            }
        }
        "swipe" => Ok(ActionCommand::Swipe {
            from_x: args.get("from_x").and_then(|v| v.as_u64()).unwrap_or(500) as u16,
            from_y: args.get("from_y").and_then(|v| v.as_u64()).unwrap_or(750) as u16,
            to_x: args.get("to_x").and_then(|v| v.as_u64()).unwrap_or(500) as u16,
            to_y: args.get("to_y").and_then(|v| v.as_u64()).unwrap_or(250) as u16,
            duration_ms: args.get("duration_ms").and_then(|v| v.as_u64()).unwrap_or(250) as u32,
        }),
        "type_text" => Ok(ActionCommand::TypeText {
            text: args
                .get("text")
                .and_then(|v| v.as_str())
                .ok_or("Missing 'text'")?
                .to_string(),
            submit: args.get("submit").and_then(|v| v.as_bool()).unwrap_or(false),
        }),
        "press_button" => {
            let b = args
                .get("button")
                .and_then(|v| v.as_str())
                .and_then(HardwareButton::from_str)
                .ok_or("Invalid hardware button")?;
            Ok(ActionCommand::PressButton { button: b })
        }
        "launch_app" | "open_app" | "launch" => {
            // If a URL was passed alongside Safari, directly open the URL in Safari!
            if let Some(raw_url) = args.get("url").and_then(|v| v.as_str()).filter(|s| !s.trim().is_empty()) {
                return Ok(ActionCommand::OpenUrl {
                    url: normalize_url(raw_url),
                });
            }
            let raw = args
                .get("bundle_id")
                .or_else(|| args.get("app"))
                .or_else(|| args.get("name"))
                .or_else(|| args.get("text"))
                .or_else(|| args.get("ref"))
                .and_then(|v| v.as_str())
                .ok_or("Missing 'bundle_id' or 'app' (e.g. 'safari' or 'com.apple.mobilesafari')")?;
            Ok(ActionCommand::LaunchApp {
                bundle_id: resolve_app_bundle_id(raw),
            })
        }
        "open_url" | "navigate" | "browse" | "open" => {
            if let Some(raw_url) = args
                .get("url")
                .or_else(|| args.get("text"))
                .and_then(|v| v.as_str())
                .filter(|s| !s.trim().is_empty())
            {
                return Ok(ActionCommand::OpenUrl {
                    url: normalize_url(raw_url),
                });
            }
            if action == "open" {
                if let Some(raw_app) = args
                    .get("bundle_id")
                    .or_else(|| args.get("app"))
                    .or_else(|| args.get("name"))
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.trim().is_empty())
                {
                    return Ok(ActionCommand::LaunchApp {
                        bundle_id: resolve_app_bundle_id(raw_app),
                    });
                }
            }
            Err("Missing 'url' (e.g. 'https://mesut.uk')".to_string())
        }
        "wait" => Ok(ActionCommand::Wait {
            duration_ms: args.get("duration_ms").and_then(|v| v.as_u64()).unwrap_or(500) as u32,
        }),
        other => Err(format!("Unsupported action '{other}'.")),
    }
}

fn normalize_url(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.contains("://") {
        trimmed.to_string()
    } else {
        format!("https://{trimmed}")
    }
}

fn resolve_app_bundle_id(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.contains('.') && !trimmed.contains(' ') {
        return trimmed.to_string();
    }
    match trimmed.to_ascii_lowercase().as_str() {
        "safari" | "browser" => "com.apple.mobilesafari".into(),
        "settings" | "ayarlar" => "com.apple.Preferences".into(),
        "calculator" | "hesap makinesi" => "com.apple.calculator".into(),
        "messages" | "mesajlar" => "com.apple.MobileSMS".into(),
        "mail" => "com.apple.mobilemail".into(),
        "notes" | "notlar" => "com.apple.mobilenotes".into(),
        "maps" | "haritalar" => "com.apple.Maps".into(),
        "photos" | "fotoğraflar" | "fotograflar" => "com.apple.mobileslideshow".into(),
        "camera" | "kamera" => "com.apple.camera".into(),
        "calendar" | "takvim" => "com.apple.mobilecal".into(),
        "clock" | "saat" => "com.apple.mobiletimer".into(),
        "weather" | "hava durumu" => "com.apple.weather".into(),
        "music" | "müzik" | "muzik" => "com.apple.Music".into(),
        "app store" | "appstore" => "com.apple.AppStore".into(),
        "vezir" => "com.vezir.mesut".into(),
        "youtube" => "com.google.ios.youtube".into(),
        "whatsapp" => "net.whatsapp.WhatsApp".into(),
        "instagram" => "com.burbn.instagram".into(),
        _ => trimmed.to_string(),
    }
}

pub fn mcp_tool_definitions() -> JsonValue {
    let prop = |ty: &str, desc: &str| {
        JsonValue::object(vec![
            ("type", JsonValue::String(ty.into())),
            ("description", JsonValue::String(desc.into())),
        ])
    };
    let tool = |name: &str, desc: &str, read_only: bool, destructive: bool, props: Vec<(&str, JsonValue)>, req: Vec<&str>| {
        JsonValue::object(vec![
            ("name", JsonValue::String(name.into())),
            ("description", JsonValue::String(desc.into())),
            (
                "annotations",
                JsonValue::object(vec![
                    ("readOnlyHint", JsonValue::Bool(read_only)),
                    ("destructiveHint", JsonValue::Bool(destructive)),
                ]),
            ),
            (
                "inputSchema",
                JsonValue::object(vec![
                    ("type", JsonValue::String("object".into())),
                    ("properties", JsonValue::object(props)),
                    (
                        "required",
                        JsonValue::Array(req.into_iter().map(|r| JsonValue::String(r.into())).collect()),
                    ),
                ]),
            ),
        ])
    };
    JsonValue::object(vec![(
        "tools",
        JsonValue::Array(vec![
            tool(
                "phone_list_devices",
                "List all available transports (iPhone Mirroring, iOS Simulator, CoreDevice, Demo) and connected devices.",
                true,
                false,
                vec![],
                vec![],
            ),
            tool(
                "phone_select_transport",
                "Switch the active live device transport: macos_continuity_mirror, simctl, coredevice, or virtual_demo.",
                false,
                false,
                vec![("transport", prop("string", "Target driver: macos_continuity_mirror, simctl, coredevice, or virtual_demo"))],
                vec!["transport"],
            ),
            tool(
                "phone_observe",
                "Capture a PII-redacted 0..1000 normalized ScreenSnapshot with regional tile diff from the active live device.",
                true,
                false,
                vec![],
                vec![],
            ),
            tool(
                "phone_act",
                "Execute a phone action (open_url, launch_app, tap, swipe, type_text, press_button) gated by PhoneLoom's Policy Firewall.",
                false,
                false,
                vec![
                    ("action", prop("string", "Action kind: open_url, launch_app, tap, swipe, type_text, press_button, wait")),
                    ("url", prop("string", "Web URL to open directly in Safari (for open_url, e.g. https://mesut.uk)")),
                    ("app", prop("string", "Friendly app name (for launch_app, e.g. safari, notes, maps, calculator, vezir)")),
                    ("bundle_id", prop("string", "Optional exact bundle ID (e.g. com.apple.mobilesafari)")),
                    ("ref", prop("string", "Element ref from phone_observe (e.g. e1)")),
                    ("x", prop("integer", "Normalized X coordinate 0..1000")),
                    ("y", prop("integer", "Normalized Y coordinate 0..1000")),
                    ("text", prop("string", "Text to type for type_text")),
                    ("button", prop("string", "Hardware button: home, lock, volume_up, volume_down, action, siri")),
                    ("approval_ticket_id", prop("string", "One-time ticket ID approved by a human for high-risk actions")),
                ],
                vec!["action"],
            ),
            tool(
                "phone_approve",
                "Approve or reject a pending high/medium-risk Policy Firewall ticket.",
                false,
                true,
                vec![
                    ("ticket_id", prop("string", "Pending approval ticket ID")),
                    ("approve", prop("boolean", "true to approve, false to reject")),
                ],
                vec!["ticket_id", "approve"],
            ),
            tool(
                "phone_policy_status",
                "List pending Policy Firewall approval tickets.",
                true,
                false,
                vec![],
                vec![],
            ),
        ]),
    )])
}

pub fn handle_mcp_jsonrpc(controller: &DaemonController, msg: &JsonValue) -> Option<JsonValue> {
    let req_id = msg.get("id")?.clone();
    let method = msg.get("method").and_then(|v| v.as_str()).unwrap_or("");

    let result = match method {
        "initialize" => JsonValue::object(vec![
            ("protocolVersion", JsonValue::String("2025-06-18".into())),
            (
                "serverInfo",
                JsonValue::object(vec![
                    ("name", JsonValue::String("phoneloom-phoned".into())),
                    ("version", JsonValue::String("0.2.0".into())),
                ]),
            ),
            (
                "capabilities",
                JsonValue::object(vec![("tools", JsonValue::object(vec![]))]),
            ),
        ]),
        "tools/list" => mcp_tool_definitions(),
        "tools/call" => {
            let params = msg.get("params");
            let name = params
                .and_then(|p| p.get("name"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let args = params
                .and_then(|p| p.get("arguments"))
                .cloned()
                .unwrap_or(JsonValue::object(vec![]));
            let payload = controller.call_tool(name, &args);
            let is_err = payload.get("error").is_some();
            JsonValue::object(vec![
                ("isError", JsonValue::Bool(is_err)),
                (
                    "content",
                    JsonValue::Array(vec![JsonValue::object(vec![
                        ("type", JsonValue::String("text".into())),
                        ("text", JsonValue::String(payload.to_json_string())),
                    ])]),
                ),
            ])
        }
        _ => JsonValue::object(vec![(
            "error",
            JsonValue::String(format!("Unknown MCP method '{method}'")),
        )]),
    };

    Some(JsonValue::object(vec![
        ("jsonrpc", JsonValue::String("2.0".into())),
        ("id", req_id),
        ("result", result),
    ]))
}

pub fn run_mcp_stdio(controller: Arc<DaemonController>) -> io::Result<()> {
    let stdin = io::stdin();
    let mut stdout = io::stdout();

    for line in stdin.lock().lines() {
        let line = line?;
        if line.trim().is_empty() {
            continue;
        }
        let Ok(msg) = json::parse(&line) else { continue; };
        if let Some(resp) = handle_mcp_jsonrpc(&controller, &msg) {
            writeln!(stdout, "{}", resp.to_json_string())?;
            stdout.flush()?;
        }
    }
    Ok(())
}
