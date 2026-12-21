//! Zero-dependency multi-threaded HTTP/1.1 server for:
//! - Streamable HTTP MCP (`POST /mcp`, protocols `2025-11-25` & `2025-06-18`)
//! - REST API, Tool Packs, Discovery & legacy Vezir Bridge envelopes (`/api/v1/*`)
//! - Embedded vzrmcp Live Web Console (`/`)

use std::collections::BTreeMap;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{IpAddr, TcpListener, TcpStream};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::thread;
use std::time::{Duration, Instant};

use phonecore::json::{self, JsonValue};

use crate::mcp::{handle_mcp_jsonrpc, parse_action_command, ActiveTransportKind, DaemonController, PreviewMeta, PreviewOutcome};

const WEB_CONSOLE_HTML: &str = include_str!("../../../apps/web-console/index.html");
const MAX_CONCURRENT_CONNS: usize = 64;
const MAX_BODY_BYTES: usize = 2 * 1024 * 1024;

struct ConnPermit(Arc<AtomicUsize>);
impl Drop for ConnPermit {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::AcqRel);
    }
}

fn is_loopback_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => v4.is_loopback(),
        IpAddr::V6(v6) => {
            v6.is_loopback()
                || v6.to_ipv4_mapped().is_some_and(|v4| v4.is_loopback())
        }
    }
}

pub fn serve_http(
    host: &str,
    port: u16,
    auth_token: Option<String>,
    controller: Arc<DaemonController>,
) -> std::io::Result<()> {
    let addr = format!("{host}:{port}");
    let listener = TcpListener::bind(&addr)?;
    let token = Arc::new(auth_token);
    let active_conns = Arc::new(AtomicUsize::new(0));
    eprintln!("vzrmcp daemon listening on http://{addr}");
    eprintln!("  Web Console  : http://{addr}/");
    eprintln!("  Streamable MCP: http://{addr}/mcp");
    eprintln!("  Vezir Bridge : POST http://{addr}/api/v1/vezir/envelope");
    if token.is_some() {
        eprintln!("  Bearer Auth  : enabled for /mcp");
    }

    for stream in listener.incoming() {
        let Ok(mut stream) = stream else { continue };
        let prev = active_conns.fetch_add(1, Ordering::AcqRel);
        if prev >= MAX_CONCURRENT_CONNS {
            active_conns.fetch_sub(1, Ordering::AcqRel);
            let _ = write_json(
                &mut stream,
                "503 Service Unavailable",
                &JsonValue::object(vec![("error", JsonValue::String("Too many concurrent connections.".into()))]),
                None,
            );
            continue;
        }
        let permit = ConnPermit(Arc::clone(&active_conns));
        let ctrl = Arc::clone(&controller);
        let tok = Arc::clone(&token);
        let _ = thread::Builder::new().name("http-conn".into()).spawn(move || {
            let _permit = permit;
            let _ = handle_connection(stream, ctrl, tok);
        });
    }
    Ok(())
}

fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (x, y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}


struct RateBucket {
    tokens: f64,
    updated: Instant,
}

/// Small per-IP token bucket so preview/REST polling cannot starve the daemon.
fn rate_allow(peer: Option<IpAddr>, class: &str, rate: f64, burst: f64) -> bool {
    static LIMITER: OnceLock<Mutex<BTreeMap<String, RateBucket>>> = OnceLock::new();
    let map = LIMITER.get_or_init(|| Mutex::new(BTreeMap::new()));
    let ip = peer.map(|p| p.to_string()).unwrap_or_else(|| "unknown".to_string());
    let now = Instant::now();
    let mut guard = map.lock().unwrap_or_else(|e| e.into_inner());
    if guard.len() > 2048 {
        guard.retain(|_, bucket| now.duration_since(bucket.updated) < Duration::from_secs(30));
    }
    let bucket = guard
        .entry(format!("{ip}:{class}"))
        .or_insert(RateBucket { tokens: burst, updated: now });
    let elapsed = now.duration_since(bucket.updated).as_secs_f64();
    bucket.tokens = (bucket.tokens + elapsed * rate).min(burst);
    bucket.updated = now;
    if bucket.tokens >= 1.0 {
        bucket.tokens -= 1.0;
        true
    } else {
        false
    }
}

