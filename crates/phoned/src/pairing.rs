//! Zero-dependency ephemeral QR pairing & per-client authentication engine.
//!
//! Security properties:
//! - QR codes carry a short-lived, single-use pairing secret (`vzp_<43 b64url>`, 256-bit)
//!   with a 6-digit SAS verification code and never expose the Mac's internal admin token.
//! - Approved clients receive a unique 256-bit bearer token (`vzc_<43 b64url>`). Only its
//!   SHA-256 hash is persisted to `clients.json` (mode 0600 inside a mode 0700 directory).
//! - Legacy QR scanners (e.g. Vezir iOS) that send `Authorization: Bearer vzp_...` directly
//!   to `/mcp` or `/api/v1/vezir/envelope` trigger a Mac-side approval request and only
//!   become authenticated once the user explicitly approves.
//! - All secret generation reads strictly from `/dev/urandom` (never falls back to PID/time).

use std::collections::BTreeSet;
use std::fs::{self, OpenOptions};
use std::io::Read;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use phonecore::json::{self, JsonValue};

use crate::packs::ToolPackId;

pub const DEFAULT_SESSION_TTL_SECS: u64 = 180;
pub const DEFAULT_REQUEST_TTL_SECS: u64 = 120;
const ISSUED_TOKEN_PICKUP_TTL_SECS: u64 = 60;
const MAX_PENDING_REQUESTS: usize = 10;
const LAST_SEEN_PERSIST_THROTTLE_SECS: u64 = 60;

// MARK: - Time & Sanitization Helpers

pub fn now_unix_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn sanitize_label(raw: &str, max_chars: usize, fallback: &str) -> String {
    let cleaned: String = raw
        .chars()
        .filter(|c| !c.is_control())
        .collect::<String>()
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ");
    let truncated: String = cleaned.chars().take(max_chars).collect();
    if truncated.is_empty() {
        fallback.to_string()
    } else {
        truncated
    }
}

fn normalize_packs(raw: &[String], fallback_packs: &[String]) -> Vec<String> {
    let mut seen = BTreeSet::new();
    let mut out = Vec::new();
    for item in raw {
        if let Some(id) = ToolPackId::from_str(item) {
            let s = id.as_str().to_string();
            if seen.insert(s.clone()) {
                out.push(s);
            }
        }
    }
    if out.is_empty() {
        for item in fallback_packs {
            if let Some(id) = ToolPackId::from_str(item) {
                let s = id.as_str().to_string();
                if seen.insert(s.clone()) {
                    out.push(s);
                }
            }
        }
    }
    out
}

pub fn set_private_dir_mode(path: &Path) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o700));
    }
    #[cfg(not(unix))]
    let _ = path;
}

pub fn set_private_file_mode(path: &Path) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o600));
    }
    #[cfg(not(unix))]
    let _ = path;
}

// MARK: - Zero-Dependency Crypto Primitives

pub fn ct_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (x, y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

pub fn random_bytes(n: usize) -> Result<Vec<u8>, String> {
    let mut buf = vec![0u8; n];
    let mut file = OpenOptions::new()
        .read(true)
        .open("/dev/urandom")
        .map_err(|e| format!("CSPRNG unavailable (/dev/urandom): {e}"))?;
    file.read_exact(&mut buf)
        .map_err(|e| format!("CSPRNG read failed: {e}"))?;
    Ok(buf)
}

pub fn random_hex(bytes: usize) -> Result<String, String> {
    let raw = random_bytes(bytes)?;
    let mut out = String::with_capacity(raw.len() * 2);
    for b in raw {
        out.push_str(&format!("{b:02x}"));
    }
    Ok(out)
}

pub fn random_base64url(bytes: usize) -> Result<String, String> {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    let raw = random_bytes(bytes)?;
    let mut out = String::with_capacity((raw.len() * 4 + 2) / 3);
    for chunk in raw.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = *chunk.get(1).unwrap_or(&0) as u32;
        let b2 = *chunk.get(2).unwrap_or(&0) as u32;
        let n = (b0 << 16) | (b1 << 8) | b2;
        out.push(TABLE[((n >> 18) & 63) as usize] as char);
        out.push(TABLE[((n >> 12) & 63) as usize] as char);
        if chunk.len() > 1 {
            out.push(TABLE[((n >> 6) & 63) as usize] as char);
        }
        if chunk.len() > 2 {
            out.push(TABLE[(n & 63) as usize] as char);
        }
    }
    Ok(out)
}

/// Generates an unbiased 6-digit SAS verification code using rejection sampling.
pub fn random_code_6() -> Result<String, String> {
    // Largest multiple of 1_000_000 below u32::MAX (4_294_967_296)
    const LIMIT: u32 = 4_294_000_000;
    loop {
        let b = random_bytes(4)?;
        let val = u32::from_be_bytes([b[0], b[1], b[2], b[3]]);
        if val < LIMIT {
            return Ok(format!("{:06}", val % 1_000_000));
        }
    }
}

