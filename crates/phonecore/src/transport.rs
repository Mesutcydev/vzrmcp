//! Transport trait, capability negotiation, and latest-frame versioned FrameSlot.

use std::sync::Mutex;

use crate::json::JsonValue;
use crate::schema::{ActionCommand, CapabilityFlags, ScreenSnapshot};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DeviceDescriptor {
    pub device_id: String,
    pub name: String,
    pub transport_name: String,
    pub os_version: String,
    pub capabilities: CapabilityFlags,
    pub connected: bool,
}

impl DeviceDescriptor {
    pub fn to_json(&self) -> JsonValue {
        JsonValue::object(vec![
            ("device_id", JsonValue::String(self.device_id.clone())),
            ("name", JsonValue::String(self.name.clone())),
            ("transport", JsonValue::String(self.transport_name.clone())),
            ("os_version", JsonValue::String(self.os_version.clone())),
            ("connected", JsonValue::Bool(self.connected)),
            ("capabilities", self.capabilities.to_json()),
        ])
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ActionOutcome {
    pub ok: bool,
    pub message: String,
    pub frame_seq: u64,
}

impl ActionOutcome {
    pub fn to_json(&self) -> JsonValue {
        JsonValue::object(vec![
            ("ok", JsonValue::Bool(self.ok)),
            ("message", JsonValue::String(self.message.clone())),
            ("frame_seq", JsonValue::Number(self.frame_seq as f64)),
        ])
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TransportError {
    NotConnected(String),
    Unsupported(String),
    ExecutionFailed(String),
}

impl std::fmt::Display for TransportError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::NotConnected(m) => write!(f, "transport not connected: {m}"),
            Self::Unsupported(m) => write!(f, "unsupported capability: {m}"),
            Self::ExecutionFailed(m) => write!(f, "execution failed: {m}"),
        }
    }
}

impl std::error::Error for TransportError {}

/// Every control channel (CoreDevice iOS 27+, LeanAX Sidecar, macOS Continuity Mirror,
/// Simulator, ReplayKit+HID, AppIntents) implements this single trait.
pub trait DeviceTransport: Send + Sync {
    fn descriptor(&self) -> DeviceDescriptor;
    fn observe(&self) -> Result<ScreenSnapshot, TransportError>;
    fn execute(
        &self,
        action: &ActionCommand,
        latest: Option<&ScreenSnapshot>,
    ) -> Result<ActionOutcome, TransportError>;
}

/// Preference profile for capability negotiation.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NegotiationProfile {
    /// Prefer lowest latency & richest fidelity (CoreDevice HID + AX sidecar).
    BestFidelity,
    /// Strictly select only App-Store-compliant transports (AppIntents / ReplayKit+HID / Paired Bridge).
    AppStoreSafeOnly,
    /// Prefer zero phone-side installations (macOS Continuity Mirror / CoreDevice HID).
    ZeroPhoneInstall,
}

/// Scores and selects the optimal transport among connected backends.
pub fn negotiate_best_transport(
    descriptors: &[DeviceDescriptor],
    profile: NegotiationProfile,
) -> Option<usize> {
    descriptors
        .iter()
        .enumerate()
        .filter(|(_, d)| d.connected)
        .filter(|(_, d)| match profile {
            NegotiationProfile::AppStoreSafeOnly => d.capabilities.app_store_safe,
            NegotiationProfile::ZeroPhoneInstall => d.capabilities.zero_phone_install,
            NegotiationProfile::BestFidelity => true,
        })
        .max_by_key(|(_, d)| score_capabilities(&d.capabilities, profile))
        .map(|(idx, _)| idx)
}

fn score_capabilities(c: &CapabilityFlags, profile: NegotiationProfile) -> i32 {
    let mut score = 0;
    if c.hid_touch {
        score += 40;
    }
    if c.display_stream {
        score += 35;
    }
    if c.ax_tree {
        score += 30;
    }
    if c.ocr_local {
        score += 20;
    }
    if c.app_launch {
        score += 15;
    }
    if c.hardware_buttons {
        score += 10;
    }
    if c.app_intents {
        score += if profile == NegotiationProfile::AppStoreSafeOnly {
            50
        } else {
            15
        };
    }
    if c.zero_phone_install {
        score += if profile == NegotiationProfile::ZeroPhoneInstall {
            40
        } else {
            10
        };
    }
    if c.on_device_runtime {
        score += 10;
    }
    score
}

/// Latest-frame versioned slot that drops stale intermediate frames so agents never
/// click on queued 3-second-old screenshots.
#[derive(Debug, Default)]
pub struct FrameSlot {
    inner: Mutex<Option<(u64, ScreenSnapshot)>>,
}

impl FrameSlot {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn publish(&self, snapshot: ScreenSnapshot) -> u64 {
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let next_version = guard.as_ref().map(|(v, _)| v + 1).unwrap_or(1);
        *guard = Some((next_version, snapshot));
        next_version
    }

    pub fn clear(&self) {
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        *guard = None;
    }

    pub fn latest(&self) -> Option<(u64, ScreenSnapshot)> {
        self.inner.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    pub fn with_latest<R>(&self, f: impl FnOnce(Option<&ScreenSnapshot>) -> R) -> R {
        let guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        f(guard.as_ref().map(|(_, snap)| snap))
    }

    pub fn latest_if_newer(&self, seen_version: u64) -> Option<(u64, ScreenSnapshot)> {
        let guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        match guard.as_ref() {
            Some((v, snap)) if *v > seen_version => Some((*v, snap.clone())),
            _ => None,
        }
    }
}