fn handle_connection(
    mut stream: TcpStream,
    ctrl: Arc<DaemonController>,
    auth_token: Arc<Option<String>>,
) -> std::io::Result<()> {
    let _ = stream.set_read_timeout(Some(Duration::from_secs(15)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(15)));
    let mut reader = BufReader::new(stream.try_clone()?);
    let mut request_line = String::new();
    if reader.read_line(&mut request_line)? == 0 {
        return Ok(());
    }
    if request_line.len() > 8192 {
        return write_json(
            &mut stream,
            "414 URI Too Long",
            &JsonValue::object(vec![("error", JsonValue::String("Request line too long".into()))]),
            None,
        );
    }
    let parts: Vec<&str> = request_line.split_whitespace().collect();
    if parts.len() < 2 {
        return Ok(());
    }
    let method = parts[0];
    let raw_target = parts[1];
    let path = raw_target.split('?').next().unwrap_or(raw_target);
    let query = raw_target.split_once('?').map(|(_, q)| q).unwrap_or("");

    let mut content_length = 0usize;
    let mut auth_header: Option<String> = None;
    let mut if_none_match: Option<String> = None;
    let mut header_count = 0usize;
    loop {
        let mut line = String::new();
        let n = reader.read_line(&mut line)?;
        if n == 0 || line == "\r\n" || line == "\n" {
            break;
        }
        header_count += 1;
        if header_count > 64 || line.len() > 8192 {
            return write_json(
                &mut stream,
                "431 Request Header Fields Too Large",
                &JsonValue::object(vec![("error", JsonValue::String("Headers too large".into()))]),
                None,
            );
        }
        if let Some((k, v)) = line.split_once(':') {
            let key = k.trim();
            if key.eq_ignore_ascii_case("content-length") {
                let parsed = v.trim().parse::<usize>().unwrap_or(0);
                if parsed > MAX_BODY_BYTES {
                    return write_json(
                        &mut stream,
                        "413 Payload Too Large",
                        &JsonValue::object(vec![("error", JsonValue::String("Request body exceeds 2 MiB limit".into()))]),
                        None,
                    );
                }
                content_length = parsed;
            } else if key.eq_ignore_ascii_case("authorization") {
                auth_header = Some(v.trim().to_string());
            } else if key.eq_ignore_ascii_case("if-none-match") {
                if_none_match = Some(v.trim().to_string());
            }
        }
    }

    let mut body = vec![0u8; content_length];
    if content_length > 0 {
        reader.read_exact(&mut body)?;
    }
    let body_str = String::from_utf8_lossy(&body);

    let peer = stream.peer_addr().ok().map(|a| a.ip());
    let loopback = peer.map(is_loopback_ip).unwrap_or(false);

    // Handle CORS preflight before auth checks so browser/WKWebView MCP clients work cleanly.
    if method == "OPTIONS" {
        return write_cors_preflight(&mut stream);
    }

    // Bearer token:
    // - always for /mcp and /api/v1/vezir/envelope (as before);
    // - for every other /api/v1/* route when the caller is NOT this Mac,
    //   except the safe metadata endpoint /api/v1/discovery (never leaks secrets or paths).
    let needs_auth = matches!(path, "/mcp" | "/api/v1/vezir/envelope")
        || (path.starts_with("/api/v1/") && !loopback && path != "/api/v1/discovery");
    if needs_auth {
        if let Some(expected) = auth_token.as_ref() {
            let expected_hdr = format!("Bearer {expected}");
            let ok = auth_header
                .as_deref()
                .map(|got| constant_time_eq(got.as_bytes(), expected_hdr.as_bytes()))
                .unwrap_or(false);
            if !ok {
                return write_json(
                    &mut stream,
                    "401 Unauthorized",
                    &JsonValue::object(vec![("error", JsonValue::String("Bearer token required".into()))]),
                    None,
                );
            }
        }
    }

    let (rate_class, rate, burst) = if path == "/api/v1/vm/screen" || path == "/api/v1/frame.jpg" {
        ("screen", if loopback { 20.0 } else { 10.0 }, if loopback { 16.0 } else { 8.0 })
    } else if matches!(path, "/api/v1/vm/exec" | "/api/v1/vm/browser" | "/api/v1/vm/control" | "/api/v1/vm/input" | "/api/v1/vm/task" | "/api/v1/task" | "/api/v1/act") {
        ("vm", if loopback { 8.0 } else { 4.0 }, if loopback { 12.0 } else { 6.0 })
    } else {
        ("rest", if loopback { 60.0 } else { 30.0 }, if loopback { 40.0 } else { 20.0 })
    };
    if !rate_allow(peer, rate_class, rate, burst) {
        return write_json(
            &mut stream,
            "429 Too Many Requests",
            &JsonValue::object(vec![("error", JsonValue::String("Rate limit exceeded; slow down.".into()))]),
            None,
        );
    }

    match (method, path) {
        ("GET", "/") | ("GET", "/index.html") => write_response(
            &mut stream,
            "200 OK",
            "text/html; charset=utf-8",
            WEB_CONSOLE_HTML.as_bytes(),
            None,
        ),
        ("GET", "/mcp") => write_json(
            &mut stream,
            "200 OK",
            &JsonValue::object(vec![
                ("ok", JsonValue::Bool(true)),
                ("name", JsonValue::String("vzrmcp".into())),
                ("version", JsonValue::String("1.0.0".into())),
                ("protocol", JsonValue::String("MCP Streamable HTTP (2025-11-25 / 2025-06-18)".into())),
                ("usage", JsonValue::String("Send POST JSON-RPC 2.0 requests here from any MCP client or LocalMCPKit on iOS.".into())),
            ]),
            Some("vzrmcp-session-1"),
        ),
        ("DELETE", "/mcp") => write_response(&mut stream, "204 No Content", "text/plain", b"", None),
        ("POST", "/mcp") => match json::parse(&body_str) {
            Ok(msg) => match handle_mcp_jsonrpc(&ctrl, &msg) {
                Some(resp) => write_json(&mut stream, "200 OK", &resp, Some("vzrmcp-session-1")),
                None => write_response(&mut stream, "202 Accepted", "application/json", b"", Some("vzrmcp-session-1")),
            },
            Err(e) => write_json(
                &mut stream,
                "400 Bad Request",
                &JsonValue::object(vec![("error", JsonValue::String(e.to_string()))]),
                None,
            ),
        },
        ("GET", "/api/v1/discovery") => {
            write_json(&mut stream, "200 OK", &ctrl.discovery_json(auth_token.is_some()), None)
        }
        ("GET", "/api/v1/packs") => {
            write_json(&mut stream, "200 OK", &ctrl.packs_status_json(), None)
        }
        ("POST", "/api/v1/packs") => match json::parse(&body_str) {
            Ok(args) => write_json(&mut stream, "200 OK", &ctrl.update_packs(&args), None),
            Err(e) => write_json(
                &mut stream,
                "400 Bad Request",
                &JsonValue::object(vec![("error", JsonValue::String(e.to_string()))]),
                None,
            ),
        },
        ("POST", "/api/v1/workspace/folders") => match json::parse(&body_str) {
            Ok(args) => write_json(&mut stream, "200 OK", &ctrl.update_workspace_folders(&args), None),
            Err(e) => write_json(
                &mut stream,
                "400 Bad Request",
                &JsonValue::object(vec![("error", JsonValue::String(e.to_string()))]),
                None,
            ),
        },
        ("GET", "/api/v1/health") => {
            let payload = JsonValue::object(vec![
                ("ok", JsonValue::Bool(true)),
                ("service", JsonValue::String("vzrmcp-phoned".into())),
                ("device", ctrl.descriptor().to_json()),
            ]);
            write_json(&mut stream, "200 OK", &payload, None)
        }
        ("GET", "/api/v1/devices") => write_json(&mut stream, "200 OK", &ctrl.devices_json(), None),
        ("POST", "/api/v1/transport/select") => match json::parse(&body_str) {
            Ok(args) => {
                if let Some(device) = args
                    .get("device_id")
                    .or_else(|| args.get("device"))
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.trim().is_empty())
                {
                    write_json(&mut stream, "200 OK", &ctrl.select_device(device), None)
                } else {
                    let name = args.get("transport").and_then(|v| v.as_str()).unwrap_or("");
                    write_json(&mut stream, "200 OK", &ctrl.select_transport(name), None)
                }
            }
            Err(e) => write_json(
                &mut stream,
                "400 Bad Request",
                &JsonValue::object(vec![("error", JsonValue::String(e.to_string()))]),
                None,
            ),
        },
        ("GET", "/api/v1/frame.jpg") if !loopback && ctrl.screen_is_secure() => write_json(
            &mut stream,
            "423 Locked",
            &JsonValue::object(vec![("error", JsonValue::String("secure screen: picture withheld".into()))]),
            None,
        ),
        ("GET", "/api/v1/frame.jpg") => {
            let requested_device = query_param(query, "device_id");
            match ctrl.preview_frame(if_none_match.as_deref(), requested_device.as_deref()) {
                PreviewOutcome::Frame { bytes, meta } => write_preview_frame(&mut stream, &bytes, &meta),
                PreviewOutcome::NotModified(meta) => write_preview_not_modified(&mut stream, &meta),
                PreviewOutcome::DeviceMismatch(active) => write_json(
                    &mut stream,
                    "409 Conflict",
                    &JsonValue::object(vec![
                        ("error", JsonValue::String(format!("device_id is not the active device ({active})"))),
                    ]),
                    None,
                ),
                PreviewOutcome::Unavailable(e) => write_json(
                    &mut stream,
                    "503 Service Unavailable",
                    &JsonValue::object(vec![("error", JsonValue::String(e))]),
                    None,
                ),
            }
        }
        ("GET", "/api/v1/events") => serve_sse_events(&mut stream, &ctrl),
        ("GET", "/api/v1/stream.mjpeg") => serve_mjpeg_stream(&mut stream, &ctrl, loopback),
        ("POST", "/api/v1/observe") => match ctrl.observe() {
            Ok(mut snap) => {
                // A remote caller never receives raw pixels of a screen that has
                // secure fields or redactions; the redacted element list is still returned.
                if !loopback && (!snap.redactions.is_empty() || snap.elements.iter().any(|e| e.is_secure)) {
                    snap.screenshot_b64 = None;
                }
                write_json(&mut stream, "200 OK", &snap.to_json(), None)
            }
            Err(e) => write_json(
                &mut stream,
                "500 Internal Server Error",
                &JsonValue::object(vec![("error", JsonValue::String(e))]),
                None,
            ),
        },
        ("POST", "/api/v1/act") => match json::parse(&body_str) {
            Ok(args) => {
                let ticket = args.get("approval_ticket_id").and_then(|v| v.as_str());
                match parse_action_command(&args) {
                    Ok(cmd) => write_json(&mut stream, "200 OK", &ctrl.act(cmd, ticket), None),
                    Err(e) => write_json(
                        &mut stream,
                        "400 Bad Request",
                        &JsonValue::object(vec![("error", JsonValue::String(e))]),
                        None,
                    ),
                }
            }
            Err(e) => write_json(
                &mut stream,
                "400 Bad Request",
                &JsonValue::object(vec![("error", JsonValue::String(e.to_string()))]),
                None,
            ),
        },
        ("POST", "/api/v1/task") => match json::parse(&body_str) {
            Ok(args) => write_json(&mut stream, "200 OK", &ctrl.run_task(&args), None),
            Err(e) => write_json(
                &mut stream,
                "400 Bad Request",
                &JsonValue::object(vec![("error", JsonValue::String(e.to_string()))]),
                None,
            ),
        },
        ("GET", "/api/v1/approvals") => {
            write_json(&mut stream, "200 OK", &ctrl.list_pending_approvals(), None)
        }
        ("POST", "/api/v1/approvals/decide") => match json::parse(&body_str) {
            Ok(args) => {
                let tid = args.get("ticket_id").and_then(|v| v.as_str()).unwrap_or("");
                let approve = args.get("approve").and_then(|v| v.as_bool()).unwrap_or(false);
                write_json(&mut stream, "200 OK", &ctrl.decide_approval(tid, approve), None)
            }
            Err(e) => write_json(
                &mut stream,
                "400 Bad Request",
                &JsonValue::object(vec![("error", JsonValue::String(e.to_string()))]),
                None,
            ),
        },
        ("GET", "/api/v1/vm") => write_json(&mut stream, "200 OK", &ctrl.vm_status(), None),
        ("POST", "/api/v1/vm/start") => write_json(&mut stream, "200 OK", &ctrl.vm_start(), None),
        ("POST", "/api/v1/vm/stop") => write_json(&mut stream, "200 OK", &ctrl.vm_stop(), None),
        ("POST", "/api/v1/vm/exec") => match json::parse(&body_str) {
            Ok(args) => write_json(&mut stream, "200 OK", &ctrl.vm_exec(&args), None),
            Err(e) => write_json(
                &mut stream,
                "400 Bad Request",
                &JsonValue::object(vec![("error", JsonValue::String(e.to_string()))]),
                None,
            ),
        },
        ("POST", "/api/v1/vm/browser") => match json::parse(&body_str) {
            Ok(args) => {
                let action = args.get("action").and_then(|v| v.as_str()).unwrap_or("read").to_string();
                write_json(&mut stream, "200 OK", &ctrl.vm_browser(&action, &args), None)
            }
            Err(e) => write_json(
                &mut stream,
                "400 Bad Request",
                &JsonValue::object(vec![("error", JsonValue::String(e.to_string()))]),
                None,
            ),
        },
        ("GET", "/api/v1/vm/screen") => {
            let width = query_param(query, "w").and_then(|v| v.parse::<u32>().ok());
            let height = query_param(query, "h").and_then(|v| v.parse::<u32>().ok());
            let format = query_param(query, "format").unwrap_or_else(|| "png".to_string());
            match ctrl.vm_screen_image(width, height, &format) {
                Ok(Some((bytes, content_type))) => {
                    write_image_response(&mut stream, &bytes, content_type, if_none_match.as_deref())
                }
                Ok(None) => write_json(
                    &mut stream,
                    "404 Not Found",
                    &JsonValue::object(vec![("error", JsonValue::String("The Linux VM browser has no screen yet.".into()))]),
                    None,
                ),
                Err(error) => write_json(
                    &mut stream,
                    "400 Bad Request",
                    &JsonValue::object(vec![("error", JsonValue::String(error))]),
                    None,
                ),
            }
        }
        ("POST", "/api/v1/vm/control") => write_json(&mut stream, "200 OK", &ctrl.vm_control_token(), None),
        ("POST", "/api/v1/vm/input") => match json::parse(&body_str) {
            Ok(args) => write_json(&mut stream, "200 OK", &ctrl.vm_control_input(&args), None),
            Err(e) => write_json(
                &mut stream,
                "400 Bad Request",
                &JsonValue::object(vec![("error", JsonValue::String(e.to_string()))]),
                None,
            ),
        },
        ("POST", "/api/v1/vm/task") => match json::parse(&body_str) {
            Ok(args) => write_json(&mut stream, "200 OK", &ctrl.vm_task(&args), None),
            Err(e) => write_json(
                &mut stream,
                "400 Bad Request",
                &JsonValue::object(vec![("error", JsonValue::String(e.to_string()))]),
                None,
            ),
        },
        ("GET", "/api/v1/vezir/envelope") => write_json(
            &mut stream,
            "200 OK",
            &JsonValue::object(vec![
                ("ok", JsonValue::Bool(true)),
                ("endpoint", JsonValue::String("/api/v1/vezir/envelope".into())),
                ("method", JsonValue::String("POST".into())),
                ("web_console", JsonValue::String("http://127.0.0.1:7740/".into())),
                ("mcp_endpoint", JsonValue::String("http://127.0.0.1:7740/mcp".into())),
                ("example_types", JsonValue::Array(vec![
                    JsonValue::String("heartbeat".into()),
                    JsonValue::String("tools_list".into()),
                    JsonValue::String("tool_call".into()),
                ])),
            ]),
            None,
        ),
        ("POST", "/api/v1/vezir/envelope") => match json::parse(&body_str) {
            Ok(env) => write_json(&mut stream, "200 OK", &ctrl.handle_vezir_envelope(&env), None),
            Err(e) => write_json(
                &mut stream,
                "400 Bad Request",
                &JsonValue::object(vec![("error", JsonValue::String(e.to_string()))]),
                None,
            ),
        },
        _ => write_json(
            &mut stream,
            "404 Not Found",
            &JsonValue::object(vec![("error", JsonValue::String("Route not found".into()))]),
            None,
        ),
    }
}

