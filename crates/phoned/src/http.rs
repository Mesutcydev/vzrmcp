//! Zero-dependency multi-threaded HTTP/1.1 server for:
//! - Streamable HTTP MCP (`POST /mcp`, protocol 2025-06-18, compatible with Vezir Settings > Connections)
//! - REST API & Vezir Bridge envelopes (`/api/v1/*`)
//! - Embedded PhoneLoom Live Web Console (`/`)

use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::Arc;
use std::thread;

use phonecore::json::{self, JsonValue};

use crate::mcp::{handle_mcp_jsonrpc, parse_action_command, ActiveTransportKind, DaemonController};

const WEB_CONSOLE_HTML: &str = include_str!("../../../apps/web-console/index.html");

pub fn serve_http(
    host: &str,
    port: u16,
    auth_token: Option<String>,
    controller: Arc<DaemonController>,
) -> std::io::Result<()> {
    let addr = format!("{host}:{port}");
    let listener = TcpListener::bind(&addr)?;
    let token = Arc::new(auth_token);
    eprintln!("PhoneLoom daemon listening on http://{addr}");
    eprintln!("  Web Console  : http://{addr}/");
    eprintln!("  Streamable MCP: http://{addr}/mcp");
    eprintln!("  Vezir Bridge : POST http://{addr}/api/v1/vezir/envelope");
    if token.is_some() {
        eprintln!("  Bearer Auth  : enabled for /mcp");
    }

    for stream in listener.incoming() {
        let Ok(stream) = stream else { continue };
        let ctrl = Arc::clone(&controller);
        let tok = Arc::clone(&token);
        thread::spawn(move || {
            let _ = handle_connection(stream, ctrl, tok);
        });
    }
    Ok(())
}

