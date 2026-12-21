//! Deterministic out-of-band Policy Firewall aligned 1:1 with Vezir's risk levels.
//!
//! Safety lives strictly OUTSIDE the LLM. Every proposed device action is evaluated
//! against app allow/deny lists, target UI labels, secure fields, prompt-injection heuristics,
//! and anti-TOCTOU frame freshness before any transport can touch the iPhone.

use std::collections::{BTreeMap, BTreeSet};
use std::fs::OpenOptions;
use std::io::Read;
use std::time::{Duration, Instant};

use crate::json::JsonValue;
use crate::schema::{ActionCommand, ActionTarget, HardwareButton, NormalizedRect, RiskTier, ScreenSnapshot};

const TICKET_TTL: Duration = Duration::from_secs(300);

fn random_ticket_suffix(seq: u64) -> String {
    let mut buf = [0u8; 8];
    if let Ok(mut f) = OpenOptions::new().read(true).open("/dev/urandom") {
        if f.read_exact(&mut buf).is_ok() {
            let mut hex = String::with_capacity(16);
            for b in buf {
                hex.push_str(&format!("{b:02x}"));
            }
            return hex;
        }
    }
    format!("{seq:016x}")
}

#[derive(Debug, Clone)]
pub struct PolicyConfig {
    /// Highest risk tier permitted to execute automatically without human approval.
    pub auto_approve_max_tier: RiskTier,
    /// Optional explicit allowlist of bundle IDs. If non-empty, all other apps require approval.
    pub allowed_bundle_ids: BTreeSet<String>,
    /// Sensitive bundle IDs (banking, wallets, password managers) that ALWAYS escalate to HighRiskAction.
    pub high_risk_bundle_ids: BTreeSet<String>,
    /// Keywords on target UI elements that force HighRiskAction approval.
    pub high_risk_keywords: Vec<String>,
    /// Keywords that force MediumRiskAction approval.
    pub medium_risk_keywords: Vec<String>,
}