/// Push Server-Sent Events stream for UI clients. Sleeps on a Condvar with zero
/// CPU until VM state, approvals, devices, or screen revision change.
fn serve_sse_events(stream: &mut TcpStream, ctrl: &DaemonController) -> std::io::Result<()> {
    let _ = stream.set_nodelay(true);
    let _ = stream.set_write_timeout(Some(Duration::from_secs(10)));
    let header = "HTTP/1.1 200 OK\r\n\
Content-Type: text/event-stream; charset=utf-8\r\n\
Cache-Control: no-store, no-cache\r\n\
Connection: close\r\n\r\n";
    stream.write_all(header.as_bytes())?;
    let mut last_seq = ctrl.event_bus().current_seq();
    let init = format!("event: ready\ndata: {{\"seq\":{last_seq},\"topic\":\"ready\"}}\n\n");
    stream.write_all(init.as_bytes())?;
    stream.flush()?;

    loop {
        match ctrl.event_bus().wait_next(last_seq, Duration::from_secs(20)) {
            Some((seq, topic)) => {
                last_seq = seq;
                let msg = format!("event: {topic}\ndata: {{\"seq\":{seq},\"topic\":\"{topic}\"}}\n\n");
                if stream.write_all(msg.as_bytes()).is_err() || stream.flush().is_err() {
                    break;
                }
            }
            None => {
                if stream.write_all(b": keepalive\n\n").is_err() || stream.flush().is_err() {
                    break;
                }
            }
        }
    }
    Ok(())
}