fn handle_connection(
    mut stream: TcpStream,
    ctrl: Arc<DaemonController>,
    auth_token: Arc<Option<String>>,
) -> std::io::Result<()> {
    let mut reader = BufReader::new(stream.try_clone()?);
    let mut request_line = String::new();
    if reader.read_line(&mut request_line)? == 0 {
        return Ok(());
    }
    let parts: Vec<&str> = request_line.split_whitespace().collect();
    if parts.len() < 2 {
        return Ok(());
    }
    let method = parts[0];
    let path = parts[1].split('?').next().unwrap_or(parts[1]);

    let mut content_length = 0usize;
    let mut auth_header: Option<String> = None;
    loop {
        let mut line = String::new();
        reader.read_line(&mut line)?;
        if line == "\r\n" || line == "\n" || line.is_empty() {
            break;
        }
        if let Some((k, v)) = line.split_once(':') {
            let key = k.trim();
            if key.eq_ignore_ascii_case("content-length") {
                content_length = v.trim().parse::<usize>().unwrap_or(0).min(2 * 1024 * 1024);
            } else if key.eq_ignore_ascii_case("authorization") {
                auth_header = Some(v.trim().to_string());
            }
        }
    }

    let mut body = vec![0u8; content_length];
    if content_length > 0 {
        reader.read_exact(&mut body)?;
    }
    let body_str = String::from_utf8_lossy(&body);

    // Optional Bearer token check for /mcp (and /api/v1/vezir/envelope) when configured.
    if matches!(path, "/mcp" | "/api/v1/vezir/envelope") {
        if let Some(expected) = auth_token.as_ref() {
            let expected_hdr = format!("Bearer {expected}");
            if auth_header.as_deref() != Some(expected_hdr.as_str()) {
                return write_json(
                    &mut stream,
                    "401 Unauthorized",
                    &JsonValue::object(vec![("error", JsonValue::String("Bearer token required".into()))]),
                    None,
                );
            }
        }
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
                ("protocol", JsonValue::String("MCP Streamable HTTP (2025-06-18)".into())),
                ("usage", JsonValue::String("Send POST JSON-RPC 2.0 requests here, or add this URL in Vezir > Settings > Connections.".into())),
            ]),
            Some("phoneloom-session-1"),
        ),
        ("POST", "/mcp") => match json::parse(&body_str) {
            Ok(msg) => match handle_mcp_jsonrpc(&ctrl, &msg) {
                Some(resp) => write_json(&mut stream, "200 OK", &resp, Some("phoneloom-session-1")),
                None => write_response(&mut stream, "202 Accepted", "application/json", b"", Some("phoneloom-session-1")),
            },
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
                ("service", JsonValue::String("phoneloom-phoned".into())),
                ("device", ctrl.descriptor().to_json()),
            ]);
            write_json(&mut stream, "200 OK", &payload, None)
        }
        ("GET", "/api/v1/devices") => write_json(&mut stream, "200 OK", &ctrl.devices_json(), None),
        ("POST", "/api/v1/transport/select") => match json::parse(&body_str) {
            Ok(args) => {
                let name = args.get("transport").and_then(|v| v.as_str()).unwrap_or("");
                write_json(&mut stream, "200 OK", &ctrl.select_transport(name), None)
            }
            Err(e) => write_json(
                &mut stream,
                "400 Bad Request",
                &JsonValue::object(vec![("error", JsonValue::String(e.to_string()))]),
                None,
            ),
        },
        ("GET", "/api/v1/frame.jpg") => match ctrl.capture_frame_jpeg() {
            Ok(bytes) => write_response(
                &mut stream,
                "200 OK",
                "image/jpeg",
                &bytes,
                None,
            ),
            Err(e) => write_json(
                &mut stream,
                "503 Service Unavailable",
                &JsonValue::object(vec![("error", JsonValue::String(e))]),
                None,
            ),
        },
        ("GET", "/api/v1/stream.mjpeg") => serve_mjpeg_stream(&mut stream, &ctrl),
        ("POST", "/api/v1/observe") => match ctrl.observe() {
            Ok(snap) => write_json(&mut stream, "200 OK", &snap.to_json(), None),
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

fn serve_mjpeg_stream(stream: &mut TcpStream, ctrl: &DaemonController) -> std::io::Result<()> {
    // Verify at least one frame can be captured before sending 200 OK multipart headers.
    let first_frame = match ctrl.capture_frame_jpeg() {
        Ok(bytes) => bytes,
        Err(e) => {
            return write_json(
                stream,
                "503 Service Unavailable",
                &JsonValue::object(vec![("error", JsonValue::String(e))]),
                None,
            );
        }
    };

    let _ = stream.set_nodelay(true);
    let header = "HTTP/1.1 200 OK\r\n\
Content-Type: multipart/x-mixed-replace; boundary=phoneloomframe\r\n\
Cache-Control: no-store, no-cache, must-revalidate\r\n\
Pragma: no-cache\r\n\
Connection: close\r\n\r\n";
    stream.write_all(header.as_bytes())?;

    let write_frame = |s: &mut TcpStream, jpeg: &[u8]| -> std::io::Result<()> {
        let part_hdr = format!(
            "--phoneloomframe\r\nContent-Type: image/jpeg\r\nContent-Length: {}\r\n\r\n",
            jpeg.len()
        );
        s.write_all(part_hdr.as_bytes())?;
        s.write_all(jpeg)?;
        s.write_all(b"\r\n")?;
        s.flush()
    };

    write_frame(stream, &first_frame)?;

    let mut consecutive_errors = 0u8;
    loop {
        let pace_ms = match ctrl.active_kind() {
            ActiveTransportKind::ContinuityMirror => 50,
            ActiveTransportKind::SimCtl => 70,
            ActiveTransportKind::CoreDevice => 80,
            ActiveTransportKind::VirtualDemo => break,
        };
        thread::sleep(std::time::Duration::from_millis(pace_ms));

        match ctrl.capture_frame_jpeg() {
            Ok(jpeg) => {
                consecutive_errors = 0;
                if write_frame(stream, &jpeg).is_err() {
                    break;
                }
            }
            Err(_) => {
                consecutive_errors += 1;
                if consecutive_errors >= 5 {
                    break;
                }
                thread::sleep(std::time::Duration::from_millis(500));
            }
        }
    }
    Ok(())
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
        "HTTP/1.1 {status}\r\nContent-Type: {content_type}\r\nCache-Control: no-store\r\n{session_hdr}Content-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    stream.write_all(header.as_bytes())?;
    stream.write_all(body)?;
    stream.flush()
}
