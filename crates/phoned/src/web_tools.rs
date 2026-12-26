//! Web Research Tool Pack (`web_search`, `web_fetch`).
//!
//! Pure Rust std + `/usr/bin/curl` with strict SSRF protection (public-IP-only DNS
//! pinning on every hop, max 3 redirects) and clean HTML-to-Markdown extraction sized
//! for on-device iOS models.

use std::fs;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, ToSocketAddrs};
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};

use phonecore::json::JsonValue;

static HEADER_TMP_SEQ: AtomicU64 = AtomicU64::new(1);
const MAX_FETCH_BYTES: &str = "2097152"; // 2 MiB
const MAX_REDIRECTS: usize = 3;

struct TempFileGuard(PathBuf);
impl Drop for TempFileGuard {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedUrl {
    pub scheme: String,
    pub host: String,
    pub port: u16,
    pub path_and_query: String,
    pub canonical: String,
}

pub fn parse_http_url(raw: &str) -> Result<ParsedUrl, String> {
    let trimmed = raw.trim();
    let (scheme, rest) = if let Some(r) = trimmed.strip_prefix("https://") {
        ("https".to_string(), r)
    } else if let Some(r) = trimmed.strip_prefix("http://") {
        ("http".to_string(), r)
    } else if let Some((s, _)) = trimmed.split_once("://") {
        return Err(format!("Unsupported URL scheme '{s}'. Only http and https are allowed."));
    } else {
        ("https".to_string(), trimmed)
    };

    if rest.is_empty() {
        return Err("URL host is empty.".into());
    }
    let without_frag = rest.split('#').next().unwrap_or(rest);
    let (authority, path_and_query) = match without_frag.find(['/', '?']) {
        Some(idx) => {
            let (a, pq) = without_frag.split_at(idx);
            if pq.starts_with('?') {
                (a, format!("/{pq}"))
            } else {
                (a, pq.to_string())
            }
        }
        None => (without_frag, "/".to_string()),
    };

    // Disallow embedded userinfo to avoid SSRF authority confusion.
    if authority.contains('@') {
        return Err("URLs with embedded credentials are not allowed.".into());
    }
    let default_port = if scheme == "https" { 443 } else { 80 };
    let (host, port) = if authority.starts_with('[') {
        let end = authority
            .find(']')
            .ok_or_else(|| "Malformed IPv6 host in URL.".to_string())?;
        let ipv6 = &authority[1..end];
        let after = &authority[end + 1..];
        let port = if after.is_empty() {
            default_port
        } else if let Some(p) = after.strip_prefix(':') {
            p.parse::<u16>().map_err(|_| "Invalid port in URL.".to_string())?
        } else {
            return Err("Malformed IPv6 authority in URL.".into());
        };
        (ipv6.to_ascii_lowercase(), port)
    } else if let Some((h, p)) = authority.rsplit_once(':') {
        let port = p.parse::<u16>().map_err(|_| "Invalid port in URL.".to_string())?;
        (h.to_ascii_lowercase(), port)
    } else {
        (authority.to_ascii_lowercase(), default_port)
    };

    if host.is_empty() || host.chars().any(|c| c.is_whitespace() || c.is_control()) {
        return Err("Invalid host in URL.".into());
    }

    let formatted_host = if host.contains(':') {
        format!("[{host}]")
    } else {
        host.clone()
    };
    let canonical = if port == default_port {
        format!("{scheme}://{formatted_host}{path_and_query}")
    } else {
        format!("{scheme}://{formatted_host}:{port}{path_and_query}")
    };

    Ok(ParsedUrl {
        scheme,
        host,
        port,
        path_and_query,
        canonical,
    })
}

pub fn is_blocked_hostname(host: &str) -> bool {
    let h = host.trim_end_matches('.').to_ascii_lowercase();
    h == "localhost"
        || h.ends_with(".localhost")
        || h.ends_with(".local")
        || h.ends_with(".internal")
        || h.ends_with(".home.arpa")
        || h == "metadata.google.internal"
}

pub fn is_public_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => is_public_ipv4(v4),
        IpAddr::V6(v6) => is_public_ipv6(v6),
    }
}

fn is_public_ipv4(ip: Ipv4Addr) -> bool {
    let [a, b, _, _] = ip.octets();
    if ip.is_loopback()
        || ip.is_private()
        || ip.is_link_local()
        || ip.is_unspecified()
        || ip.is_multicast()
        || ip.is_broadcast()
        || a == 0
        || (a == 100 && (64..=127).contains(&b)) // CGNAT 100.64.0.0/10
        || (a == 192 && b == 0) // IETF protocol / TEST-NET-1
        || (a == 198 && (18..=19).contains(&b)) // benchmarking
    {
        return false;
    }
    true
}