fn serve_mjpeg_stream(stream: &mut TcpStream, ctrl: &DaemonController, loopback: bool) -> std::io::Result<()> {
    // A remote viewer never receives pictures of a screen with a secure field.
    if !loopback && ctrl.screen_is_secure() {
        return write_json(
            stream,
            "423 Locked",
            &JsonValue::object(vec![("error", JsonValue::String("secure screen: picture withheld".into()))]),
            None,
        );
    }
    // Verify at least one frame can be captured via the shared single-flight cache
    // before sending 200 OK multipart headers.
    let (first_frame, mut last_etag) = match ctrl.preview_frame(None, None) {
        PreviewOutcome::Frame { bytes, meta } => (bytes, meta.etag),
        PreviewOutcome::NotModified(meta) => match ctrl.capture_frame_jpeg() {
            Ok(bytes) => (bytes, meta.etag),
            Err(e) => {
                return write_json(
                    stream,
                    "503 Service Unavailable",
                    &JsonValue::object(vec![("error", JsonValue::String(e))]),
                    None,
                );
            }
        },
        PreviewOutcome::DeviceMismatch(active) => {
            return write_json(
                stream,
                "409 Conflict",
                &JsonValue::object(vec![("error", JsonValue::String(format!("Active device changed ({active})")))]),
                None,
            );
        }
        PreviewOutcome::Unavailable(e) => {
            return write_json(
                stream,
                "503 Service Unavailable",
                &JsonValue::object(vec![("error", JsonValue::String(e))]),
                None,
            );
        }
    };

    let _ = stream.set_nodelay(true);
    let _ = stream.set_write_timeout(Some(Duration::from_secs(10)));
    let header = "HTTP/1.1 200 OK\r\n\
Content-Type: multipart/x-mixed-replace; boundary=vzrmcpframe\r\n\
Cache-Control: no-store, no-cache, must-revalidate\r\n\
Pragma: no-cache\r\n\
Connection: close\r\n\r\n";
    stream.write_all(header.as_bytes())?;

    let write_frame = |s: &mut TcpStream, jpeg: &[u8]| -> std::io::Result<()> {
        let part_hdr = format!(
            "--vzrmcpframe\r\nContent-Type: image/jpeg\r\nContent-Length: {}\r\n\r\n",
            jpeg.len()
        );
        s.write_all(part_hdr.as_bytes())?;
        s.write_all(jpeg)?;
        s.write_all(b"\r\n")?;
        s.flush()
    };

    write_frame(stream, &first_frame)?;

    let mut consecutive_errors = 0u8;
    let mut unchanged_streak = 0u8;
    loop {
        let base_pace_ms = match ctrl.active_kind() {
            ActiveTransportKind::ContinuityMirror => 110,
            ActiveTransportKind::SimCtl => 140,
            ActiveTransportKind::CoreDevice => 180,
            ActiveTransportKind::VirtualDemo => break,
        };
        // Adaptive backoff when screen pixels aren't changing: saves substantial CPU/battery.
        let pace_ms = if unchanged_streak >= 6 {
            (base_pace_ms * 3).min(500)
        } else if unchanged_streak >= 2 {
            (base_pace_ms * 2).min(350)
        } else {
            base_pace_ms
        };
        thread::sleep(Duration::from_millis(pace_ms));
        if !loopback && ctrl.screen_is_secure() {
            break;
        }

        match ctrl.preview_frame(Some(&last_etag), None) {
            PreviewOutcome::Frame { bytes, meta } => {
                consecutive_errors = 0;
                unchanged_streak = 0;
                last_etag = meta.etag;
                if write_frame(stream, &bytes).is_err() {
                    break;
                }
            }
            PreviewOutcome::NotModified(_) => {
                consecutive_errors = 0;
                unchanged_streak = unchanged_streak.saturating_add(1);
            }
            PreviewOutcome::DeviceMismatch(_) => break,
            PreviewOutcome::Unavailable(_) => {
                consecutive_errors += 1;
                if consecutive_errors >= 5 {
                    break;
                }
                thread::sleep(Duration::from_millis(500));
            }
        }
    }
    Ok(())
}

