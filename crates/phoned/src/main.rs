//! PhoneLoom host daemon (`phoned`).
//!
//! Commands:
//!   phoned serve [--host 127.0.0.1] [--port 7740]
//!   phoned mcp
//!   phoned devices
//!   phoned doctor

mod http;
mod mcp;
mod transports;

use std::env;
use std::sync::Arc;

use mcp::DaemonController;
use transports::VirtualDemoTransport;

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    let cmd = args.first().map(|s| s.as_str()).unwrap_or("help");

    let controller = Arc::new(DaemonController::new(Box::new(VirtualDemoTransport::new())));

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
            println!("PhoneLoom Host Doctor");
            println!("  CoreDevice phones : {}", transports::discover_coredevice_phones().len());
            println!("  Booted simulators : {}", transports::discover_booted_simulators().len());
            println!("  Policy Firewall   : active (auto_approve_max = LOW_RISK_ACTION)");
            println!("  PII Redactor      : active (OTP, Luhn cards, API secrets, emails, secure fields)");
        }
        _ => {
            println!("PhoneLoom Host Daemon (phoned v0.1.0)");
            println!("Usage:");
            println!("  phoned serve [--host 127.0.0.1] [--port 7740]  Start HTTP API, Vezir Bridge & Web Console");
            println!("  phoned mcp                                     Start stdio MCP server for Claude/Codex/Cursor");
            println!("  phoned devices                                 List discovered iOS devices & capabilities");
            println!("  phoned doctor                                  Run local host capability diagnostics");
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use phonecore::json;

    #[test]
    fn end_to_end_controller_and_vezir_envelope() {
        let ctrl = DaemonController::new(Box::new(VirtualDemoTransport::new()));
        let snap = ctrl.observe().expect("observe ok");
        assert_eq!(snap.frame_seq, 1);

        // Vezir heartbeat envelope
        let hb_req = json::parse(r#"{"version":"1.0","type":"heartbeat","id":"h1","risk_level":"SAFE_READ","payload":{}}"#).unwrap();
        let hb_resp = ctrl.handle_vezir_envelope(&hb_req);
        assert_eq!(hb_resp.get("type").and_then(|v| v.as_str()), Some("heartbeat"));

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
}
