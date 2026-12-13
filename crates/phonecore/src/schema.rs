//! Canonical resolution-independent schema shared across all PhoneLoom transports,
//! MCP tools, Web Console, iOS FFI, and Vezir Bridge envelopes.

use crate::json::JsonValue;

/// Normalized 0..=1000 coordinate rectangle (resolution-independent across all iPhones).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct NormalizedRect {
    pub x1: u16,
    pub y1: u16,
    pub x2: u16,
    pub y2: u16,
}

impl NormalizedRect {
    pub fn new(x1: u16, y1: u16, x2: u16, y2: u16) -> Self {
        let cx1 = x1.min(1000);
        let cy1 = y1.min(1000);
        let cx2 = x2.min(1000).max(cx1);
        let cy2 = y2.min(1000).max(cy1);
        Self {
            x1: cx1,
            y1: cy1,
            x2: cx2,
            y2: cy2,
        }
    }

    pub fn center(&self) -> (u16, u16) {
        (
            ((self.x1 as u32 + self.x2 as u32) / 2) as u16,
            ((self.y1 as u32 + self.y2 as u32) / 2) as u16,
        )
    }

    pub fn contains(&self, x: u16, y: u16) -> bool {
        x >= self.x1 && x <= self.x2 && y >= self.y1 && y <= self.y2
    }