fn http_etag(body: &[u8]) -> String {
    let mut hash: u64 = 0xcbf29ce484222325;
    for byte in body {
        hash ^= *byte as u64;
        hash = hash.wrapping_mul(0x100000001b3);
    }
    format!("\"{hash:016x}\"")
}

fn etag_matches(header: &str, etag: &str) -> bool {
    let target = etag.trim().trim_matches('"');
    header.split(',').any(|part| part.trim().trim_matches('"') == target)
}

fn write_image_response(
    stream: &mut TcpStream,
    body: &[u8],
    content_type: &str,
    if_none_match: Option<&str>,
) -> std::io::Result<()> {
    let etag = http_etag(body);
    if let Some(header) = if_none_match {
        if etag_matches(header, &etag) {
            let head = format!(
                "HTTP/1.1 304 Not Modified\r\nETag: {etag}\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n"
            );
            stream.write_all(head.as_bytes())?;
            return stream.flush();
        }
    }
    let head = format!(
        "HTTP/1.1 200 OK\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nETag: {etag}\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n",
        body.len()
    );
    stream.write_all(head.as_bytes())?;
    stream.write_all(body)?;
    stream.flush()
}

fn percent_decode(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut index = 0;
    while index < bytes.len() {
        match bytes[index] {
            b'%' if index + 2 < bytes.len() => {
                if let (Some(hi), Some(lo)) = (hex_val(bytes[index + 1]), hex_val(bytes[index + 2])) {
                    out.push((hi << 4) | lo);
                    index += 3;
                    continue;
                }
                out.push(bytes[index]);
                index += 1;
            }
            b'+' => {
                out.push(b' ');
                index += 1;
            }
            byte => {
                out.push(byte);
                index += 1;
            }
        }
    }
    String::from_utf8_lossy(&out).to_string()
}