/// Pure Rust FIPS 180-4 SHA-256 returning lowercase 64-char hex digest.
pub fn sha256_hex(data: &[u8]) -> String {
    const K: [u32; 64] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ];

    let mut h: [u32; 8] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
        0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
    ];

    let bit_len = (data.len() as u64) * 8;
    let mut padded = Vec::with_capacity(data.len() + 72);
    padded.extend_from_slice(data);
    padded.push(0x80);
    while (padded.len() % 64) != 56 {
        padded.push(0x00);
    }
    padded.extend_from_slice(&bit_len.to_be_bytes());

    for chunk in padded.chunks_exact(64) {
        let mut w = [0u32; 64];
        for i in 0..16 {
            w[i] = u32::from_be_bytes([
                chunk[i * 4],
                chunk[i * 4 + 1],
                chunk[i * 4 + 2],
                chunk[i * 4 + 3],
            ]);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16]
                .wrapping_add(s0)
                .wrapping_add(w[i - 7])
                .wrapping_add(s1);
        }

        let mut a = h[0];
        let mut b = h[1];
        let mut c = h[2];
        let mut d = h[3];
        let mut e = h[4];
        let mut f = h[5];
        let mut g = h[6];
        let mut hh = h[7];

        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let temp1 = hh
                .wrapping_add(s1)
                .wrapping_add(ch)
                .wrapping_add(K[i])
                .wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let temp2 = s0.wrapping_add(maj);

            hh = g;
            g = f;
            f = e;
            e = d.wrapping_add(temp1);
            d = c;
            c = b;
            b = a;
            a = temp1.wrapping_add(temp2);
        }

        h[0] = h[0].wrapping_add(a);
        h[1] = h[1].wrapping_add(b);
        h[2] = h[2].wrapping_add(c);
        h[3] = h[3].wrapping_add(d);
        h[4] = h[4].wrapping_add(e);
        h[5] = h[5].wrapping_add(f);
        h[6] = h[6].wrapping_add(g);
        h[7] = h[7].wrapping_add(hh);
    }

    let mut out = String::with_capacity(64);
    for word in h {
        out.push_str(&format!("{word:08x}"));
    }
    out
}

pub fn token_prefix(token: &str) -> String {
    let prefix: String = token.chars().take(8).collect();
    format!("{prefix}…")
}

// MARK: - Pairing & Client Models

#[derive(Debug, Clone)]
pub struct PairingSession {
    pub pair_id: String,
    pub pair_secret: String,
    pub code: String,
    pub created_at: u64,
    pub expires_at: u64,
    pub claimed_by_ip: Option<String>,
}

impl PairingSession {
    pub fn to_json(&self) -> JsonValue {
        let now = now_unix_secs();
        let remaining = self.expires_at.saturating_sub(now);
        JsonValue::object(vec![
            ("pair_id", JsonValue::String(self.pair_id.clone())),
            ("pair_secret", JsonValue::String(self.pair_secret.clone())),
            ("code", JsonValue::String(self.code.clone())),
            ("created_at", JsonValue::Number(self.created_at as f64)),
            ("expires_at", JsonValue::Number(self.expires_at as f64)),
            ("expires_in", JsonValue::Number(remaining as f64)),
            ("claimed", JsonValue::Bool(self.claimed_by_ip.is_some())),
        ])
    }
}

#[derive(Debug, Clone)]
pub enum PairingRequestStatus {
    Pending,
    Approved {
        client_id: String,
        issued_token: Option<String>,
        allowed_packs: Vec<String>,
    },
    Rejected,
    Expired,
}

#[derive(Debug, Clone)]
pub struct PendingPairingRequest {
    pub request_id: String,
    pub pair_id: String,
    pub poll_secret: String,
    pub verification_code: String,
    pub client_name: String,
    pub device_model: String,
    pub app_bundle_id: String,
    pub peer_ip: String,
    pub legacy_mode: bool,
    /// In-memory only for legacy QR approval; wiped immediately on decision/expiry.
    pub legacy_secret: Option<String>,
    pub status: PairingRequestStatus,
    pub created_at: u64,
    pub expires_at: u64,
    pub decided_at: Option<u64>,
}

impl PendingPairingRequest {
    /// Admin UI representation (never includes `poll_secret` or `legacy_secret`).
    pub fn to_admin_json(&self) -> JsonValue {
        let status_str = match &self.status {
            PairingRequestStatus::Pending => "pending_approval",
            PairingRequestStatus::Approved { .. } => "approved",
            PairingRequestStatus::Rejected => "rejected",
            PairingRequestStatus::Expired => "expired",
        };
        JsonValue::object(vec![
            ("request_id", JsonValue::String(self.request_id.clone())),
            ("verification_code", JsonValue::String(self.verification_code.clone())),
            ("client_name", JsonValue::String(self.client_name.clone())),
            ("device_model", JsonValue::String(self.device_model.clone())),
            ("app_bundle_id", JsonValue::String(self.app_bundle_id.clone())),
            ("peer_ip", JsonValue::String(self.peer_ip.clone())),
            ("legacy_mode", JsonValue::Bool(self.legacy_mode)),
            ("status", JsonValue::String(status_str.into())),
            ("created_at", JsonValue::Number(self.created_at as f64)),
            ("expires_at", JsonValue::Number(self.expires_at as f64)),
        ])
    }
}

#[derive(Debug, Clone)]
pub struct PairedClient {
    pub client_id: String,
    pub name: String,
    pub device_model: String,
    pub app_bundle_id: String,
    pub token_sha256: String,
    pub token_prefix: String,
    pub allowed_packs: Vec<String>,
    pub paired_from_ip: String,
    pub paired_at: u64,
    pub last_seen_at: u64,
    pub last_seen_ip: String,
}