fn is_public_ipv6(ip: Ipv6Addr) -> bool {
    if let Some(mapped) = ip.to_ipv4_mapped() {
        return is_public_ipv4(mapped);
    }
    let segs = ip.segments();
    if ip.is_loopback() || ip.is_unspecified() || ip.is_multicast() {
        return false;
    }
    if (segs[0] & 0xfe00) == 0xfc00 {
        return false; // ULA fc00::/7
    }
    if (segs[0] & 0xffc0) == 0xfe80 {
        return false; // link-local fe80::/10
    }
    if segs[0] == 0x2001 && segs[1] == 0x0db8 {
        return false; // documentation
    }
    true
}

pub fn validate_and_resolve_public_url(raw_url: &str) -> Result<(ParsedUrl, IpAddr), String> {
    let parsed = parse_http_url(raw_url)?;
    if is_blocked_hostname(&parsed.host) {
        return Err(format!("Blocked private or local host '{}'.", parsed.host));
    }

    if let Ok(ip) = parsed.host.parse::<IpAddr>() {
        if !is_public_ip(ip) {
            return Err(format!("Blocked non-public IP address '{ip}'."));
        }
        return Ok((parsed, ip));
    }

    let addrs = (parsed.host.as_str(), parsed.port)
        .to_socket_addrs()
        .map_err(|e| format!("DNS lookup failed for '{}': {e}", parsed.host))?;

    let mut chosen: Option<IpAddr> = None;
    for addr in addrs {
        let ip = addr.ip();
        if !is_public_ip(ip) {
            return Err(format!(
                "Host '{}' resolved to non-public IP '{ip}' and was blocked.",
                parsed.host
            ));
        }
        if chosen.is_none() || (chosen.is_some_and(|c| c.is_ipv6()) && ip.is_ipv4()) {
            chosen = Some(ip);
        }
    }

    let pinned = chosen.ok_or_else(|| format!("No DNS addresses found for '{}'.", parsed.host))?;
    Ok((parsed, pinned))
}

fn resolve_redirect_url(base: &ParsedUrl, location: &str) -> String {
    let loc = location.trim();
    if loc.starts_with("http://") || loc.starts_with("https://") || loc.contains("://") {
        loc.to_string()
    } else if loc.starts_with("//") {
        format!("{}:{loc}", base.scheme)
    } else {
        let default_port = if base.scheme == "https" { 443 } else { 80 };
        let host = if base.host.contains(':') {
            format!("[{}]", base.host)
        } else {
            base.host.clone()
        };
        let origin = if base.port == default_port {
            format!("{}://{host}", base.scheme)
        } else {
            format!("{}://{host}:{}", base.scheme, base.port)
        };
        if loc.starts_with('/') {
            format!("{origin}{loc}")
        } else {
            let base_dir = match base.path_and_query.split('?').next().unwrap_or("/").rsplit_once('/') {
                Some((dir, _)) => format!("{dir}/"),
                None => "/".to_string(),
            };
            format!("{origin}{base_dir}{loc}")
        }
    }
}

struct CurlResponse {
    final_url: String,
    status: u16,
    content_type: String,
    body: String,
}

fn parse_headers(raw: &str) -> (u16, String, Option<String>) {
    let mut status = 0u16;
    let mut content_type = String::new();
    let mut location = None;

    for line in raw.lines() {
        let trimmed = line.trim_end_matches('\r');
        if trimmed.starts_with("HTTP/") {
            status = trimmed
                .split_whitespace()
                .nth(1)
                .and_then(|s| s.parse::<u16>().ok())
                .unwrap_or(0);
            content_type.clear();
            location = None;
            continue;
        }
        if let Some((k, v)) = trimmed.split_once(':') {
            let key = k.trim();
            if key.eq_ignore_ascii_case("content-type") {
                content_type = v.trim().to_string();
            } else if key.eq_ignore_ascii_case("location") {
                location = Some(v.trim().to_string());
            }
        }
    }
    (status, content_type, location)
}