fn hex_val(byte: u8) -> Option<u8> {
    match byte {
        b'0'..=b'9' => Some(byte - b'0'),
        b'a'..=b'f' => Some(byte - b'a' + 10),
        b'A'..=b'F' => Some(byte - b'A' + 10),
        _ => None,
    }
}

fn query_param(query: &str, key: &str) -> Option<String> {
    for pair in query.split('&') {
        let (name, value) = pair.split_once('=').unwrap_or((pair, ""));
        if name == key {
            return Some(percent_decode(value));
        }
    }
    None
}

fn header_safe(value: &str) -> String {
    let mut out = String::with_capacity(value.len());
    for byte in value.bytes() {
        match byte {
            b'\r' | b'\n' => {}
            0x20..=0x7e if byte != b'%' => out.push(byte as char),
            _ => out.push_str(&format!("%{:02X}", byte)),
        }
    }
    out
}

fn preview_header_block(meta: &PreviewMeta) -> String {
    let mut headers = format!(
        "ETag: {}\r\nX-Vzrmcp-Device: {}\r\nX-Vzrmcp-Device-Id: {}\r\nX-Vzrmcp-Frame: {}\r\n",
        meta.etag,
        header_safe(&meta.device_name),
        header_safe(&meta.device_id),
        meta.frame_seq
    );
    if let Some(overlay) = &meta.overlay {
        headers.push_str(&format!("X-Vzrmcp-Overlay: {}\r\n", header_safe(overlay)));
    }
    if !meta.redactions.is_empty() {
        headers.push_str(&format!("X-Vzrmcp-Redactions: {}\r\n", header_safe(&meta.redactions)));
    }
    headers
}