impl PairedClient {
    /// Admin UI JSON (never exposes `token_sha256`).
    pub fn to_json(&self) -> JsonValue {
        JsonValue::object(vec![
            ("client_id", JsonValue::String(self.client_id.clone())),
            ("name", JsonValue::String(self.name.clone())),
            ("device_model", JsonValue::String(self.device_model.clone())),
            ("app_bundle_id", JsonValue::String(self.app_bundle_id.clone())),
            ("token_prefix", JsonValue::String(self.token_prefix.clone())),
            (
                "allowed_packs",
                JsonValue::Array(
                    self.allowed_packs
                        .iter()
                        .map(|p| JsonValue::String(p.clone()))
                        .collect(),
                ),
            ),
            ("paired_from_ip", JsonValue::String(self.paired_from_ip.clone())),
            ("paired_at", JsonValue::Number(self.paired_at as f64)),
            ("last_seen_at", JsonValue::Number(self.last_seen_at as f64)),
            ("last_seen_ip", JsonValue::String(self.last_seen_ip.clone())),
        ])
    }

    fn to_storage_json(&self) -> JsonValue {
        JsonValue::object(vec![
            ("client_id", JsonValue::String(self.client_id.clone())),
            ("name", JsonValue::String(self.name.clone())),
            ("device_model", JsonValue::String(self.device_model.clone())),
            ("app_bundle_id", JsonValue::String(self.app_bundle_id.clone())),
            ("token_sha256", JsonValue::String(self.token_sha256.clone())),
            ("token_prefix", JsonValue::String(self.token_prefix.clone())),
            (
                "allowed_packs",
                JsonValue::Array(
                    self.allowed_packs
                        .iter()
                        .map(|p| JsonValue::String(p.clone()))
                        .collect(),
                ),
            ),
            ("paired_from_ip", JsonValue::String(self.paired_from_ip.clone())),
            ("paired_at", JsonValue::Number(self.paired_at as f64)),
            ("last_seen_at", JsonValue::Number(self.last_seen_at as f64)),
            ("last_seen_ip", JsonValue::String(self.last_seen_ip.clone())),
        ])
    }

    fn from_storage_json(val: &JsonValue) -> Option<Self> {
        let client_id = val.get("client_id")?.as_str()?.to_string();
        let name = val.get("name").and_then(|v| v.as_str()).unwrap_or("Paired Client").to_string();
        let token_sha256 = val.get("token_sha256")?.as_str()?.to_string();
        if token_sha256.len() != 64 {
            return None;
        }
        let device_model = val.get("device_model").and_then(|v| v.as_str()).unwrap_or("").to_string();
        let app_bundle_id = val.get("app_bundle_id").and_then(|v| v.as_str()).unwrap_or("").to_string();
        let token_prefix = val.get("token_prefix").and_then(|v| v.as_str()).unwrap_or("vzc_…").to_string();
        let allowed_packs = val
            .get("allowed_packs")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .filter_map(|i| i.as_str().map(|s| s.to_string()))
                    .collect::<Vec<_>>()
            })
            .unwrap_or_default();
        let paired_from_ip = val.get("paired_from_ip").and_then(|v| v.as_str()).unwrap_or("").to_string();
        let paired_at = val.get("paired_at").and_then(|v| v.as_u64()).unwrap_or(0);
        let last_seen_at = val.get("last_seen_at").and_then(|v| v.as_u64()).unwrap_or(paired_at);
        let last_seen_ip = val.get("last_seen_ip").and_then(|v| v.as_str()).unwrap_or(&paired_from_ip).to_string();
        Some(Self {
            client_id,
            name,
            device_model,
            app_bundle_id,
            token_sha256,
            token_prefix,
            allowed_packs,
            paired_from_ip,
            paired_at,
            last_seen_at,
            last_seen_ip,
        })
    }
}

#[derive(Debug, Clone)]
pub enum AuthOutcome {
    Admin,
    Client(PairedClient),
    LegacyPairingToken,
    Invalid,
}

#[derive(Debug, Clone)]
pub enum LegacyClaimOutcome {
    Pending { request_id: String },
    Rejected(String),
}

// MARK: - Pairing Manager

pub struct PairingManager {
    clients_path: PathBuf,
    active_session: Option<PairingSession>,
    requests: Vec<PendingPairingRequest>,
    clients: Vec<PairedClient>,
}

impl PairingManager {
    pub fn load_or_default(clients_path: PathBuf) -> Self {
        let mut clients = Vec::new();
        if let Ok(text) = fs::read_to_string(&clients_path) {
            if let Ok(val) = json::parse(&text) {
                if let Some(arr) = val.get("clients").and_then(|v| v.as_array()) {
                    for item in arr {
                        if let Some(c) = PairedClient::from_storage_json(item) {
                            clients.push(c);
                        }
                    }
                }
            }
        }
        Self {
            clients_path,
            active_session: None,
            requests: Vec::new(),
            clients,
        }
    }

    pub fn default_clients_path() -> PathBuf {
        if let Ok(explicit) = std::env::var("VZRMCP_CLIENTS_PATH") {
            let trimmed = explicit.trim();
            if !trimmed.is_empty() {
                return PathBuf::from(trimmed);
            }
        }
        let home = std::env::var("HOME").unwrap_or_else(|_| ".".into());
        PathBuf::from(home).join("Library/Application Support/vzrmcp/clients.json")
    }