fn fetch_url_following_public_redirects(
    initial_url: &str,
    timeout_s: u64,
    accept: &str,
) -> Result<CurlResponse, String> {
    let mut current_url = initial_url.to_string();
    let seq = HEADER_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let hdr_path = std::env::temp_dir().join(format!("vzrmcp_hdr_{}_{seq}.txt", std::process::id()));
    let _guard = TempFileGuard(hdr_path.clone());

    for hop in 0..=MAX_REDIRECTS {
        let (parsed, pinned_ip) = validate_and_resolve_public_url(&current_url)?;
        let _ = fs::remove_file(&hdr_path);

        let resolve_host = if parsed.host.contains(':') {
            format!("[{}]", parsed.host)
        } else {
            parsed.host.clone()
        };
        let resolve_arg = format!("{resolve_host}:{}:{pinned_ip}", parsed.port);

        let mut cmd = Command::new("/usr/bin/curl");
        cmd.arg("--silent")
            .arg("--show-error")
            .arg("--compressed")
            .arg("--max-redirs")
            .arg("0")
            .arg("--max-filesize")
            .arg(MAX_FETCH_BYTES)
            .arg("--connect-timeout")
            .arg("8")
            .arg("--max-time")
            .arg(timeout_s.to_string())
            .arg("--user-agent")
            .arg("vzrmcp/1.0 (+local-mcp-hub)")
            .arg("--header")
            .arg(format!("Accept: {accept}"))
            .arg("--dump-header")
            .arg(&hdr_path)
            .arg("--resolve")
            .arg(resolve_arg)
            .arg(&parsed.canonical)
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());

        let output = cmd
            .output()
            .map_err(|e| format!("Failed to invoke /usr/bin/curl: {e}"))?;

        if !output.status.success() {
            let err = String::from_utf8_lossy(&output.stderr).trim().to_string();
            return Err(if err.is_empty() {
                format!("HTTP fetch failed (curl exit {}).", output.status.code().unwrap_or(-1))
            } else {
                format!("HTTP fetch failed: {err}")
            });
        }

        let raw_headers = fs::read_to_string(&hdr_path).unwrap_or_default();
        let (status, content_type, location) = parse_headers(&raw_headers);

        if (300..400).contains(&status) {
            if let Some(loc) = location {
                if hop == MAX_REDIRECTS {
                    return Err("Too many redirects (max 3).".into());
                }
                current_url = resolve_redirect_url(&parsed, &loc);
                continue;
            }
        }

        let body = String::from_utf8_lossy(&output.stdout).into_owned();
        return Ok(CurlResponse {
            final_url: parsed.canonical,
            status,
            content_type,
            body,
        });
    }

    Err("Too many redirects (max 3).".into())
}

pub fn web_fetch(args: &JsonValue) -> JsonValue {
    let url = args.get("url").and_then(|v| v.as_str()).unwrap_or("").trim();
    if url.is_empty() {
        return JsonValue::object(vec![("error", JsonValue::String("Missing required argument 'url'.".into()))]);
    }
    let max_chars = args
        .get("max_chars")
        .and_then(|v| v.as_u64())
        .unwrap_or(8000)
        .clamp(200, 24000) as usize;
    let timeout_s = args
        .get("timeout_s")
        .and_then(|v| v.as_u64())
        .unwrap_or(15)
        .clamp(3, 25);
    let include_links = args
        .get("include_links")
        .and_then(|v| v.as_bool())
        .unwrap_or(true);

    let resp = match fetch_url_following_public_redirects(
        url,
        timeout_s,
        "text/html,application/xhtml+xml,text/plain,application/json;q=0.9,*/*;q=0.5",
    ) {
        Ok(r) => r,
        Err(e) => return JsonValue::object(vec![("error", JsonValue::String(e))]),
    };

    let ct_lower = resp.content_type.to_ascii_lowercase();
    let is_html = ct_lower.contains("html")
        || (!ct_lower.contains("json") && !ct_lower.contains("text/plain") && resp.body.contains("<html"));

    let (title, raw_content) = if is_html {
        html_to_markdown_with_options(&resp.body, include_links)
    } else {
        (String::new(), resp.body)
    };

    let (content, truncated) = truncate_chars(&raw_content, max_chars);
    JsonValue::object(vec![
        ("ok", JsonValue::Bool(true)),
        ("url", JsonValue::String(url.into())),
        ("final_url", JsonValue::String(resp.final_url)),
        ("status", JsonValue::Number(resp.status as f64)),
        ("title", JsonValue::String(title)),
        ("content_type", JsonValue::String(resp.content_type)),
        ("content", JsonValue::String(content)),
        ("truncated", JsonValue::Bool(truncated)),
    ])
}

pub fn web_search(args: &JsonValue) -> JsonValue {
    let query = args.get("query").and_then(|v| v.as_str()).unwrap_or("").trim();
    if query.is_empty() {
        return JsonValue::object(vec![("error", JsonValue::String("Missing required argument 'query'.".into()))]);
    }
    let max_results = args
        .get("max_results")
        .and_then(|v| v.as_u64())
        .unwrap_or(5)
        .clamp(1, 10) as usize;

    let search_url = format!(
        "https://html.duckduckgo.com/html/?q={}",
        percent_encode_query(query)
    );
    let resp = match fetch_url_following_public_redirects(&search_url, 12, "text/html") {
        Ok(r) => r,
        Err(e) => return JsonValue::object(vec![("error", JsonValue::String(e))]),
    };

    let results = parse_duckduckgo_html(&resp.body, max_results);
    let count = results.len();
    let json_results: Vec<JsonValue> = results
        .into_iter()
        .map(|(title, url, snippet)| {
            JsonValue::object(vec![
                ("title", JsonValue::String(title)),
                ("url", JsonValue::String(url)),
                ("snippet", JsonValue::String(snippet)),
            ])
        })
        .collect();

    JsonValue::object(vec![
        ("ok", JsonValue::Bool(true)),
        ("query", JsonValue::String(query.into())),
        ("count", JsonValue::Number(count as f64)),
        ("results", JsonValue::Array(json_results)),
    ])
}

