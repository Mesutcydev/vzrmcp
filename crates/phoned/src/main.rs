//! vzrmcp host daemon (`phoned` v1.0.0).
//!
//! Commands:
//!   phoned serve [--host 127.0.0.1] [--port 7740] [--token <secret>] [--transport auto|mirror|simctl|coredevice|demo]
//!   phoned mcp [--transport auto|mirror|simctl|coredevice|demo]
//!   phoned devices
//!   phoned doctor

mod dev_tools;
mod http;
mod linux_vm;
mod mac_tools;
mod mcp;
mod media_tools;
mod memory_tools;
mod packs;
mod pairing;
mod pim_tools;
mod transports;
mod web_tools;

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

    match cmd {
        "serve" => {
            let controller = Arc::new(DaemonController::new_deferred(initial_transport));
            controller.start_background_services(initial_transport.is_none());
            let mut host = "127.0.0.1".to_string();
            let mut port = 7740u16;
            let mut token = env::var("VZRMCP_AUTH").ok().filter(|s| !s.trim().is_empty());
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
            let is_loopback_bind = matches!(host.as_str(), "127.0.0.1" | "::1" | "localhost");
            if !is_loopback_bind && token.is_none() {
                eprintln!("Refusing to bind non-loopback host '{host}' without VZRMCP_AUTH / --token.");
                std::process::exit(1);
            }
            eprintln!("Active transport: {}", controller.active_kind().as_str());
            if let Err(e) = http::serve_http(&host, port, token, controller) {
                eprintln!("Server error: {e}");
                std::process::exit(1);
            }
        }
        "mcp" => {
            let controller = Arc::new(DaemonController::new(initial_transport));
            if let Err(e) = mcp::run_mcp_stdio(controller) {
                eprintln!("MCP server error: {e}");
                std::process::exit(1);
            }
        }
        "devices" => {
            let controller = Arc::new(DaemonController::new(initial_transport));
            println!("{}", controller.devices_json().to_json_string());
        }
        "doctor" => {
            let controller = Arc::new(DaemonController::new(initial_transport));
            println!("vzrmcp Host Doctor (v1.0.0)");
            println!("  Active transport   : {}", controller.active_kind().as_str());
            println!("  Enabled packs      : {}", controller.enabled_pack_ids().join(", "));
            println!("  Continuity adapter : {}", transports::find_continuity_adapter().map(|p| p.display().to_string()).unwrap_or_else(|| "not found".into()));
            println!("  iPhone Mirroring   : {}", if transports::ContinuityMirrorTransport::is_window_visible() { "visible (LIVE)" } else { "not open" });
            println!("  CoreDevice phones  : {}", transports::discover_coredevice_phones().len());
            println!("  Booted simulators  : {}", transports::discover_booted_simulators().len());
            println!("  Policy Firewall    : active (auto_approve_max = LOW_RISK_ACTION)");
            println!("  PII Redactor       : active (OTP, Luhn cards, API secrets, emails, secure fields)");
        }
        _ => {
            println!("vzrmcp Host Daemon (phoned v1.0.0)");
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
    fn phone_task_runs_multi_step_plan_and_stops_on_firewall() {
        let ctrl = DaemonController::new(Some(ActiveTransportKind::VirtualDemo));

        // A full plan: app launch, wait, label tap, type into a field, scroll, observe.
        let res = ctrl.call_tool(
            "phone_task",
            &json::parse(
                r#"{"steps":[
                    {"action":"launch_app","app":"maps"},
                    {"action":"wait","duration_ms":10},
                    {"action":"tap_text","text":"Search Catalog"},
                    {"action":"type_text","text":"coffee","into":"Search Catalog"},
                    {"action":"scroll","direction":"down","amount":300},
                    {"action":"observe"}
                ]}"#,
            )
            .unwrap(),
        );
        assert_eq!(res.get("ok").and_then(|v| v.as_bool()), Some(true));
        assert_eq!(res.get("completed").and_then(|v| v.as_u64()), Some(6));
        let steps = res.get("steps").and_then(|v| v.as_array()).expect("steps array");
        assert_eq!(steps.len(), 6);
        assert_eq!(
            steps[2].get("target").and_then(|v| v.as_str()),
            Some("Search Catalog [e1]")
        );
        let final_els = res
            .get("final")
            .and_then(|f| f.get("elements"))
            .and_then(|e| e.as_array())
            .map(|a| a.len())
            .unwrap_or(0);
        assert!(final_els > 0);

        // A high-risk label tap pauses the plan with an approval ticket.
        let res2 = ctrl.call_tool(
            "phone_task",
            &json::parse(r#"{"steps":[{"action":"tap_text","text":"Checkout"}]}"#).unwrap(),
        );
        assert_eq!(res2.get("ok").and_then(|v| v.as_bool()), Some(false));
        assert_eq!(res2.get("completed").and_then(|v| v.as_u64()), Some(0));
        let ticket = res2
            .get("steps")
            .and_then(|s| s.as_array())
            .and_then(|a| a.first())
            .and_then(|st| st.get("verdict"))
            .and_then(|v| v.get("ticket_id"))
            .and_then(|v| v.as_str());
        assert!(ticket.is_some(), "expected a pending approval ticket");

        // Missing label stops cleanly instead of hanging.
        let res3 = ctrl.call_tool(
            "phone_task",
            &json::parse(r#"{"steps":[{"action":"tap_text","text":"No Such Button"}]}"#).unwrap(),
        );
        assert_eq!(res3.get("ok").and_then(|v| v.as_bool()), Some(false));
    }

    #[test]
    fn approval_ticket_is_bound_to_the_exact_action_and_device() {
        let ctrl = DaemonController::new(Some(ActiveTransportKind::VirtualDemo));
        let res = ctrl.call_tool(
            "phone_act",
            &json::parse(r#"{"action":"tap","ref":"e3"}"#).unwrap(),
        );
        let ticket = res
            .get("verdict")
            .and_then(|v| v.get("ticket_id"))
            .and_then(|v| v.as_str())
            .expect("ticket")
            .to_string();
        ctrl.decide_approval(&ticket, true);
        // A ticket approved for "tap e3" must not authorize a different action.
        let wrong = ctrl.call_tool(
            "phone_act",
            &json::parse(&format!(
                r#"{{"action":"press_button","button":"lock","approval_ticket_id":"{ticket}"}}"#
            ))
            .unwrap(),
        );
        assert_eq!(wrong.get("executed").and_then(|v| v.as_bool()), Some(false));
        let reason = wrong
            .get("verdict")
            .and_then(|v| v.get("reason"))
            .and_then(|v| v.as_str())
            .unwrap_or("");
        assert!(reason.contains("different action"), "reason was: {reason}");
    }

    #[test]
    fn task_wait_assert_scroll_and_recipes_work_in_demo() {
        let recipe_path = std::env::temp_dir().join(format!(
            "vzrmcp_recipes_test_{}.json",
            std::process::id()
        ));
        let _ = std::fs::remove_file(&recipe_path);
        let ctrl = DaemonController::with_recipes_path(
            Some(ActiveTransportKind::VirtualDemo),
            recipe_path.clone(),
        );

        let res = ctrl.call_tool(
            "phone_task",
            &json::parse(
                r#"{"steps":[
                    {"action":"wait_for_text","text":"Search Catalog","timeout_ms":1000},
                    {"action":"assert_text","text":"Search Catalog"},
                    {"action":"scroll_to_text","text":"Search Catalog","max_scrolls":2},
                    {"action":"assert_text","text":"Definitely Not On Screen","timeout_ms":100}
                ]}"#,
            )
            .unwrap(),
        );
        assert_eq!(res.get("ok").and_then(|v| v.as_bool()), Some(false));
        assert_eq!(res.get("completed").and_then(|v| v.as_u64()), Some(4 - 1));

        let save = ctrl.call_tool(
            "phone_recipe_save",
            &json::parse(
                r#"{"name":"Demo Note","description":"Read the screen","steps":[{"action":"observe"}]}"#,
            )
            .unwrap(),
        );
        assert_eq!(save.get("ok").and_then(|v| v.as_bool()), Some(true));
        let list = ctrl.call_tool("phone_recipe_list", &json::parse("{}").unwrap());
        assert_eq!(
            list.get("recipes").and_then(|v| v.as_array()).map(|a| a.len()),
            Some(1)
        );
        let run = ctrl.call_tool(
            "phone_recipe_run",
            &json::parse(r#"{"name":"demo note"}"#).unwrap(),
        );
        assert_eq!(run.get("ok").and_then(|v| v.as_bool()), Some(true));
        assert_eq!(run.get("recipe").and_then(|v| v.as_str()), Some("demo note"));
        let del = ctrl.call_tool(
            "phone_recipe_delete",
            &json::parse(r#"{"name":"Demo Note"}"#).unwrap(),
        );
        assert_eq!(del.get("ok").and_then(|v| v.as_bool()), Some(true));
        let _ = std::fs::remove_file(&recipe_path);
    }

    #[test]
    fn open_url_and_friendly_app_aliases() {
        let ctrl = DaemonController::new(Some(ActiveTransportKind::VirtualDemo));

        // Direct open_url normalizes missing https://
        let r1 = ctrl.call_tool(
            "phone_act",
            &json::parse(r#"{"action":"open_url","url":"example.com"}"#).unwrap(),
        );
        assert_eq!(r1.get("executed").and_then(|v| v.as_bool()), Some(true));
        let msg1 = r1.get("outcome").and_then(|v| v.get("message")).and_then(|v| v.as_str()).unwrap_or("");
        assert!(msg1.contains("https://example.com"), "unexpected msg1: {msg1}");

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
            &json::parse(r#"{"action":"launch_app","app":"safari","url":"example.com"}"#).unwrap(),
        );
        assert_eq!(r3.get("executed").and_then(|v| v.as_bool()), Some(true));
        let msg3 = r3.get("outcome").and_then(|v| v.get("message")).and_then(|v| v.as_str()).unwrap_or("");
        assert!(msg3.contains("https://example.com"), "unexpected msg3: {msg3}");

        // Turkish alias for Settings still hits Policy Firewall (com.apple.Preferences)
        let r4 = ctrl.call_tool(
            "phone_act",
            &json::parse(r#"{"action":"launch_app","app":"ayarlar"}"#).unwrap(),
        );
        assert_eq!(r4.get("executed").and_then(|v| v.as_bool()), Some(false));

        // Alias action "open" with url works too
        let r5 = ctrl.call_tool(
            "phone_act",
            &json::parse(r#"{"action":"open","url":"example.com"}"#).unwrap(),
        );
        assert_eq!(r5.get("executed").and_then(|v| v.as_bool()), Some(true));

        // Turkish uppercase non-ASCII app aliases resolve properly.
        let r6 = ctrl.call_tool(
            "phone_act",
            &json::parse(r#"{"action":"launch_app","app":"FOTOĞRAFLAR"}"#).unwrap(),
        );
        let msg6 = r6.get("outcome").and_then(|v| v.get("message")).and_then(|v| v.as_str()).unwrap_or("");
        assert!(msg6.contains("com.apple.mobileslideshow"), "unexpected msg6: {msg6}");
    }

    #[test]
    fn select_transport_clears_stale_frame_and_emits_event() {
        let ctrl = DaemonController::new(Some(ActiveTransportKind::VirtualDemo));
        let seq_before = ctrl.event_bus().current_seq();
        let _ = ctrl.observe().expect("observe ok");
        let sw = ctrl.select_transport("virtual_demo");
        assert_eq!(sw.get("ok").and_then(|v| v.as_bool()), Some(true));
        assert!(ctrl.event_bus().current_seq() > seq_before);
        // After switching transport, screen_is_secure must be false until a new observation runs.
        assert!(!ctrl.screen_is_secure());
    }
}