    fn save_clients(&self) -> Result<(), String> {
        if let Some(parent) = self.clients_path.parent() {
            fs::create_dir_all(parent)
                .map_err(|e| format!("Failed to create clients dir: {e}"))?;
            set_private_dir_mode(parent);
        }
        let doc = JsonValue::object(vec![
            ("version", JsonValue::Number(1.0)),
            (
                "clients",
                JsonValue::Array(self.clients.iter().map(|c| c.to_storage_json()).collect()),
            ),
        ]);
        let tmp = self.clients_path.with_extension("json.tmp");
        fs::write(&tmp, doc.to_json_string())
            .map_err(|e| format!("Failed to write clients temp file: {e}"))?;
        set_private_file_mode(&tmp);
        fs::rename(&tmp, &self.clients_path)
            .map_err(|e| format!("Failed to save clients.json: {e}"))?;
        set_private_file_mode(&self.clients_path);
        Ok(())
    }

    pub fn prune(&mut self) {
        let now = now_unix_secs();
        if let Some(ref session) = self.active_session {
            if now >= session.expires_at {
                self.active_session = None;
            }
        }
        for req in &mut self.requests {
            match req.status {
                PairingRequestStatus::Pending if now >= req.expires_at => {
                    req.status = PairingRequestStatus::Expired;
                    req.legacy_secret = None;
                    req.decided_at = Some(now);
                }
                PairingRequestStatus::Approved { ref mut issued_token, .. } => {
                    if let Some(decided) = req.decided_at {
                        if now.saturating_sub(decided) >= ISSUED_TOKEN_PICKUP_TTL_SECS {
                            *issued_token = None;
                        }
                    }
                }
                _ => {}
            }
        }
        self.requests.retain(|r| match r.status {
            PairingRequestStatus::Pending => true,
            _ => r
                .decided_at
                .map(|d| now.saturating_sub(d) < 120)
                .unwrap_or(false),
        });
    }

    pub fn start_session(&mut self, ttl_secs: u64) -> Result<PairingSession, String> {
        self.prune();
        let ttl = ttl_secs.clamp(30, 600);
        let now = now_unix_secs();
        let pair_id = random_hex(16)?;
        let secret_body = random_base64url(32)?;
        let pair_secret = format!("vzp_{secret_body}");
        let code = random_code_6()?;
        let session = PairingSession {
            pair_id,
            pair_secret,
            code,
            created_at: now,
            expires_at: now + ttl,
            claimed_by_ip: None,
        };
        self.active_session = Some(session.clone());
        Ok(session)
    }

    pub fn cancel_session(&mut self) {
        self.active_session = None;
    }

    pub fn active_session(&mut self) -> Option<PairingSession> {
        self.prune();
        self.active_session.clone()
    }

    pub fn pending_requests(&mut self) -> Vec<PendingPairingRequest> {
        self.prune();
        self.requests
            .iter()
            .filter(|r| matches!(r.status, PairingRequestStatus::Pending))
            .cloned()
            .collect()
    }

    pub fn list_clients(&self) -> Vec<PairedClient> {
        self.clients.clone()
    }

    pub fn submit_pairing_request(
        &mut self,
        pair_id: &str,
        pair_secret: &str,
        client_name: &str,
        device_model: &str,
        app_bundle_id: &str,
        peer_ip: &str,
    ) -> Result<JsonValue, String> {
        self.prune();
        let pending_count = self
            .requests
            .iter()
            .filter(|r| matches!(r.status, PairingRequestStatus::Pending))
            .count();
        if pending_count >= MAX_PENDING_REQUESTS {
            return Err("Too many pending pairing requests. Review or cancel them on your Mac.".into());
        }

        let session = self
            .active_session
            .as_mut()
            .ok_or_else(|| "No active pairing QR code. Open Connect in vzrmcp to generate a new QR.".to_string())?;

        if !ct_eq(session.pair_id.as_bytes(), pair_id.trim().as_bytes())
            || !ct_eq(session.pair_secret.as_bytes(), pair_secret.trim().as_bytes())
        {
            return Err("Invalid or expired pairing credentials.".into());
        }
        if session.claimed_by_ip.is_some() {
            return Err("This QR code has already been scanned. Generate a new QR code on your Mac.".into());
        }

        let now = now_unix_secs();
        let expires_at = now + DEFAULT_REQUEST_TTL_SECS;
        let request_id = format!("pr-{}", random_hex(8)?);
        let poll_secret = random_base64url(32)?;
        let code = session.code.clone();
        let sid = session.pair_id.clone();
        session.claimed_by_ip = Some(peer_ip.to_string());

        let req = PendingPairingRequest {
            request_id: request_id.clone(),
            pair_id: sid,
            poll_secret: poll_secret.clone(),
            verification_code: code.clone(),
            client_name: sanitize_label(client_name, 80, "iOS AI Agent"),
            device_model: sanitize_label(device_model, 60, ""),
            app_bundle_id: sanitize_label(app_bundle_id, 100, ""),
            peer_ip: peer_ip.to_string(),
            legacy_mode: false,
            legacy_secret: None,
            status: PairingRequestStatus::Pending,
            created_at: now,
            expires_at,
            decided_at: None,
        };
        self.requests.push(req);

        Ok(JsonValue::object(vec![
            ("ok", JsonValue::Bool(true)),
            ("status", JsonValue::String("pending_approval".into())),
            ("request_id", JsonValue::String(request_id)),
            ("poll_secret", JsonValue::String(poll_secret)),
            ("verification_code", JsonValue::String(code)),
            ("expires_in", JsonValue::Number(DEFAULT_REQUEST_TTL_SECS as f64)),
        ]))
    }