pub fn percent_encode_query(input: &str) -> String {
    let mut out = String::with_capacity(input.len() * 2);
    for b in input.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                out.push(b as char);
            }
            b' ' => out.push('+'),
            _ => out.push_str(&format!("%{b:02X}")),
        }
    }
    out
}

fn percent_decode(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        match bytes[i] {
            b'%' if i + 2 < bytes.len() => {
                let hex = |c: u8| match c {
                    b'0'..=b'9' => Some(c - b'0'),
                    b'a'..=b'f' => Some(c - b'a' + 10),
                    b'A'..=b'F' => Some(c - b'A' + 10),
                    _ => None,
                };
                if let (Some(hi), Some(lo)) = (hex(bytes[i + 1]), hex(bytes[i + 2])) {
                    out.push((hi << 4) | lo);
                    i += 3;
                    continue;
                }
                out.push(bytes[i]);
                i += 1;
            }
            b'+' => {
                out.push(b' ');
                i += 1;
            }
            b => {
                out.push(b);
                i += 1;
            }
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn truncate_chars(text: &str, max_chars: usize) -> (String, bool) {
    let mut count = 0usize;
    for (idx, _) in text.char_indices() {
        if count == max_chars {
            return (text[..idx].to_string(), true);
        }
        count += 1;
    }
    (text.to_string(), false)
}

pub fn decode_html_entities(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let mut rest = input;
    while let Some(amp) = rest.find('&') {
        out.push_str(&rest[..amp]);
        let after = &rest[amp + 1..];
        if let Some(semi) = after.find(';') {
            if semi <= 12 {
                let ent = &after[..semi];
                let decoded = match ent {
                    "amp" => Some("&".to_string()),
                    "lt" => Some("<".to_string()),
                    "gt" => Some(">".to_string()),
                    "quot" => Some("\"".to_string()),
                    "apos" | "#39" | "#x27" => Some("'".to_string()),
                    "nbsp" => Some(" ".to_string()),
                    "ndash" => Some("–".to_string()),
                    "mdash" => Some("—".to_string()),
                    "hellip" => Some("…".to_string()),
                    _ if ent.starts_with("#x") || ent.starts_with("#X") => {
                        u32::from_str_radix(&ent[2..], 16)
                            .ok()
                            .and_then(char::from_u32)
                            .map(|c| c.to_string())
                    }
                    _ if ent.starts_with('#') => ent[1..]
                        .parse::<u32>()
                        .ok()
                        .and_then(char::from_u32)
                        .map(|c| c.to_string()),
                    _ => None,
                };
                if let Some(rep) = decoded {
                    out.push_str(&rep);
                    rest = &after[semi + 1..];
                    continue;
                }
            }
        }
        out.push('&');
        rest = after;
    }
    out.push_str(rest);
    out
}

fn strip_comments_and_blocks(html: &str) -> String {
    // Strip HTML comments first
    let mut no_comments = String::with_capacity(html.len());
    let mut rest = html;
    while let Some(start) = rest.find("<!--") {
        no_comments.push_str(&rest[..start]);
        let after = &rest[start + 4..];
        if let Some(end) = after.find("-->") {
            rest = &after[end + 3..];
        } else {
            rest = "";
            break;
        }
    }
    no_comments.push_str(rest);

    let mut out = String::with_capacity(no_comments.len());
    let lower = no_comments.to_ascii_lowercase();
    let bytes = no_comments.as_bytes();
    let mut pos = 0usize;
    let skip_tags = ["script", "style", "noscript", "svg", "nav", "footer", "head"];

    while pos < bytes.len() {
        let Some(rel_lt) = lower[pos..].find('<') else {
            out.push_str(&no_comments[pos..]);
            break;
        };
        let lt = pos + rel_lt;
        out.push_str(&no_comments[pos..lt]);

        let tag_slice = &lower[lt + 1..];
        let mut skipped = false;
        for tag in skip_tags {
            if tag_slice.starts_with(tag) {
                let next_ch = tag_slice.as_bytes().get(tag.len()).copied();
                if matches!(next_ch, Some(b' ' | b'>' | b'/' | b'\n' | b'\r' | b'\t')) {
                    let close_pat = format!("</{tag}");
                    if let Some(rel_end) = lower[lt..].find(&close_pat) {
                        let close_start = lt + rel_end;
                        if let Some(rel_gt) = lower[close_start..].find('>') {
                            pos = close_start + rel_gt + 1;
                            skipped = true;
                            break;
                        }
                    }
                    // Unclosed skip tag: jump past opening tag end.
                    if let Some(rel_gt) = lower[lt..].find('>') {
                        pos = lt + rel_gt + 1;
                        skipped = true;
                        break;
                    }
                }
            }
        }
        if skipped {
            continue;
        }
        let Some(rel_gt) = no_comments[lt..].find('>') else {
            out.push_str(&no_comments[lt..]);
            break;
        };
        out.push_str(&no_comments[lt..=lt + rel_gt]);
        pos = lt + rel_gt + 1;
    }
    out
}

fn extract_title(html: &str) -> String {
    let lower = html.to_ascii_lowercase();
    let Some(start) = lower.find("<title") else {
        return String::new();
    };
    let Some(rel_gt) = lower[start..].find('>') else {
        return String::new();
    };
    let content_start = start + rel_gt + 1;
    let Some(rel_end) = lower[content_start..].find("</title") else {
        return String::new();
    };
    let raw = &html[content_start..content_start + rel_end];
    collapse_ws(&decode_html_entities(&strip_all_tags(raw)))
}

fn strip_all_tags(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut in_tag = false;
    for ch in s.chars() {
        match ch {
            '<' => in_tag = true,
            '>' => in_tag = false,
            _ if !in_tag => out.push(ch),
            _ => {}
        }
    }
    out
}

fn collapse_ws(s: &str) -> String {
    s.split_whitespace().collect::<Vec<_>>().join(" ")
}

#[cfg(test)]
pub fn html_to_markdown(html: &str) -> (String, String) {
    html_to_markdown_with_options(html, true)
}

pub fn html_to_markdown_with_options(html: &str, include_links: bool) -> (String, String) {
    let title = extract_title(html);
    let cleaned = strip_comments_and_blocks(html);
    let mut md = String::with_capacity(cleaned.len() / 2);
    let mut rest = cleaned.as_str();
    let mut active_link: Option<(String, String)> = None;

    let push_text = |text: &str, md: &mut String, active_link: &mut Option<(String, String)>| {
        if let Some((_, ref mut label)) = active_link {
            label.push_str(text);
        } else {
            md.push_str(text);
        }
    };

    while let Some(lt) = rest.find('<') {
        push_text(&rest[..lt], &mut md, &mut active_link);
        let after_lt = &rest[lt + 1..];
        let Some(gt) = after_lt.find('>') else {
            break;
        };
        let tag_raw = after_lt[..gt].trim();
        let tag_lower = tag_raw.to_ascii_lowercase();
        let tag_name = tag_lower
            .trim_start_matches('/')
            .split(|c: char| c.is_whitespace() || c == '/')
            .next()
            .unwrap_or("");
        let is_closing = tag_lower.starts_with('/');

        match tag_name {
            "a" if include_links && !is_closing => {
                if let Some((href, label)) = active_link.take() {
                    let clean_label = collapse_ws(&decode_html_entities(&label));
                    if !clean_label.is_empty() && clean_label != href {
                        md.push_str(&format!("[{clean_label}]({href})"));
                    } else if !clean_label.is_empty() {
                        md.push_str(&clean_label);
                    }
                }
                if let Some(raw_href) = extract_attr(tag_raw, "href") {
                    let decoded_href = decode_html_entities(raw_href.trim());
                    let lower_href = decoded_href.to_ascii_lowercase();
                    if lower_href.starts_with("http://") || lower_href.starts_with("https://") {
                        active_link = Some((decoded_href, String::new()));
                    }
                }
            }
            "a" if include_links && is_closing => {
                if let Some((href, label)) = active_link.take() {
                    let clean_label = collapse_ws(&decode_html_entities(&label));
                    if !clean_label.is_empty() && clean_label != href {
                        md.push_str(&format!("[{clean_label}]({href})"));
                    } else if !clean_label.is_empty() {
                        md.push_str(&clean_label);
                    }
                }
            }
            "h1" if !is_closing => md.push_str("\n\n# "),
            "h2" if !is_closing => md.push_str("\n\n## "),
            "h3" if !is_closing => md.push_str("\n\n### "),
            "h4" if !is_closing => md.push_str("\n\n#### "),
            "h5" if !is_closing => md.push_str("\n\n##### "),
            "h6" if !is_closing => md.push_str("\n\n###### "),
            "h1" | "h2" | "h3" | "h4" | "h5" | "h6" => md.push_str("\n\n"),
            "li" if !is_closing => md.push_str("\n- "),
            "br" => push_text("\n", &mut md, &mut active_link),
            "p" | "div" | "section" | "article" | "main" | "tr" | "blockquote" | "pre" | "ul"
            | "ol" | "table" | "header" => {
                if let Some((href, label)) = active_link.take() {
                    let clean_label = collapse_ws(&decode_html_entities(&label));
                    if !clean_label.is_empty() && clean_label != href {
                        md.push_str(&format!("[{clean_label}]({href})"));
                    } else if !clean_label.is_empty() {
                        md.push_str(&clean_label);
                    }
                }
                md.push('\n');
            }
            "td" | "th" => push_text(" | ", &mut md, &mut active_link),
            _ => {}
        }
        rest = &after_lt[gt + 1..];
    }
    push_text(rest, &mut md, &mut active_link);
    if let Some((href, label)) = active_link.take() {
        let clean_label = collapse_ws(&decode_html_entities(&label));
        if !clean_label.is_empty() && clean_label != href {
            md.push_str(&format!("[{clean_label}]({href})"));
        } else if !clean_label.is_empty() {
            md.push_str(&clean_label);
        }
    }

    let decoded = decode_html_entities(&md);
    let mut lines = Vec::new();
    let mut empty_run = 0u8;
    for raw_line in decoded.lines() {
        let line = raw_line.split_whitespace().collect::<Vec<_>>().join(" ");
        if line.is_empty() {
            empty_run = empty_run.saturating_add(1);
            if empty_run <= 1 && !lines.is_empty() {
                lines.push(String::new());
            }
        } else {
            empty_run = 0;
            lines.push(line);
        }
    }
    while lines.last().is_some_and(|l| l.is_empty()) {
        lines.pop();
    }
    (title, lines.join("\n"))
}

fn strip_cdata(raw: &str) -> &str {
    let trimmed = raw.trim();
    if let Some(rest) = trimmed.strip_prefix("<![CDATA[") {
        if let Some(inner) = rest.strip_suffix("]]>") {
            return inner;
        }
    }
    trimmed
}

fn extract_xml_tag_text(block: &str, tag: &str) -> Option<String> {
    let lower = block.to_ascii_lowercase();
    let needle = format!("<{tag}");
    let mut pos = 0usize;
    while let Some(rel) = lower[pos..].find(&needle) {
        let start = pos + rel;
        let next_ch = lower.as_bytes().get(start + needle.len()).copied();
        if !matches!(next_ch, Some(b'>' | b' ' | b'\t' | b'\n' | b'\r' | b'/')) {
            pos = start + needle.len();
            continue;
        }
        let rel_gt = lower[start..].find('>')?;
        let open_end = start + rel_gt;
        if block[start..open_end].trim_end().ends_with('/') {
            // Self-closing tag: check for Atom href attribute on <link .../>
            if tag == "link" {
                if let Some(href) = extract_attr(&block[start..=open_end], "href") {
                    return Some(decode_html_entities(&href));
                }
            }
            pos = open_end + 1;
            continue;
        }
        let close_pat = format!("</{tag}>");
        let close_rel = lower[open_end + 1..].find(&close_pat)?;
        let raw = &block[open_end + 1..open_end + 1 + close_rel];
        let unwrapped = strip_cdata(raw);
        let decoded = decode_html_entities(unwrapped);
        let text = collapse_ws(&decode_html_entities(&strip_all_tags(&decoded)));
        return Some(text);
    }
    None
}

fn extract_xml_blocks<'a>(xml: &'a str, tag: &str) -> Vec<&'a str> {
    let lower = xml.to_ascii_lowercase();
    let open_needle = format!("<{tag}");
    let close_needle = format!("</{tag}>");
    let mut blocks = Vec::new();
    let mut pos = 0usize;
    while let Some(rel) = lower[pos..].find(&open_needle) {
        let start = pos + rel;
        let next_ch = lower.as_bytes().get(start + open_needle.len()).copied();
        if !matches!(next_ch, Some(b'>' | b' ' | b'\t' | b'\n' | b'\r')) {
            pos = start + open_needle.len();
            continue;
        }
        let Some(rel_gt) = lower[start..].find('>') else { break };
        let body_start = start + rel_gt + 1;
        let Some(rel_close) = lower[body_start..].find(&close_needle) else { break };
        let body_end = body_start + rel_close;
        blocks.push(&xml[body_start..body_end]);
        pos = body_end + close_needle.len();
    }
    blocks
}