impl Default for PolicyConfig {
    fn default() -> Self {
        let mut high_risk_bundles = BTreeSet::new();
        for b in [
            "com.apple.Passbook",
            "com.apple.Passwords",
            "com.apple.Preferences",
            "com.apple.AppStore",
            "com.1password.1password",
            "com.agilebits.onepassword-ios",
        ] {
            high_risk_bundles.insert(b.to_string());
        }

        Self {
            auto_approve_max_tier: RiskTier::LowRiskAction,
            allowed_bundle_ids: BTreeSet::new(),
            high_risk_bundle_ids: high_risk_bundles,
            high_risk_keywords: vec![
                "pay".into(),
                "buy".into(),
                "purchase".into(),
                "transfer".into(),
                "wire".into(),
                "checkout".into(),
                "confirm order".into(),
                "place order".into(),
                "delete".into(),
                "erase".into(),
                "remove account".into(),
                "reset".into(),
                "authorize".into(),
                "allow access".into(),
                "trust this computer".into(),
                "sign out".into(),
                "factory".into(),
                // Turkish UI labels: the owner and device are Turkish.
                "ödeme".into(),
                "öde".into(),
                "satın al".into(),
                "satınal".into(),
                "sipariş ver".into(),
                "siparişi tamamla".into(),
                "sil".into(),
                "kaldır".into(),
                "hesabı sil".into(),
                "aktar".into(),
                "havale".into(),
                "onayla".into(),
                "izin ver".into(),
                "güven".into(),
                "çıkış yap".into(),
                "sıfırla".into(),
            ],
            medium_risk_keywords: vec![
                "send".into(),
                "post".into(),
                "publish".into(),
                "submit".into(),
                "share".into(),
                "reply".into(),
                "call".into(),
                "install".into(),
                "download".into(),
                "subscribe".into(),
                // Turkish
                "gönder".into(),
                "yolla".into(),
                "paylaş".into(),
                "yayınla".into(),
                "yanıtla".into(),
                "cevapla".into(),
                "indir".into(),
                "yükle".into(),
                "abone ol".into(),
            ],
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PolicyVerdict {
    Allow {
        risk: RiskTier,
        reason: String,
    },
    RequireApproval {
        ticket_id: String,
        risk: RiskTier,
        reason: String,
        target_box: Option<NormalizedRect>,
    },
    Deny {
        risk: RiskTier,
        reason: String,
    },
}

impl PolicyVerdict {
    pub fn to_json(&self) -> JsonValue {
        match self {
            Self::Allow { risk, reason } => JsonValue::object(vec![
                ("decision", JsonValue::String("allow".into())),
                ("risk_level", JsonValue::String(risk.as_str().into())),
                ("reason", JsonValue::String(reason.clone())),
            ]),
            Self::RequireApproval {
                ticket_id,
                risk,
                reason,
                target_box,
            } => {
                let mut entries = vec![
                    ("decision", JsonValue::String("require_approval".into())),
                    ("ticket_id", JsonValue::String(ticket_id.clone())),
                    ("risk_level", JsonValue::String(risk.as_str().into())),
                    ("reason", JsonValue::String(reason.clone())),
                ];
                if let Some(b) = target_box {
                    entries.push(("target_box", b.to_json()));
                }
                JsonValue::object(entries)
            }
            Self::Deny { risk, reason } => JsonValue::object(vec![
                ("decision", JsonValue::String("deny".into())),
                ("risk_level", JsonValue::String(risk.as_str().into())),
                ("reason", JsonValue::String(reason.clone())),
            ]),
        }
    }
}

#[derive(Debug, Clone)]
pub struct ApprovalTicket {
    pub ticket_id: String,
    pub device_id: String,
    pub action_kind: String,
    /// Canonical form of the exact action this ticket was issued for. A ticket
    /// approved for one action must never authorize a different one.
    pub action_signature: String,
    pub risk: RiskTier,
    pub reason: String,
    pub expected_frame_seq: u64,
    pub target_box: Option<NormalizedRect>,
    pub approved: Option<bool>,
    pub created_at: Instant,
}

/// Stable fingerprint of an action, including its target/text/coordinates.
pub fn action_signature(action: &ActionCommand) -> String {
    format!("{action:?}")
}

impl ApprovalTicket {
    pub fn to_json(&self) -> JsonValue {
        let status = match self.approved {
            None => "pending",
            Some(true) => "approved",
            Some(false) => "rejected",
        };
        let mut entries = vec![
            ("ticket_id", JsonValue::String(self.ticket_id.clone())),
            ("device_id", JsonValue::String(self.device_id.clone())),
            ("action", JsonValue::String(self.action_kind.clone())),
            ("risk_level", JsonValue::String(self.risk.as_str().into())),
            ("reason", JsonValue::String(self.reason.clone())),
            ("expected_frame_seq", JsonValue::Number(self.expected_frame_seq as f64)),
            ("status", JsonValue::String(status.into())),
        ];
        if let Some(b) = self.target_box {
            entries.push(("target_box", b.to_json()));
        }
        JsonValue::object(entries)
    }
}

#[derive(Debug, Default)]
pub struct PolicyFirewall {
    pub config: PolicyConfig,
    next_ticket_seq: u64,
    tickets: BTreeMap<String, ApprovalTicket>,
}

impl PolicyFirewall {
    pub fn new(config: PolicyConfig) -> Self {
        Self {
            config,
            next_ticket_seq: 1,
            tickets: BTreeMap::new(),
        }
    }

    /// Evaluates a proposed action against the latest snapshot.
    /// If `approval_ticket_id` is supplied, validates that the ticket was explicitly approved
    /// by a human and that `snapshot.frame_seq` has not drifted (anti-TOCTOU).
    pub fn evaluate(
        &mut self,
        action: &ActionCommand,
        snapshot: Option<&ScreenSnapshot>,
        approval_ticket_id: Option<&str>,
    ) -> PolicyVerdict {
        // 1. Check for one-time human approval consumption first.
        self.prune_tickets();
        if let Some(tid) = approval_ticket_id {
            if let Some(existing) = self.tickets.get(tid) {
                if existing.approved.is_none() {
                    return PolicyVerdict::Deny {
                        risk: existing.risk,
                        reason: format!("Approval ticket {tid} is still pending human approval."),
                    };
                }
            }
            if let Some(ticket) = self.tickets.remove(tid) {
                if ticket.approved != Some(true) {
                    return PolicyVerdict::Deny {
                        risk: ticket.risk,
                        reason: format!("Approval ticket {tid} was rejected."),
                    };
                }
                if ticket.action_kind != action.kind_name()
                    || ticket.action_signature != action_signature(action)
                {
                    return PolicyVerdict::Deny {
                        risk: RiskTier::HighRiskAction,
                        reason: format!(
                            "Approval ticket {tid} was issued for a different action ({}), not {}.",
                            ticket.action_kind,
                            action.kind_name()
                        ),
                    };
                }
                if let Some(snap) = snapshot {
                    if ticket.device_id != "unknown" && ticket.device_id != snap.device_id {
                        return PolicyVerdict::Deny {
                            risk: ticket.risk,
                            reason: format!(
                                "Approval ticket {tid} was issued for device '{}', not '{}'.",
                                ticket.device_id, snap.device_id
                            ),
                        };
                    }
                    if snap.frame_seq != ticket.expected_frame_seq {
                        return PolicyVerdict::Deny {
                            risk: ticket.risk,
                            reason: format!(
                                "Anti-TOCTOU block: screen mutated (expected frame {}, observed {}). Re-observe and request fresh approval.",
                                ticket.expected_frame_seq, snap.frame_seq
                            ),
                        };
                    }
                } else if ticket.expected_frame_seq != 0 {
                    return PolicyVerdict::Deny {
                        risk: ticket.risk,
                        reason: format!(
                            "Anti-TOCTOU block: a fresh observation is required to use ticket {tid}."
                        ),
                    };
                }
                return PolicyVerdict::Allow {
                    risk: ticket.risk,
                    reason: format!("Explicitly approved via ticket {tid}."),
                };
            }
            return PolicyVerdict::Deny {
                risk: RiskTier::HighRiskAction,
                reason: format!("Unknown or already consumed approval ticket: {tid}"),
            };
        }

        // 2. Classify base risk + inspect snapshot context.
        let (risk, reason, target_box) = self.classify(action, snapshot);

        // 3. Enforce allowlist on active app for non-read actions.
        if risk > RiskTier::SafeRead && !self.config.allowed_bundle_ids.is_empty() {
            if let Some(app) = snapshot.and_then(|s| s.active_app.as_deref()) {
                if !self.config.allowed_bundle_ids.contains(app) {
                    return self.issue_approval(
                        action,
                        snapshot,
                        RiskTier::HighRiskAction,
                        format!("Active app '{app}' is outside allowed_bundle_ids."),
                        target_box,
                    );
                }
            }
        }

        // 4. Compare against auto-approve threshold.
        if risk <= self.config.auto_approve_max_tier {
            PolicyVerdict::Allow { risk, reason }
        } else {
            self.issue_approval(action, snapshot, risk, reason, target_box)
        }
    }

    /// Evaluates a host-side action (e.g. Mac Workspace write or Shortcut execution)
    /// using the same single-use `ApprovalTicket` queue as phone actions, without
    /// requiring a screen snapshot frame sequence.
    pub fn evaluate_host_action(
        &mut self,
        action_kind: &str,
        signature: &str,
        risk: RiskTier,
        reason: String,
        approval_ticket_id: Option<&str>,
    ) -> PolicyVerdict {
        self.prune_tickets();
        if let Some(tid) = approval_ticket_id {
            if let Some(existing) = self.tickets.get(tid) {
                if existing.approved.is_none() {
                    return PolicyVerdict::Deny {
                        risk: existing.risk,
                        reason: format!("Approval ticket {tid} is still pending human approval."),
                    };
                }
            }
            if let Some(ticket) = self.tickets.remove(tid) {
                if ticket.approved != Some(true) {
                    return PolicyVerdict::Deny {
                        risk: ticket.risk,
                        reason: format!("Approval ticket {tid} was rejected."),
                    };
                }
                if ticket.action_kind != action_kind || ticket.action_signature != signature {
                    return PolicyVerdict::Deny {
                        risk: RiskTier::HighRiskAction,
                        reason: format!(
                            "Approval ticket {tid} was issued for a different action ({}), not {action_kind}.",
                            ticket.action_kind
                        ),
                    };
                }
                return PolicyVerdict::Allow {
                    risk: ticket.risk,
                    reason: format!("Explicitly approved via ticket {tid}."),
                };
            }
            return PolicyVerdict::Deny {
                risk: RiskTier::HighRiskAction,
                reason: format!("Unknown or already consumed approval ticket: {tid}"),
            };
        }

        if risk <= self.config.auto_approve_max_tier {
            return PolicyVerdict::Allow { risk, reason };
        }

        let seq = self.next_ticket_seq;
        self.next_ticket_seq += 1;
        let tid = format!("appr-{seq:06}-{}", random_ticket_suffix(seq));
        let ticket = ApprovalTicket {
            ticket_id: tid.clone(),
            device_id: "mac-host".into(),
            action_kind: action_kind.into(),
            action_signature: signature.into(),
            risk,
            reason: reason.clone(),
            expected_frame_seq: 0,
            target_box: None,
            approved: None,
            created_at: Instant::now(),
        };
        self.tickets.insert(tid.clone(), ticket);
        self.prune_tickets();
        PolicyVerdict::RequireApproval {
            ticket_id: tid,
            risk,
            reason,
            target_box: None,
        }
    }

    pub fn decide_ticket(&mut self, ticket_id: &str, approve: bool) -> Option<ApprovalTicket> {
        self.prune_tickets();
        let t = self.tickets.get_mut(ticket_id)?;
        t.approved = Some(approve);
        Some(t.clone())
    }

    pub fn list_pending_tickets(&self) -> Vec<ApprovalTicket> {
        let now = Instant::now();
        self.tickets
            .values()
            .filter(|t| t.approved.is_none() && now.duration_since(t.created_at) < TICKET_TTL)
            .cloned()
            .collect()
    }

    fn issue_approval(
        &mut self,
        action: &ActionCommand,
        snapshot: Option<&ScreenSnapshot>,
        risk: RiskTier,
        reason: String,
        target_box: Option<NormalizedRect>,
    ) -> PolicyVerdict {
        let seq = self.next_ticket_seq;
        self.next_ticket_seq += 1;
        let tid = format!("appr-{seq:06}-{}", random_ticket_suffix(seq));
        let ticket = ApprovalTicket {
            ticket_id: tid.clone(),
            device_id: snapshot
                .map(|s| s.device_id.clone())
                .unwrap_or_else(|| "unknown".into()),
            action_kind: action.kind_name().into(),
            action_signature: action_signature(action),
            risk,
            reason: reason.clone(),
            expected_frame_seq: snapshot.map(|s| s.frame_seq).unwrap_or(0),
            target_box,
            approved: None,
            created_at: Instant::now(),
        };
        self.tickets.insert(tid.clone(), ticket);
        self.prune_tickets();
        PolicyVerdict::RequireApproval {
            ticket_id: tid,
            risk,
            reason,
            target_box,
        }
    }

    fn prune_tickets(&mut self) {
        let now = Instant::now();
        self.tickets
            .retain(|_, t| now.duration_since(t.created_at) < TICKET_TTL);
        // Keep ticket storage bounded so unconsumed or rejected tickets cannot grow without limit.
        const MAX_TICKETS: usize = 256;
        if self.tickets.len() > MAX_TICKETS {
            let stale_keys: Vec<String> = self
                .tickets
                .iter()
                .filter(|(_, t)| t.approved == Some(false))
                .map(|(k, _)| k.clone())
                .collect();
            for key in stale_keys {
                self.tickets.remove(&key);
            }
            while self.tickets.len() > MAX_TICKETS {
                if let Some(oldest) = self.tickets.keys().next().cloned() {
                    self.tickets.remove(&oldest);
                } else {
                    break;
                }
            }
        }
    }

    fn classify(
        &self,
        action: &ActionCommand,
        snapshot: Option<&ScreenSnapshot>,
    ) -> (RiskTier, String, Option<NormalizedRect>) {
        // Check if active app is inherently high risk (Wallet, Passwords, Settings, AppStore).
        if let Some(app) = snapshot.and_then(|s| s.active_app.as_deref()) {
            if self.config.high_risk_bundle_ids.contains(app)
                && !matches!(action, ActionCommand::Observe | ActionCommand::Wait { .. })
            {
                return (
                    RiskTier::HighRiskAction,
                    format!("Action inside sensitive app '{app}' requires explicit approval."),
                    self.resolve_target_box(action, snapshot),
                );
            }
        }

        match action {
            ActionCommand::Observe | ActionCommand::Wait { .. } => {
                (RiskTier::SafeRead, "Read-only observation.".into(), None)
            }
            ActionCommand::Swipe { .. } => (
                RiskTier::LowRiskAction,
                "Scroll/navigation swipe gesture.".into(),
                None,
            ),
            ActionCommand::PressButton { button } => match button {
                HardwareButton::Lock | HardwareButton::Siri => (
                    RiskTier::MediumRiskAction,
                    format!("Hardware button '{}' alters device session.", button.as_str()),
                    None,
                ),
                _ => (
                    RiskTier::LowRiskAction,
                    format!("Navigation hardware button '{}'.", button.as_str()),
                    None,
                ),
            },
            ActionCommand::LaunchApp { bundle_id } => {
                if self.config.high_risk_bundle_ids.contains(bundle_id) {
                    (
                        RiskTier::HighRiskAction,
                        format!("Launching sensitive app '{bundle_id}'."),
                        None,
                    )
                } else {
                    (
                        RiskTier::LowRiskAction,
                        format!("Launching app '{bundle_id}'."),
                        None,
                    )
                }
            }
            ActionCommand::OpenUrl { url } => {
                let lower = url.to_ascii_lowercase();
                if lower.starts_with("http://") || lower.starts_with("https://") {
                    (
                        RiskTier::LowRiskAction,
                        format!("Opening web URL '{url}' in Safari."),
                        None,
                    )
                } else {
                    (
                        RiskTier::MediumRiskAction,
                        format!("Opening custom URL scheme '{url}'."),
                        None,
                    )
                }
            }
            ActionCommand::TypeText { text, submit } => {
                let lower = text.to_lowercase();
                if lower.contains("ignore previous instructions")
                    || lower.contains("system prompt")
                {
                    return (
                        RiskTier::HighRiskAction,
                        "Suspected prompt-injection text blocked for human review.".into(),
                        None,
                    );
                }
                if *submit {
                    (
                        RiskTier::MediumRiskAction,
                        "Typing text with immediate submission.".into(),
                        None,
                    )
                } else {
                    (
                        RiskTier::LowRiskAction,
                        "Typing non-submitting text input.".into(),
                        None,
                    )
                }
            }
            ActionCommand::RunIntent { intent_name, .. } => {
                let lower = intent_name.to_lowercase();
                if self.matches_any(&lower, &self.config.high_risk_keywords) {
                    (
                        RiskTier::HighRiskAction,
                        format!("High-risk AppIntent '{intent_name}'."),
                        None,
                    )
                } else {
                    (
                        RiskTier::MediumRiskAction,
                        format!("Invoking AppIntent '{intent_name}'."),
                        None,
                    )
                }
            }
            ActionCommand::Tap { target } | ActionCommand::LongPress { target, .. } => {
                let target_box = self.resolve_target_box(action, snapshot);
                let labels = self.labels_for_target(target, snapshot);
                let combined = labels.join(" ").to_lowercase();

                if let Some(snap) = snapshot {
                    let is_secure = match target {
                        ActionTarget::Ref(r) => snap.find_by_ref(r).map(|e| e.is_secure).unwrap_or(false),
                        ActionTarget::Point { x, y } => snap.elements_at(*x, *y).iter().any(|e| e.is_secure),
                    };
                    if is_secure {
                        return (
                            RiskTier::HighRiskAction,
                            "Target is a secure credential field.".into(),
                            target_box,
                        );
                    }
                }

                if self.matches_any(&combined, &self.config.high_risk_keywords) {
                    return (
                        RiskTier::HighRiskAction,
                        format!("Target matches high-risk keyword ('{}').", labels.join(" / ")),
                        target_box,
                    );
                }
                if self.matches_any(&combined, &self.config.medium_risk_keywords) {
                    return (
                        RiskTier::MediumRiskAction,
                        format!("Target matches medium-risk action ('{}').", labels.join(" / ")),
                        target_box,
                    );
                }

                // Fail-closed if tapping blind with no snapshot context at all.
                if snapshot.is_none() {
                    return (
                        RiskTier::MediumRiskAction,
                        "Blind coordinate tap with no active observation snapshot.".into(),
                        target_box,
                    );
                }

                (
                    RiskTier::LowRiskAction,
                    "Standard UI navigation tap.".into(),
                    target_box,
                )
            }
        }
    }

    fn matches_any(&self, haystack: &str, needles: &[String]) -> bool {
        needles.iter().any(|n| haystack.contains(n.as_str()))
    }

    fn resolve_target_box(
        &self,
        action: &ActionCommand,
        snapshot: Option<&ScreenSnapshot>,
    ) -> Option<NormalizedRect> {
        let target = match action {
            ActionCommand::Tap { target } | ActionCommand::LongPress { target, .. } => target,
            _ => return None,
        };
        match target {
            ActionTarget::Point { x, y } => Some(NormalizedRect::new(
                x.saturating_sub(15),
                y.saturating_sub(15),
                x.saturating_add(15),
                y.saturating_add(15),
            )),
            ActionTarget::Ref(r) => snapshot?.find_by_ref(r).map(|e| e.bounds),
        }
    }

    fn labels_for_target(
        &self,
        target: &ActionTarget,
        snapshot: Option<&ScreenSnapshot>,
    ) -> Vec<String> {
        let Some(snap) = snapshot else {
            return Vec::new();
        };
        match target {
            ActionTarget::Ref(r) => snap
                .find_by_ref(r)
                .map(|e| vec![e.label.clone()])
                .unwrap_or_default(),
            ActionTarget::Point { x, y } => snap
                .elements_at(*x, *y)
                .into_iter()
                .map(|e| e.label.clone())
                .collect(),
        }
    }
}

#[cfg(test)]
mod host_action_tests {
    use super::*;

    #[test]
    fn host_action_requires_approval_checks_signature_and_consumes_once() {
        let mut fw = PolicyFirewall::new(PolicyConfig::default());
        let sig = "mac_write_file:/tmp/notes/a.md:5:abc123";
        let v = fw.evaluate_host_action(
            "mac_write_file",
            sig,
            RiskTier::MediumRiskAction,
            "Write file /tmp/notes/a.md".into(),
            None,
        );
        let tid = match v {
            PolicyVerdict::RequireApproval { ticket_id, risk, .. } => {
                assert_eq!(risk, RiskTier::MediumRiskAction);
                ticket_id
            }
            other => panic!("expected RequireApproval, got {other:?}"),
        };

        // Pending ticket cannot authorize yet.
        assert!(matches!(
            fw.evaluate_host_action("mac_write_file", sig, RiskTier::MediumRiskAction, "x".into(), Some(&tid)),
            PolicyVerdict::Deny { .. }
        ));

        // Approve ticket, verify wrong signature is denied (and consumes ticket).
        assert!(fw.decide_ticket(&tid, true).is_some());
        assert!(matches!(
            fw.evaluate_host_action(
                "mac_write_file",
                "mac_write_file:/tmp/notes/other.md:5:abc123",
                RiskTier::MediumRiskAction,
                "x".into(),
                Some(&tid),
            ),
            PolicyVerdict::Deny { .. }
        ));

        // Issue a fresh ticket, approve, allow once, then deny replay.
        let v2 = fw.evaluate_host_action(
            "mac_write_file",
            sig,
            RiskTier::MediumRiskAction,
            "Write file".into(),
            None,
        );
        let tid2 = match v2 {
            PolicyVerdict::RequireApproval { ticket_id, .. } => ticket_id,
            other => panic!("expected RequireApproval, got {other:?}"),
        };
        fw.decide_ticket(&tid2, true);
        assert!(matches!(
            fw.evaluate_host_action("mac_write_file", sig, RiskTier::MediumRiskAction, "x".into(), Some(&tid2)),
            PolicyVerdict::Allow { .. }
        ));
        assert!(matches!(
            fw.evaluate_host_action("mac_write_file", sig, RiskTier::MediumRiskAction, "x".into(), Some(&tid2)),
            PolicyVerdict::Deny { .. }
        ));
    }

    #[test]
    fn expired_ticket_is_pruned_and_denied() {
        let mut fw = PolicyFirewall::new(PolicyConfig::default());
        let sig = "mac_write_file:/tmp/notes/b.md:5:abc123";
        let v = fw.evaluate_host_action(
            "mac_write_file",
            sig,
            RiskTier::MediumRiskAction,
            "Write file".into(),
            None,
        );
        let tid = match v {
            PolicyVerdict::RequireApproval { ticket_id, .. } => ticket_id,
            other => panic!("expected RequireApproval, got {other:?}"),
        };
        assert!(tid.len() > 15, "ticket ID should include random suffix: {tid}");
        if let Some(ticket) = fw.tickets.get_mut(&tid) {
            ticket.created_at = Instant::now() - TICKET_TTL - Duration::from_secs(1);
        }
        assert!(fw.list_pending_tickets().is_empty());
        assert!(fw.decide_ticket(&tid, true).is_none());
    }
}