    /// Handles legacy QR scanners that send `Authorization: Bearer vzp_...` directly
    /// to `/mcp` or `/api/v1/vezir/envelope` instead of calling `/api/v1/pairing/request`.
    pub fn claim_legacy_pairing(
        &mut self,
        pair_secret: &str,
        client_name: &str,
        peer_ip: &str,
    ) -> LegacyClaimOutcome {
        self.prune();
        let secret = pair_secret.trim();

        // Deduplicate concurrent requests from the same peer IP while awaiting approval.
        if let Some(existing) = self.requests.iter().find(|r| {
            r.legacy_mode
                && r.legacy_secret
                    .as_deref()
                    .map(|s| ct_eq(s.as_bytes(), secret.as_bytes()))
                    .unwrap_or(false)
        }) {
            if matches!(existing.status, PairingRequestStatus::Pending) {
                if existing.peer_ip == peer_ip {
                    return LegacyClaimOutcome::Pending {
                        request_id: existing.request_id.clone(),
                    };
                }
                return LegacyClaimOutcome::Rejected(
                    "This pairing QR code is already claimed by another device.".into(),
                );
            }
            if matches!(existing.status, PairingRequestStatus::Rejected) {
                return LegacyClaimOutcome::Rejected(
                    "Pairing request was rejected on the Mac.".into(),
                );
            }
        }

        let pending_count = self
            .requests
            .iter()
            .filter(|r| matches!(r.status, PairingRequestStatus::Pending))
            .count();
        if pending_count >= MAX_PENDING_REQUESTS {
            return LegacyClaimOutcome::Rejected(
                "Too many pending pairing requests on the Mac.".into(),
            );
        }

        let Some(session) = self.active_session.as_mut() else {
            return LegacyClaimOutcome::Rejected(
                "Pairing QR code expired or not active. Open Connect in vzrmcp to generate a new QR.".into(),
            );
        };
        if !ct_eq(session.pair_secret.as_bytes(), secret.as_bytes()) {
            return LegacyClaimOutcome::Rejected("Invalid pairing QR token.".into());
        }
        if session.claimed_by_ip.is_some() {
            return LegacyClaimOutcome::Rejected(
                "This pairing QR code has already been claimed. Generate a new QR code on your Mac.".into(),
            );
        }

        let Ok(rid_hex) = random_hex(8) else {
            return LegacyClaimOutcome::Rejected("CSPRNG failure creating pairing request.".into());
        };
        let Ok(poll_secret) = random_base64url(32) else {
            return LegacyClaimOutcome::Rejected("CSPRNG failure creating pairing request.".into());
        };
        let now = now_unix_secs();
        let request_id = format!("pr-{rid_hex}");
        let code = session.code.clone();
        let pair_id = session.pair_id.clone();
        session.claimed_by_ip = Some(peer_ip.to_string());

        self.requests.push(PendingPairingRequest {
            request_id: request_id.clone(),
            pair_id,
            poll_secret,
            verification_code: code.clone(),
            client_name: sanitize_label(client_name, 80, "iOS MCP Client"),
            device_model: String::new(),
            app_bundle_id: String::new(),
            peer_ip: peer_ip.to_string(),
            legacy_mode: true,
            legacy_secret: Some(secret.to_string()),
            status: PairingRequestStatus::Pending,
            created_at: now,
            expires_at: now + DEFAULT_REQUEST_TTL_SECS,
            decided_at: None,
        });

        LegacyClaimOutcome::Pending {
            request_id,
        }
    }

    pub fn request_status_by_id(&mut self, request_id: &str) -> Option<String> {
        self.prune();
        self.requests.iter().find(|r| r.request_id == request_id).map(|r| {
            match &r.status {
                PairingRequestStatus::Pending => "pending_approval",
                PairingRequestStatus::Approved { .. } => "approved",
                PairingRequestStatus::Rejected => "rejected",
                PairingRequestStatus::Expired => "expired",
            }
            .to_string()
        })
    }