pub fn parse_rss_or_atom(xml: &str, max_items: usize) -> (String, Vec<JsonValue>) {
    let feed_title = extract_xml_tag_text(xml, "title").unwrap_or_default();
    let rss_items = extract_xml_blocks(xml, "item");
    let raw_items = if !rss_items.is_empty() {
        rss_items
    } else {
        extract_xml_blocks(xml, "entry")
    };

    let mut items = Vec::new();
    for block in raw_items.into_iter().take(max_items) {
        let title = extract_xml_tag_text(block, "title").unwrap_or_default();
        let link = extract_xml_tag_text(block, "link").unwrap_or_default();
        let published = extract_xml_tag_text(block, "pubdate")
            .or_else(|| extract_xml_tag_text(block, "published"))
            .or_else(|| extract_xml_tag_text(block, "updated"))
            .unwrap_or_default();
        let summary_raw = extract_xml_tag_text(block, "description")
            .or_else(|| extract_xml_tag_text(block, "summary"))
            .or_else(|| extract_xml_tag_text(block, "content"))
            .unwrap_or_default();
        let (summary, _) = truncate_chars(&summary_raw, 400);
        if title.is_empty() && link.is_empty() {
            continue;
        }
        items.push(JsonValue::object(vec![
            ("title", JsonValue::String(title)),
            ("link", JsonValue::String(link)),
            ("published", JsonValue::String(published)),
            ("summary", JsonValue::String(summary)),
        ]));
    }
    (feed_title, items)
}