fn write_preview_frame(stream: &mut TcpStream, body: &[u8], meta: &PreviewMeta) -> std::io::Result<()> {
    let header = format!(
        "HTTP/1.1 200 OK\r\nContent-Type: image/jpeg\r\nCache-Control: no-store\r\n{}Content-Length: {}\r\nConnection: close\r\n\r\n",
        preview_header_block(meta),
        body.len()
    );
    stream.write_all(header.as_bytes())?;
    stream.write_all(body)?;
    stream.flush()
}

fn write_preview_not_modified(stream: &mut TcpStream, meta: &PreviewMeta) -> std::io::Result<()> {
    let header = format!(
        "HTTP/1.1 304 Not Modified\r\nCache-Control: no-store\r\n{}Connection: close\r\n\r\n",
        preview_header_block(meta)
    );
    stream.write_all(header.as_bytes())?;
    stream.flush()
}

fn write_json(
    stream: &mut TcpStream,
    status: &str,
    value: &JsonValue,
    mcp_session_id: Option<&str>,
) -> std::io::Result<()> {
    let body = value.to_json_string();
    write_response(
        stream,
        status,
        "application/json; charset=utf-8",
        body.as_bytes(),
        mcp_session_id,
    )
}

fn write_cors_preflight(stream: &mut TcpStream) -> std::io::Result<()> {
    let header = "HTTP/1.1 204 No Content\r\n\
Access-Control-Allow-Origin: *\r\n\
Access-Control-Allow-Methods: GET, POST, DELETE, OPTIONS\r\n\
Access-Control-Allow-Headers: Authorization, Content-Type, Accept, Mcp-Session-Id, Mcp-Protocol-Version, Last-Event-ID\r\n\
Access-Control-Expose-Headers: Mcp-Session-Id, Mcp-Protocol-Version, ETag\r\n\
Access-Control-Max-Age: 600\r\n\
Content-Length: 0\r\n\
Connection: close\r\n\r\n";
    stream.write_all(header.as_bytes())?;
    stream.flush()
}

fn write_response(
    stream: &mut TcpStream,
    status: &str,
    content_type: &str,
    body: &[u8],
    mcp_session_id: Option<&str>,
) -> std::io::Result<()> {
    let session_hdr = match mcp_session_id {
        Some(sid) => format!("Mcp-Session-Id: {sid}\r\n"),
        None => String::new(),
    };
    let header = format!(
        "HTTP/1.1 {status}\r\nContent-Type: {content_type}\r\nCache-Control: no-store\r\nAccess-Control-Allow-Origin: *\r\nAccess-Control-Expose-Headers: Mcp-Session-Id, Mcp-Protocol-Version, ETag\r\n{session_hdr}Content-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    stream.write_all(header.as_bytes())?;
    stream.write_all(body)?;
    stream.flush()
}