    pub fn decide_request(
        &mut self,
        request_id: &str,
        approve: bool,
        allowed_packs: &[String],
        default_enabled_packs: &[String],
    ) -> Result<JsonValue, String> {
        self.prune();
        let idx = self
            .requests
            .iter()
            .position(|r| r.request_id == request_id)
            .ok_or_else(|| format!("Unknown or expired pairing request: {request_id}"))?;

        if !matches!(self.requests[idx].status, PairingRequestStatus::Pending) {
            return Err("Pairing request has already been decided or expired.".into());
        }

        let now = now_unix_secs();
        let req_pair_id = self.requests[idx].pair_id.clone();

        if !approve {
            self.requests[idx].status = PairingRequestStatus::Rejected;
            self.requests[idx].legacy_secret = None;
            self.requests[idx].decided_at = Some(now);
            if self
                .active_session
                .as_ref()
                .is_some_and(|s| s.pair_id == req_pair_id)
            {
                self.active_session = None;
            }
            return Ok(JsonValue::object(vec![
                ("ok", JsonValue::Bool(true)),
                ("status", JsonValue::String("rejected".into())),
                ("request_id", JsonValue::String(request_id.into())),
            ]));
        }

        let packs = normalize_packs(allowed_packs, default_enabled_packs);
        if packs.is_empty() {
            return Err("Select at least one tool pack to allow for this device.".into());
        }

        let is_legacy = self.requests[idx].legacy_mode;
        let issued_secret = if is_legacy {
            self.requests[idx]
                .legacy_secret
                .take()
                .ok_or_else(|| "Legacy pairing secret unavailable.".to_string())?
        } else {
            format!("vzc_{}", random_base64url(32)?)
        };

        let client_id = format!("cli-{}", random_hex(8)?);
        let client = PairedClient {
            client_id: client_id.clone(),
            name: self.requests[idx].client_name.clone(),
            device_model: self.requests[idx].device_model.clone(),
            app_bundle_id: self.requests[idx].app_bundle_id.clone(),
            token_sha256: sha256_hex(issued_secret.as_bytes()),
            token_prefix: token_prefix(&issued_secret),
            allowed_packs: packs.clone(),
            paired_from_ip: self.requests[idx].peer_ip.clone(),
            paired_at: now,
            last_seen_at: now,
            last_seen_ip: self.requests[idx].peer_ip.clone(),
        };
        let client_json = client.to_json();
        self.clients.push(client);
        self.save_clients()?;

        self.requests[idx].status = PairingRequestStatus::Approved {
            client_id: client_id.clone(),
            // For legacy mode the client already holds `vzp_...`, so we don't stash it for polling.
            issued_token: if is_legacy { None } else { Some(issued_secret) },
            allowed_packs: packs,
        };
        self.requests[idx].decided_at = Some(now);

        if self
            .active_session
            .as_ref()
            .is_some_and(|s| s.pair_id == req_pair_id)
        {
            self.active_session = None;
        }

        Ok(JsonValue::object(vec![
            ("ok", JsonValue::Bool(true)),
            ("status", JsonValue::String("approved".into())),
            ("request_id", JsonValue::String(request_id.into())),
            ("client", client_json),
        ]))
    }

    pub fn poll_request(&mut self, request_id: &str, poll_secret: &str) -> JsonValue {
        self.prune();
        let Some(req) = self.requests.iter_mut().find(|r| r.request_id == request_id) else {
            return JsonValue::object(vec![
                ("ok", JsonValue::Bool(false)),
                ("status", JsonValue::String("expired".into())),
                ("error", JsonValue::String("Pairing request expired or not found.".into())),
            ]);
        };
        if !ct_eq(req.poll_secret.as_bytes(), poll_secret.trim().as_bytes()) {
            return JsonValue::object(vec![
                ("ok", JsonValue::Bool(false)),
                ("status", JsonValue::String("unauthorized".into())),
                ("error", JsonValue::String("Invalid poll secret.".into())),
            ]);
        }
        match &mut req.status {
            PairingRequestStatus::Pending => JsonValue::object(vec![
                ("ok", JsonValue::Bool(true)),
                ("status", JsonValue::String("pending_approval".into())),
                ("verification_code", JsonValue::String(req.verification_code.clone())),
                (
                    "expires_in",
                    JsonValue::Number(req.expires_at.saturating_sub(now_unix_secs()) as f64),
                ),
            ]),
            PairingRequestStatus::Approved {
                client_id,
                issued_token,
                allowed_packs,
            } => {
                if let Some(tok) = issued_token.take() {
                    JsonValue::object(vec![
                        ("ok", JsonValue::Bool(true)),
                        ("status", JsonValue::String("approved".into())),
                        ("client_id", JsonValue::String(client_id.clone())),
                        ("token", JsonValue::String(tok)),
                        (
                            "allowed_packs",
                            JsonValue::Array(
                                allowed_packs
                                    .iter()
                                    .map(|p| JsonValue::String(p.clone()))
                                    .collect(),
                            ),
                        ),
                    ])
                } else {
                    JsonValue::object(vec![
                        ("ok", JsonValue::Bool(false)),
                        ("status", JsonValue::String("expired".into())),
                        ("error", JsonValue::String("Issued token was already collected or expired.".into())),
                    ])
                }
            }
            PairingRequestStatus::Rejected => JsonValue::object(vec![
                ("ok", JsonValue::Bool(false)),
                ("status", JsonValue::String("rejected".into())),
                ("error", JsonValue::String("Pairing request was rejected on the Mac.".into())),
            ]),
            PairingRequestStatus::Expired => JsonValue::object(vec![
                ("ok", JsonValue::Bool(false)),
                ("status", JsonValue::String("expired".into())),
                ("error", JsonValue::String("Pairing request timed out.".into())),
            ]),
        }
    }