pub fn web_rss_fetch(args: &JsonValue) -> JsonValue {
    let url = args.get("url").and_then(|v| v.as_str()).unwrap_or("").trim();
    if url.is_empty() {
        return JsonValue::object(vec![("error", JsonValue::String("Missing required argument 'url'.".into()))]);
    }
    let max_items = args
        .get("max_items")
        .and_then(|v| v.as_u64())
        .unwrap_or(10)
        .clamp(1, 25) as usize;
    let timeout_s = args
        .get("timeout_s")
        .and_then(|v| v.as_u64())
        .unwrap_or(15)
        .clamp(3, 25);

    let resp = match fetch_url_following_public_redirects(
        url,
        timeout_s,
        "application/rss+xml,application/atom+xml,application/xml,text/xml;q=0.9,*/*;q=0.5",
    ) {
        Ok(r) => r,
        Err(e) => return JsonValue::object(vec![("error", JsonValue::String(e))]),
    };

    let (feed_title, items) = parse_rss_or_atom(&resp.body, max_items);
    let count = items.len();
    JsonValue::object(vec![
        ("ok", JsonValue::Bool(true)),
        ("url", JsonValue::String(url.into())),
        ("final_url", JsonValue::String(resp.final_url)),
        ("status", JsonValue::Number(resp.status as f64)),
        ("feed_title", JsonValue::String(feed_title)),
        ("count", JsonValue::Number(count as f64)),
        ("items", JsonValue::Array(items)),
    ])
}