    pub fn to_json(&self) -> JsonValue {
        JsonValue::Array(vec![
            JsonValue::Number(self.x1 as f64),
            JsonValue::Number(self.y1 as f64),
            JsonValue::Number(self.x2 as f64),
            JsonValue::Number(self.y2 as f64),
        ])
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ElementSource {
    Accessibility,
    Ocr,
    VisionContour,
    AppIntent,
}

impl ElementSource {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::Accessibility => "ax",
            Self::Ocr => "ocr",
            Self::VisionContour => "contour",
            Self::AppIntent => "intent",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UiElement {
    pub ref_id: String,
    pub role: String,
    pub label: String,
    pub value: Option<String>,
    pub bounds: NormalizedRect,
    pub source: ElementSource,
    pub is_secure: bool,
    pub enabled: bool,
}

impl UiElement {
    pub fn to_json(&self) -> JsonValue {
        let mut entries = vec![
            ("ref", JsonValue::String(self.ref_id.clone())),
            ("role", JsonValue::String(self.role.clone())),
            ("label", JsonValue::String(self.label.clone())),
            ("box", self.bounds.to_json()),
            ("source", JsonValue::String(self.source.as_str().to_string())),
            ("enabled", JsonValue::Bool(self.enabled)),
        ];
        if let Some(v) = &self.value {
            entries.push(("value", JsonValue::String(v.clone())));
        }
        if self.is_secure {
            entries.push(("is_secure", JsonValue::Bool(true)));
        }
        JsonValue::object(entries)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RedactionRegion {
    pub kind: String,
    pub bounds: NormalizedRect,
}

impl RedactionRegion {
    pub fn to_json(&self) -> JsonValue {
        JsonValue::object(vec![
            ("kind", JsonValue::String(self.kind.clone())),
            ("box", self.bounds.to_json()),
        ])
    }
}

/// Canonical transport-agnostic snapshot of the device screen.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ScreenSnapshot {
    pub version: String,
    pub device_id: String,
    pub transport: String,
    pub frame_seq: u64,
    pub screen_hash: String,
    pub changed_tiles: Vec<usize>,
    pub active_app: Option<String>,
    pub elements: Vec<UiElement>,
    pub redactions: Vec<RedactionRegion>,
    pub screenshot_b64: Option<String>,
}

impl ScreenSnapshot {
    pub fn find_by_ref(&self, ref_id: &str) -> Option<&UiElement> {
        self.elements.iter().find(|e| e.ref_id == ref_id)
    }

    pub fn elements_at(&self, x: u16, y: u16) -> Vec<&UiElement> {
        self.elements
            .iter()
            .filter(|e| e.bounds.contains(x, y))
            .collect()
    }

    pub fn to_json(&self) -> JsonValue {
        let mut entries = vec![
            ("version", JsonValue::String(self.version.clone())),
            ("device_id", JsonValue::String(self.device_id.clone())),
            ("transport", JsonValue::String(self.transport.clone())),
            ("frame_seq", JsonValue::Number(self.frame_seq as f64)),
            ("screen_hash", JsonValue::String(self.screen_hash.clone())),
            (
                "changed_tiles",
                JsonValue::Array(
                    self.changed_tiles
                        .iter()
                        .map(|t| JsonValue::Number(*t as f64))
                        .collect(),
                ),
            ),
            (
                "elements",
                JsonValue::Array(self.elements.iter().map(|e| e.to_json()).collect()),
            ),
            (
                "redactions",
                JsonValue::Array(self.redactions.iter().map(|r| r.to_json()).collect()),
            ),
        ];
        if let Some(app) = &self.active_app {
            entries.push(("active_app", JsonValue::String(app.clone())));
        }
        if let Some(img) = &self.screenshot_b64 {
            entries.push(("screenshot_b64", JsonValue::String(img.clone())));
        }
        JsonValue::object(entries)
    }
}

/// Risk tiers aligned 1:1 with Vezir's paired agent protocol.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum RiskTier {
    SafeRead,
    LowRiskAction,
    MediumRiskAction,
    HighRiskAction,
}

impl RiskTier {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::SafeRead => "SAFE_READ",
            Self::LowRiskAction => "LOW_RISK_ACTION",
            Self::MediumRiskAction => "MEDIUM_RISK_ACTION",
            Self::HighRiskAction => "HIGH_RISK_ACTION",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HardwareButton {
    Home,
    Lock,
    VolumeUp,
    VolumeDown,
    Action,
    Siri,
}

impl HardwareButton {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::Home => "home",
            Self::Lock => "lock",
            Self::VolumeUp => "volume_up",
            Self::VolumeDown => "volume_down",
            Self::Action => "action",
            Self::Siri => "siri",
        }
    }

    pub fn from_str(s: &str) -> Option<Self> {
        match s.to_ascii_lowercase().as_str() {
            "home" => Some(Self::Home),
            "lock" => Some(Self::Lock),
            "volume_up" => Some(Self::VolumeUp),
            "volume_down" => Some(Self::VolumeDown),
            "action" => Some(Self::Action),
            "siri" => Some(Self::Siri),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ActionTarget {
    Ref(String),
    Point { x: u16, y: u16 },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ActionCommand {
    Observe,
    Tap {
        target: ActionTarget,
    },
    LongPress {
        target: ActionTarget,
        duration_ms: u32,
    },
    Swipe {
        from_x: u16,
        from_y: u16,
        to_x: u16,
        to_y: u16,
        duration_ms: u32,
    },
    TypeText {
        text: String,
        submit: bool,
    },
    PressButton {
        button: HardwareButton,
    },
    LaunchApp {
        bundle_id: String,
    },
    OpenUrl {
        url: String,
    },
    RunIntent {
        intent_name: String,
        payload_json: String,
    },
    Wait {
        duration_ms: u32,
    },
}

impl ActionCommand {
    pub fn kind_name(&self) -> &'static str {
        match self {
            Self::Observe => "observe",
            Self::Tap { .. } => "tap",
            Self::LongPress { .. } => "long_press",
            Self::Swipe { .. } => "swipe",
            Self::TypeText { .. } => "type_text",
            Self::PressButton { .. } => "press_button",
            Self::LaunchApp { .. } => "launch_app",
            Self::OpenUrl { .. } => "open_url",
            Self::RunIntent { .. } => "run_intent",
            Self::Wait { .. } => "wait",
        }
    }
}

/// Transport capability flags used by the capability negotiator.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct CapabilityFlags {
    pub display_stream: bool,
    pub hid_touch: bool,
    pub ax_tree: bool,
    pub ocr_local: bool,
    pub app_launch: bool,
    pub app_intents: bool,
    pub hardware_buttons: bool,
    pub app_store_safe: bool,
    pub zero_phone_install: bool,
    pub on_device_runtime: bool,
}

impl CapabilityFlags {
    pub fn to_json(&self) -> JsonValue {
        JsonValue::object(vec![
            ("display_stream", JsonValue::Bool(self.display_stream)),
            ("hid_touch", JsonValue::Bool(self.hid_touch)),
            ("ax_tree", JsonValue::Bool(self.ax_tree)),
            ("ocr_local", JsonValue::Bool(self.ocr_local)),
            ("app_launch", JsonValue::Bool(self.app_launch)),
            ("app_intents", JsonValue::Bool(self.app_intents)),
            ("hardware_buttons", JsonValue::Bool(self.hardware_buttons)),
            ("app_store_safe", JsonValue::Bool(self.app_store_safe)),
            ("zero_phone_install", JsonValue::Bool(self.zero_phone_install)),
            ("on_device_runtime", JsonValue::Bool(self.on_device_runtime)),
        ])
    }
}

/// Wire envelope compatible with Vezir's paired Mac/iPhone agent bridge.
#[derive(Debug, Clone, PartialEq)]
pub struct VezirEnvelope {
    pub version: String,
    pub kind: String,
    pub request_id: String,
    pub risk_level: RiskTier,
    pub payload: JsonValue,
}

impl VezirEnvelope {
    pub fn to_json(&self) -> JsonValue {
        JsonValue::object(vec![
            ("version", JsonValue::String(self.version.clone())),
            ("type", JsonValue::String(self.kind.clone())),
            ("id", JsonValue::String(self.request_id.clone())),
            (
                "risk_level",
                JsonValue::String(self.risk_level.as_str().to_string()),
            ),
            ("payload", self.payload.clone()),
        ])
    }
}