    pub fn authenticate_token(
        &mut self,
        raw_token: &str,
        admin_token: Option<&str>,
        peer_ip: &str,
    ) -> AuthOutcome {
        let token = raw_token.trim();
        if token.is_empty() {
            return AuthOutcome::Invalid;
        }
        // 1. Check Mac-owner internal admin token.
        if let Some(admin) = admin_token {
            if !admin.is_empty() && ct_eq(token.as_bytes(), admin.as_bytes()) {
                return AuthOutcome::Admin;
            }
        }
        // 2. Check persisted paired client tokens by SHA-256 digest.
        let digest = sha256_hex(token.as_bytes());
        let now = now_unix_secs();
        if let Some(client) = self
            .clients
            .iter_mut()
            .find(|c| ct_eq(c.token_sha256.as_bytes(), digest.as_bytes()))
        {
            let should_persist = now.saturating_sub(client.last_seen_at) >= LAST_SEEN_PERSIST_THROTTLE_SECS
                || client.last_seen_ip != peer_ip;
            client.last_seen_at = now;
            client.last_seen_ip = peer_ip.to_string();
            let snapshot = client.clone();
            if should_persist {
                let _ = self.save_clients();
            }
            return AuthOutcome::Client(snapshot);
        }
        // 3. Check active (unclaimed or claimed by same IP) or pending legacy pairing secret (`vzp_...`).
        self.prune();
        if let Some(ref session) = self.active_session {
            let ip_ok = session.claimed_by_ip.as_deref().is_none_or(|ip| ip == peer_ip);
            if ip_ok && ct_eq(token.as_bytes(), session.pair_secret.as_bytes()) {
                return AuthOutcome::LegacyPairingToken;
            }
        }
        if self.requests.iter().any(|r| {
            r.legacy_mode
                && matches!(r.status, PairingRequestStatus::Pending)
                && r.peer_ip == peer_ip
                && r.legacy_secret
                    .as_deref()
                    .map(|s| ct_eq(s.as_bytes(), token.as_bytes()))
                    .unwrap_or(false)
        }) {
            return AuthOutcome::LegacyPairingToken;
        }

        AuthOutcome::Invalid
    }

    pub fn create_manual_client(
        &mut self,
        name: &str,
        allowed_packs: &[String],
        default_enabled_packs: &[String],
    ) -> Result<(PairedClient, String), String> {
        let packs = normalize_packs(allowed_packs, default_enabled_packs);
        if packs.is_empty() {
            return Err("Select at least one tool pack for this token.".into());
        }
        let token = format!("vzc_{}", random_base64url(32)?);
        let client_id = format!("cli-{}", random_hex(8)?);
        let now = now_unix_secs();
        let client = PairedClient {
            client_id,
            name: sanitize_label(name, 80, "Manual MCP Client"),
            device_model: "Manual Token".into(),
            app_bundle_id: String::new(),
            token_sha256: sha256_hex(token.as_bytes()),
            token_prefix: token_prefix(&token),
            allowed_packs: packs,
            paired_from_ip: "manual".into(),
            paired_at: now,
            last_seen_at: 0,
            last_seen_ip: String::new(),
        };
        self.clients.push(client.clone());
        self.save_clients()?;
        Ok((client, token))
    }

    pub fn update_client_packs(
        &mut self,
        client_id: &str,
        allowed_packs: &[String],
        default_enabled_packs: &[String],
    ) -> Result<PairedClient, String> {
        let packs = normalize_packs(allowed_packs, default_enabled_packs);
        if packs.is_empty() {
            return Err("Select at least one tool pack for this client.".into());
        }
        let Some(client) = self.clients.iter_mut().find(|c| c.client_id == client_id) else {
            return Err(format!("Unknown paired client: {client_id}"));
        };
        client.allowed_packs = packs;
        let snapshot = client.clone();
        self.save_clients()?;
        Ok(snapshot)
    }

    pub fn revoke_client(&mut self, client_id: &str) -> Result<bool, String> {
        let before = self.clients.len();
        self.clients.retain(|c| c.client_id != client_id);
        let removed = self.clients.len() != before;
        if removed {
            self.save_clients()?;
        }
        Ok(removed)
    }

