//! Shared daemon controller + Model Context Protocol (MCP) JSON-RPC 2.0 stdio server.

use std::io::{self, BufRead, Write};
use std::sync::{Arc, Mutex};

use phonecore::json::{self, JsonValue};
use phonecore::policy::{PolicyConfig, PolicyFirewall, PolicyVerdict};
use phonecore::schema::{ActionCommand, ActionTarget, HardwareButton, RiskTier, ScreenSnapshot, VezirEnvelope};
use phonecore::transport::{
    negotiate_best_transport, DeviceDescriptor, DeviceTransport, FrameSlot, NegotiationProfile,
};

pub struct DaemonController {
    transport: Box<dyn DeviceTransport>,
    firewall: Mutex<PolicyFirewall>,
    frame_slot: FrameSlot,
}

impl DaemonController {
    pub fn new(transport: Box<dyn DeviceTransport>) -> Self {
        Self {
            transport,
            firewall: Mutex::new(PolicyFirewall::new(PolicyConfig::default())),
            frame_slot: FrameSlot::new(),
        }
    }

    pub fn devices_json(&self) -> JsonValue {
        let mut all = vec![self.transport.descriptor()];
        all.extend(crate::transports::discover_coredevice_phones());
        all.extend(crate::transports::discover_booted_simulators());

        let selected_idx = negotiate_best_transport(&all, NegotiationProfile::BestFidelity);
        let selected = selected_idx
            .and_then(|i| all.get(i))
            .map(|d| d.to_json())
            .unwrap_or(JsonValue::Null);

        JsonValue::object(vec![
            (
                "devices",
                JsonValue::Array(all.into_iter().map(|d| d.to_json()).collect()),
            ),
            ("selected", selected),
        ])
    }

    pub fn descriptor(&self) -> DeviceDescriptor {
        self.transport.descriptor()
    }

    pub fn observe(&self) -> Result<ScreenSnapshot, String> {
        let snap = self.transport.observe().map_err(|e| e.to_string())?;
        self.frame_slot.publish(snap.clone());
        Ok(snap)
    }

    pub fn act(
        &self,
        cmd: ActionCommand,
        approval_ticket_id: Option<&str>,
    ) -> JsonValue {
        let latest = self.frame_slot.latest().map(|(_, s)| s);
        let verdict = {
            let mut fw = self.firewall.lock().unwrap();
            fw.evaluate(&cmd, latest.as_ref(), approval_ticket_id)
        };

        match &verdict {
            PolicyVerdict::Allow { .. } => match self.transport.execute(&cmd, latest.as_ref()) {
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

    /// Handles Vezir's paired agent bridge envelope format (`tools_list`, `tool_call`, `heartbeat`).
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
                payload: JsonValue::object(vec![("status", JsonValue::String("alive".into()))]),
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
            "phone_observe" => match self.observe() {
                Ok(snap) => snap.to_json(),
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
        "launch_app" => Ok(ActionCommand::LaunchApp {
            bundle_id: args
                .get("bundle_id")
                .and_then(|v| v.as_str())
                .ok_or("Missing 'bundle_id'")?
                .to_string(),
        }),
        "wait" => Ok(ActionCommand::Wait {
            duration_ms: args.get("duration_ms").and_then(|v| v.as_u64()).unwrap_or(500) as u32,
        }),
        other => Err(format!("Unsupported action '{other}'.")),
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
                "List connected iPhones, Simulators, and negotiated transport capabilities.",
                true,
                false,
                vec![],
                vec![],
            ),
            tool(
                "phone_observe",
                "Capture a PII-redacted 0..1000 normalized ScreenSnapshot with regional tile diff.",
                true,
                false,
                vec![],
                vec![],
            ),
            tool(
                "phone_act",
                "Execute a phone action (tap, swipe, type_text, launch_app, press_button) gated by PhoneLoom's deterministic Policy Firewall.",
                false,
                false,
                vec![
                    ("action", prop("string", "Action kind: tap, swipe, type_text, launch_app, press_button, wait")),
                    ("ref", prop("string", "Element ref from phone_observe (e.g. e1)")),
                    ("x", prop("integer", "Normalized X coordinate 0..1000")),
                    ("y", prop("integer", "Normalized Y coordinate 0..1000")),
                    ("text", prop("string", "Text to type for type_text")),
                    ("bundle_id", prop("string", "App bundle ID for launch_app")),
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

/// Handles a single JSON-RPC 2.0 MCP message (shared by both stdio and Streamable HTTP `/mcp`).
/// Returns `None` for notifications that do not expect a JSON-RPC reply.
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
                    ("version", JsonValue::String("0.1.0".into())),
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

/// Runs the stdio JSON-RPC 2.0 MCP server loop.
pub fn run_mcp_stdio(controller: Arc<DaemonController>) -> io::Result<()> {
    let stdin = io::stdin();
    let mut stdout = io::stdout();

    for line in stdin.lock().lines() {
        let line = line?;
        if line.trim().is_empty() {
            continue;
        }
        let Ok(msg) = json::parse(&line) else {
            continue;
        };
        if let Some(resp) = handle_mcp_jsonrpc(&controller, &msg) {
            writeln!(stdout, "{}", resp.to_json_string())?;
            stdout.flush()?;
        }
    }
    Ok(())
}