fn extract_attr(tag: &str, name: &str) -> Option<String> {
    let lower = tag.to_ascii_lowercase();
    let needle = format!("{name}=");
    let idx = lower.find(&needle)?;
    let val_start = &tag[idx + needle.len()..];
    if let Some(rest) = val_start.strip_prefix('"') {
        let end = rest.find('"')?;
        Some(rest[..end].to_string())
    } else if let Some(rest) = val_start.strip_prefix('\'') {
        let end = rest.find('\'')?;
        Some(rest[..end].to_string())
    } else {
        let end = val_start
            .find(|c: char| c.is_whitespace() || c == '>')
            .unwrap_or(val_start.len());
        Some(val_start[..end].to_string())
    }
}

fn unwrap_ddg_redirect(href: &str) -> String {
    let decoded_href = decode_html_entities(href);
    if let Some((_, query)) = decoded_href.split_once('?') {
        for pair in query.split('&') {
            if let Some(val) = pair.strip_prefix("uddg=") {
                return percent_decode(val);
            }
        }
    }
    if decoded_href.starts_with("//") {
        format!("https:{decoded_href}")
    } else {
        decoded_href
    }
}

pub fn parse_duckduckgo_html(html: &str, limit: usize) -> Vec<(String, String, String)> {
    let mut results = Vec::new();
    let mut search_from = 0usize;

    while results.len() < limit {
        let Some(rel_anchor) = html[search_from..].find("result__a") else {
            break;
        };
        let marker = search_from + rel_anchor;
        let Some(tag_start) = html[..marker].rfind('<') else {
            search_from = marker + 9;
            continue;
        };
        let Some(rel_gt) = html[tag_start..].find('>') else {
            break;
        };
        let tag_end = tag_start + rel_gt;
        let open_tag = &html[tag_start..=tag_end];
        let href = extract_attr(open_tag, "href")
            .map(|h| unwrap_ddg_redirect(&h))
            .unwrap_or_default();

        let body_start = tag_end + 1;
        let Some(rel_close) = html[body_start..].find("</a>") else {
            break;
        };
        let title_raw = &html[body_start..body_start + rel_close];
        let title = collapse_ws(&decode_html_entities(&strip_all_tags(title_raw)));
        let next_pos = body_start + rel_close + 4;

        let next_result_pos = html[next_pos..]
            .find("result__a")
            .map(|r| next_pos + r)
            .unwrap_or(html.len());
        let block = &html[next_pos..next_result_pos];
        let snippet = if let Some(sn_marker) = block.find("result__snippet") {
            if let Some(sn_gt) = block[sn_marker..].find('>') {
                let s_start = sn_marker + sn_gt + 1;
                let s_end = block[s_start..]
                    .find("</a>")
                    .or_else(|| block[s_start..].find("</div>"))
                    .unwrap_or(block.len() - s_start);
                collapse_ws(&decode_html_entities(&strip_all_tags(&block[s_start..s_start + s_end])))
            } else {
                String::new()
            }
        } else {
            String::new()
        };

        if !title.is_empty() && !href.is_empty() {
            results.push((title, href, snippet));
        }
        search_from = next_pos;
    }

    results
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ssrf_validator_blocks_private_and_local_targets() {
        for bad in [
            "http://127.0.0.1:7740/api/v1/health",
            "http://localhost/secret",
            "http://10.0.0.1/",
            "http://192.168.1.5/",
            "http://169.254.169.254/latest/meta-data/",
            "http://[::1]/",
            "http://printer.local/",
            "file:///etc/passwd",
        ] {
            assert!(
                validate_and_resolve_public_url(bad).is_err(),
                "expected SSRF block for {bad}"
            );
        }
        assert!(is_public_ip("93.184.216.34".parse().unwrap()));
        assert!(!is_public_ip("100.64.0.1".parse().unwrap()));
        assert!(!is_public_ip("fc00::1".parse().unwrap()));
    }

    #[test]
    fn html_to_markdown_extracts_title_and_clean_text() {
        let html = r#"
            <html><head><title>Hello &amp; World</title><style>body{color:red}</style></head>
            <body>
              <nav>Menu Skip</nav>
              <script>alert("x")</script>
              <h1>Main Heading</h1>
              <p>Welcome to <b>vzrmcp</b> &mdash; local MCP hub.</p>
              <ul><li>First</li><li>Second</li></ul>
              <footer>Copyright 2026</footer>
            </body></html>
        "#;
        let (title, md) = html_to_markdown(html);
        assert_eq!(title, "Hello & World");
        assert!(md.contains("# Main Heading"), "got: {md}");
        assert!(md.contains("Welcome to vzrmcp — local MCP hub."), "got: {md}");
        assert!(md.contains("- First"), "got: {md}");
        assert!(!md.contains("alert("));
        assert!(!md.contains("Menu Skip"));
        assert!(!md.contains("Copyright 2026"));
    }

    #[test]
    fn duckduckgo_parser_unwraps_redirect_and_snippet() {
        let sample = r#"
            <div class="result">
              <a class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fexample.com%2Fdocs&amp;rut=1">Example Docs &amp; Guide</a>
              <a class="result__snippet">Read the <b>official</b> documentation.</a>
            </div>
            <div class="result">
              <a class="result__a" href="https://rust-lang.org">Rust Language</a>
              <div class="result__snippet">Fast and reliable.</div>
            </div>
        "#;
        let rows = parse_duckduckgo_html(sample, 5);
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0].0, "Example Docs & Guide");
        assert_eq!(rows[0].1, "https://example.com/docs");
        assert_eq!(rows[0].2, "Read the official documentation.");
        assert_eq!(rows[1].1, "https://rust-lang.org");
    }

    #[test]
    fn html_to_markdown_preserves_http_links_and_skips_javascript() {
        let html = r#"
            <p>Visit <a href="https://example.com/docs">Docs</a> or <a href="javascript:alert(1)">Bad</a>.</p>
        "#;
        let (_, with_links) = html_to_markdown_with_options(html, true);
        assert!(with_links.contains("[Docs](https://example.com/docs)"), "got: {with_links}");
        assert!(!with_links.contains("javascript:"));
        let (_, no_links) = html_to_markdown_with_options(html, false);
        assert!(no_links.contains("Visit Docs or Bad."), "got: {no_links}");
    }

    #[test]
    fn rss_and_atom_parser_extracts_items() {
        let rss = r#"
            <rss version="2.0"><channel>
              <title>Example News</title>
              <item>
                <title><![CDATA[Hello &amp; World]]></title>
                <link>https://example.com/1</link>
                <pubDate>Mon, 21 Dec 2026 10:00:00 GMT</pubDate>
                <description>&lt;p&gt;First &lt;b&gt;story&lt;/b&gt;.&lt;/p&gt;</description>
              </item>
            </channel></rss>
        "#;
        let (title, items) = parse_rss_or_atom(rss, 5);
        assert_eq!(title, "Example News");
        assert_eq!(items.len(), 1);
        assert_eq!(items[0].get("link").and_then(|v| v.as_str()), Some("https://example.com/1"));
        assert!(items[0].get("summary").and_then(|v| v.as_str()).unwrap().contains("First story."));

        let atom = r#"
            <feed xmlns="http://www.w3.org/2005/Atom">
              <title>Atom Feed</title>
              <entry>
                <title>Release 1.0</title>
                <link href="https://example.com/atom/1"/>
                <updated>2026-12-26T00:00:00Z</updated>
                <summary>Shipped today.</summary>
              </entry>
            </feed>
        "#;
        let (atitle, aitems) = parse_rss_or_atom(atom, 5);
        assert_eq!(atitle, "Atom Feed");
        assert_eq!(aitems.len(), 1);
        assert_eq!(aitems[0].get("link").and_then(|v| v.as_str()), Some("https://example.com/atom/1"));
    }
}