    pub fn revoke_all_clients(&mut self) -> Result<usize, String> {
        let count = self.clients.len();
        self.clients.clear();
        self.active_session = None;
        for req in &mut self.requests {
            if matches!(req.status, PairingRequestStatus::Pending) {
                req.status = PairingRequestStatus::Rejected;
                req.legacy_secret = None;
                req.decided_at = Some(now_unix_secs());
            }
        }
        self.save_clients()?;
        Ok(count)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_clients_path(tag: &str) -> PathBuf {
        let p = std::env::temp_dir().join(format!("vzrmcp_clients_{tag}_{}.json", std::process::id()));
        let _ = fs::remove_file(&p);
        p
    }

    #[test]
    fn sha256_matches_nist_vectors() {
        assert_eq!(
            sha256_hex(b""),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        );
        assert_eq!(
            sha256_hex(b"abc"),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
        assert_eq!(
            sha256_hex(b"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"),
            "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
        );
    }

    #[test]
    fn v2_pairing_single_use_approve_poll_and_revoke() {
        let path = temp_clients_path("v2");
        let mut mgr = PairingManager::load_or_default(path.clone());
        let defaults = vec!["web".to_string(), "mac_workspace".to_string()];

        let session = mgr.start_session(180).expect("session");
        assert!(session.pair_secret.starts_with("vzp_"));
        assert_eq!(session.code.len(), 6);

        let submitted = mgr
            .submit_pairing_request(
                &session.pair_id,
                &session.pair_secret,
                "Vezir iOS",
                "iPhone 17 Pro",
                "uk.mesut.vezir",
                "192.168.1.42",
            )
            .expect("submit ok");
        let rid = submitted.get("request_id").unwrap().as_str().unwrap().to_string();
        let poll_sec = submitted.get("poll_secret").unwrap().as_str().unwrap().to_string();

        // Single-use QR: second claim must fail.
        assert!(mgr
            .submit_pairing_request(
                &session.pair_id,
                &session.pair_secret,
                "Attacker",
                "",
                "",
                "192.168.1.99",
            )
            .is_err());

        // Still pending before approval.
        let p1 = mgr.poll_request(&rid, &poll_sec);
        assert_eq!(p1.get("status").unwrap().as_str(), Some("pending_approval"));

        // Approve scoped only to "web".
        let decided = mgr
            .decide_request(&rid, true, &["web".to_string()], &defaults)
            .expect("approve ok");
        assert_eq!(decided.get("status").unwrap().as_str(), Some("approved"));
        let client_id = decided
            .get("client")
            .unwrap()
            .get("client_id")
            .unwrap()
            .as_str()
            .unwrap()
            .to_string();

        // First poll collects token once.
        let p2 = mgr.poll_request(&rid, &poll_sec);
        assert_eq!(p2.get("status").unwrap().as_str(), Some("approved"));
        let token = p2.get("token").unwrap().as_str().unwrap().to_string();
        assert!(token.starts_with("vzc_"));

        // Second poll cannot replay the plaintext token.
        let p3 = mgr.poll_request(&rid, &poll_sec);
        assert_eq!(p3.get("status").unwrap().as_str(), Some("expired"));

        // Token is NOT stored in plaintext on disk.
        let raw_disk = fs::read_to_string(&path).expect("clients.json exists");
        assert!(!raw_disk.contains(&token), "plaintext token leaked to disk");
        assert!(raw_disk.contains(&sha256_hex(token.as_bytes())));

        // Auth resolves to scoped client.
        match mgr.authenticate_token(&token, Some("admin-tok"), "192.168.1.42") {
            AuthOutcome::Client(c) => {
                assert_eq!(c.client_id, client_id);
                assert_eq!(c.allowed_packs, vec!["web".to_string()]);
            }
            other => panic!("expected Client, got {other:?}"),
        }

        // Revoke removes access immediately.
        assert!(mgr.revoke_client(&client_id).expect("revoke"));
        assert!(matches!(
            mgr.authenticate_token(&token, Some("admin-tok"), "192.168.1.42"),
            AuthOutcome::Invalid
        ));

        let _ = fs::remove_file(&path);
    }

    #[test]
    fn legacy_pairing_deduplicates_same_ip_and_blocks_other_ip() {
        let path = temp_clients_path("legacy");
        let mut mgr = PairingManager::load_or_default(path.clone());
        let defaults = vec!["web".to_string()];

        let session = mgr.start_session(180).expect("session");
        assert!(matches!(
            mgr.authenticate_token(&session.pair_secret, Some("admin"), "192.168.1.50"),
            AuthOutcome::LegacyPairingToken
        ));

        let c1 = mgr.claim_legacy_pairing(&session.pair_secret, "Vezir", "192.168.1.50");
        let rid = match c1 {
            LegacyClaimOutcome::Pending { request_id, .. } => request_id,
            other => panic!("expected Pending, got {other:?}"),
        };
        // Same IP deduplicates to the same request_id.
        match mgr.claim_legacy_pairing(&session.pair_secret, "Vezir", "192.168.1.50") {
            LegacyClaimOutcome::Pending { request_id, .. } => assert_eq!(request_id, rid),
            other => panic!("expected deduplicated Pending, got {other:?}"),
        }
        // Different IP is rejected.
        assert!(matches!(
            mgr.claim_legacy_pairing(&session.pair_secret, "Evil", "192.168.1.66"),
            LegacyClaimOutcome::Rejected(_)
        ));
        assert!(matches!(
            mgr.authenticate_token(&session.pair_secret, Some("admin"), "192.168.1.66"),
            AuthOutcome::Invalid
        ));

        // After approval, legacy token authenticates as a persisted PairedClient.
        mgr.decide_request(&rid, true, &defaults, &defaults).expect("approve");
        match mgr.authenticate_token(&session.pair_secret, Some("admin"), "192.168.1.50") {
            AuthOutcome::Client(c) => assert_eq!(c.name, "Vezir"),
            other => panic!("expected Client after approval, got {other:?}"),
        }

        let _ = fs::remove_file(&path);
    }

    #[test]
    fn expired_session_rejects_request() {
        let path = temp_clients_path("exp");
        let mut mgr = PairingManager::load_or_default(path.clone());
        let mut session = mgr.start_session(60).expect("session");
        session.expires_at = now_unix_secs().saturating_sub(1);
        mgr.active_session = Some(session.clone());
        assert!(mgr
            .submit_pairing_request(&session.pair_id, &session.pair_secret, "Late", "", "", "1.2.3.4")
            .is_err());
        let _ = fs::remove_file(&path);
    }

    #[test]
    fn update_client_packs_persists_changes() {
        let path = temp_clients_path("update_packs");
        let mut mgr = PairingManager::load_or_default(path.clone());
        let defaults = vec!["web".to_string()];
        let (client, _) = mgr
            .create_manual_client("Tablet", &["web".to_string()], &defaults)
            .expect("create");
        let updated = mgr
            .update_client_packs(
                &client.client_id,
                &["web".to_string(), "mac_workspace".to_string()],
                &defaults,
            )
            .expect("update");
        assert_eq!(updated.allowed_packs, vec!["web".to_string(), "mac_workspace".to_string()]);

        let reloaded = PairingManager::load_or_default(path.clone());
        let found = reloaded
            .list_clients()
            .into_iter()
            .find(|c| c.client_id == client.client_id)
            .expect("reloaded client");
        assert_eq!(found.allowed_packs, vec!["web".to_string(), "mac_workspace".to_string()]);
        assert!(mgr.update_client_packs("cli-missing", &["web".to_string()], &defaults).is_err());
        let _ = fs::remove_file(&path);
    }
}
