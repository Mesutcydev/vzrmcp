//! PhoneLoom host daemon (`phoned` v0.2.0).
//!
//! Commands:
//!   phoned serve [--host 127.0.0.1] [--port 7740] [--token <secret>] [--transport auto|mirror|simctl|coredevice|demo]
//!   phoned mcp [--transport auto|mirror|simctl|coredevice|demo]
//!   phoned devices
//!   phoned doctor

mod http;
mod mcp;
mod transports;

use std::env;
use std::sync::Arc;

use mcp::{ActiveTransportKind, DaemonController};

fn parse_transport_flag(args: &[String]) -> Option<ActiveTransportKind> {
    let mut i = 1;
    while i < args.len() {
        if args[i] == "--transport" && i + 1 < args.len() {
            return ActiveTransportKind::from_str(&args[i + 1]);
        }
        i += 1;
    }
    None
}

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    let cmd = args.first().map(|s| s.as_str()).unwrap_or("help");

    let initial_transport = parse_transport_flag(&args);
    let controller = Arc::new(DaemonController::new(initial_transport));

    match cmd {
        "serve" => {
            let mut host = "127.0.0.1".to_string();
            let mut port = 7740u16;
            let mut token = env::var("PHONELOOM_AUTH").ok().filter(|s| !s.trim().is_empty());
            let mut i = 1;
            while i < args.len() {
                match args[i].as_str() {
                    "--host" if i + 1 < args.len() => {
                        host = args[i + 1].clone();
                        i += 2;
                    }
                    "--port" if i + 1 < args.len() => {
                        port = args[i + 1].parse().unwrap_or(7740);
                        i += 2;
                    }
                    "--token" if i + 1 < args.len() => {
                        let t = args[i + 1].trim().to_string();
                        token = if t.is_empty() { None } else { Some(t) };
                        i += 2;
                    }
                    _ => i += 1,
                }
            }
            eprintln!("Active transport: {}", controller.active_kind().as_str());
            if let Err(e) = http::serve_http(&host, port, token, controller) {
                eprintln!("Server error: {e}");
                std::process::exit(1);
            }
        }
        "mcp" => {
            if let Err(e) = mcp::run_mcp_stdio(controller) {
                eprintln!("MCP server error: {e}");
                std::process::exit(1);
            }
        }
        "devices" => {
            println!("{}", controller.devices_json().to_json_string());
        }
        "doctor" => {
            println!("PhoneLoom Host Doctor (v0.2.0)");
            println!("  Active transport   : {}", controller.active_kind().as_str());
            println!("  Continuity adapter : {}", transports::find_continuity_adapter().map(|p| p.display().to_string()).unwrap_or_else(|| "not found".into()));
            println!("  iPhone Mirroring   : {}", if transports::ContinuityMirrorTransport::is_window_visible() { "visible (LIVE)" } else { "not open" });
            println!("  CoreDevice phones  : {}", transports::discover_coredevice_phones().len());
            println!("  Booted simulators  : {}", transports::discover_booted_simulators().len());
            println!("  Policy Firewall    : active (auto_approve_max = LOW_RISK_ACTION)");
            println!("  PII Redactor       : active (OTP, Luhn cards, API secrets, emails, secure fields)");
        }
        _ => {
            println!("PhoneLoom Host Daemon (phoned v0.2.0)");
            println!("Usage:");
            println!("  phoned serve [--host 127.0.0.1] [--port 7740] [--token <secret>] [--transport auto|mirror|simctl|coredevice|demo]");
            println!("  phoned mcp [--transport auto|mirror|simctl|coredevice|demo]");
            println!("  phoned devices");
            println!("  phoned doctor");
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use phonecore::json;

    #[test]
    fn end_to_end_controller_and_vezir_envelope() {
        let ctrl = DaemonController::new(Some(ActiveTransportKind::VirtualDemo));
        let snap = ctrl.observe().expect("observe ok");
        assert_eq!(snap.frame_seq, 1);

        // Vezir heartbeat envelope
        let hb_req = json::parse(r#"{"version":"1.0","type":"heartbeat","id":"h1","risk_level":"SAFE_READ","payload":{}}"#).unwrap();
        let hb_resp = ctrl.handle_vezir_envelope(&hb_req);
        assert_eq!(hb_resp.get("type").and_then(|v| v.as_str()), Some("heartbeat"));

        // Transport switch tool
        let sw = ctrl.call_tool("phone_select_transport", &json::parse(r#"{"transport":"virtual_demo"}"#).unwrap());
        assert_eq!(sw.get("ok").and_then(|v| v.as_bool()), Some(true));

        // High-risk delete tap must require approval
        let res = ctrl.call_tool(
            "phone_act",
            &json::parse(r#"{"action":"tap","ref":"e3"}"#).unwrap(),
        );
        assert_eq!(res.get("executed").and_then(|v| v.as_bool()), Some(false));
        let ticket_id = res
            .get("verdict")
            .and_then(|v| v.get("ticket_id"))
            .and_then(|v| v.as_str())
            .expect("ticket_id present")
            .to_string();

        // Approve and re-run with ticket
        ctrl.decide_approval(&ticket_id, true);
        let approved_res = ctrl.call_tool(
            "phone_act",
            &json::parse(&format!(r#"{{"action":"tap","ref":"e3","approval_ticket_id":"{ticket_id}"}}"#)).unwrap(),
        );
        assert_eq!(approved_res.get("executed").and_then(|v| v.as_bool()), Some(true));
    }

    #[test]
    fn open_url_and_friendly_app_aliases() {
        let ctrl = DaemonController::new(Some(ActiveTransportKind::VirtualDemo));

        // Direct open_url normalizes missing https://
        let r1 = ctrl.call_tool(
            "phone_act",
            &json::parse(r#"{"action":"open_url","url":"mesut.uk"}"#).unwrap(),
        );
        assert_eq!(r1.get("executed").and_then(|v| v.as_bool()), Some(true));
        let msg1 = r1.get("outcome").and_then(|v| v.get("message")).and_then(|v| v.as_str()).unwrap_or("");
        assert!(msg1.contains("https://mesut.uk"), "unexpected msg1: {msg1}");

        // Friendly app name resolves to com.apple.mobilesafari
        let r2 = ctrl.call_tool(
            "phone_act",
            &json::parse(r#"{"action":"launch_app","app":"safari"}"#).unwrap(),
        );
        assert_eq!(r2.get("executed").and_then(|v| v.as_bool()), Some(true));
        let msg2 = r2.get("outcome").and_then(|v| v.get("message")).and_then(|v| v.as_str()).unwrap_or("");
        assert!(msg2.contains("com.apple.mobilesafari"), "unexpected msg2: {msg2}");

        // launch_app with url upgrades directly to OpenUrl
        let r3 = ctrl.call_tool(
            "phone_act",
            &json::parse(r#"{"action":"launch_app","app":"safari","url":"mesut.uk"}"#).unwrap(),
        );
        assert_eq!(r3.get("executed").and_then(|v| v.as_bool()), Some(true));
        let msg3 = r3.get("outcome").and_then(|v| v.get("message")).and_then(|v| v.as_str()).unwrap_or("");
        assert!(msg3.contains("https://mesut.uk"), "unexpected msg3: {msg3}");

        // Turkish alias for Settings still hits Policy Firewall (com.apple.Preferences)
        let r4 = ctrl.call_tool(
            "phone_act",
            &json::parse(r#"{"action":"launch_app","app":"ayarlar"}"#).unwrap(),
        );
        assert_eq!(r4.get("executed").and_then(|v| v.as_bool()), Some(false));

        // Alias action "open" with url works too
        let r5 = ctrl.call_tool(
            "phone_act",
            &json::parse(r#"{"action":"open","url":"mesut.uk"}"#).unwrap(),
        );
        assert_eq!(r5.get("executed").and_then(|v| v.as_bool()), Some(true));
    }
}
