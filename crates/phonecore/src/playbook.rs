//! Self-healing compiled Playbook IR for 0-token deterministic replay.
//!
//! Instead of re-querying a VLM on every repeat navigation step, a Playbook stores
//! semantic anchor preconditions + intent targets + expected postconditions.
//! When all preconditions match, steps run at 0 LLM tokens; if the UI drifts
//! (e.g. a popup or A/B layout), only the drifted transition escalates to VLM recovery.

use crate::json::JsonValue;
use crate::schema::{ActionCommand, ActionTarget, RiskTier, ScreenSnapshot};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PlaybookStep {
    pub id: String,
    pub description: String,
    pub expect_app: Option<String>,
    /// Case-insensitive semantic text anchors that MUST be visible before running.
    pub precondition_anchors: Vec<String>,
    /// Preferred semantic label to click (resolves dynamically even if button moved).
    pub target_label: Option<String>,
    /// Fallback normalized action when semantic resolution isn't applicable.
    pub fallback_action: ActionCommand,
    /// Anchors expected after the step completes (used to verify transition success).
    pub postcondition_anchors: Vec<String>,
    pub max_risk: RiskTier,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Playbook {
    pub name: String,
    pub version: u32,
    pub steps: Vec<PlaybookStep>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum StepMatchOutcome {
    /// Step matched deterministically — execute this resolved action at 0 LLM tokens!
    Deterministic {
        step_id: String,
        resolved_action: ActionCommand,
        matched_ref: Option<String>,
    },
    /// UI drifted from compiled preconditions — escalate ONLY this step to VLM self-healing.
    NeedsVlmRecovery {
        step_id: String,
        missing_anchors: Vec<String>,
        reason: String,
    },
}

impl StepMatchOutcome {
    pub fn to_json(&self) -> JsonValue {
        match self {
            Self::Deterministic {
                step_id,
                resolved_action,
                matched_ref,
            } => {
                let mut entries = vec![
                    ("mode", JsonValue::String("deterministic_zero_token".into())),
                    ("step_id", JsonValue::String(step_id.clone())),
                    ("action", JsonValue::String(resolved_action.kind_name().into())),
                ];
                if let Some(r) = matched_ref {
                    entries.push(("matched_ref", JsonValue::String(r.clone())));
                }
                JsonValue::object(entries)
            }
            Self::NeedsVlmRecovery {
                step_id,
                missing_anchors,
                reason,
            } => JsonValue::object(vec![
                ("mode", JsonValue::String("needs_vlm_recovery".into())),
                ("step_id", JsonValue::String(step_id.clone())),
                (
                    "missing_anchors",
                    JsonValue::Array(
                        missing_anchors
                            .iter()
                            .map(|a| JsonValue::String(a.clone()))
                            .collect(),
                    ),
                ),
                ("reason", JsonValue::String(reason.clone())),
            ]),
        }
    }
}

impl PlaybookStep {
    /// Evaluates whether the current screen matches this step's preconditions and resolves
    /// any semantic `target_label` to the live element's `@ref`.
    pub fn match_against(&self, snapshot: &ScreenSnapshot) -> StepMatchOutcome {
        if let Some(expected_app) = &self.expect_app {
            if snapshot.active_app.as_deref() != Some(expected_app.as_str()) {
                return StepMatchOutcome::NeedsVlmRecovery {
                    step_id: self.id.clone(),
                    missing_anchors: vec![format!("app:{expected_app}")],
                    reason: format!(
                        "Active app mismatch: expected '{}', saw '{:?}'.",
                        expected_app, snapshot.active_app
                    ),
                };
            }
        }

        let mut missing = Vec::new();
        for anchor in &self.precondition_anchors {
            let needle = anchor.to_ascii_lowercase();
            let found = snapshot
                .elements
                .iter()
                .any(|e| e.label.to_ascii_lowercase().contains(&needle));
            if !found {
                missing.push(anchor.clone());
            }
        }

        if !missing.is_empty() {
            return StepMatchOutcome::NeedsVlmRecovery {
                step_id: self.id.clone(),
                missing_anchors: missing,
                reason: "One or more semantic preconditions were not visible on screen.".into(),
            };
        }

        if let Some(target_label) = &self.target_label {
            let needle = target_label.to_ascii_lowercase();
            if let Some(el) = snapshot
                .elements
                .iter()
                .find(|e| e.enabled && e.label.to_ascii_lowercase().contains(&needle))
            {
                let resolved = match &self.fallback_action {
                    ActionCommand::LongPress { duration_ms, .. } => ActionCommand::LongPress {
                        target: ActionTarget::Ref(el.ref_id.clone()),
                        duration_ms: *duration_ms,
                    },
                    _ => ActionCommand::Tap {
                        target: ActionTarget::Ref(el.ref_id.clone()),
                    },
                };
                return StepMatchOutcome::Deterministic {
                    step_id: self.id.clone(),
                    resolved_action: resolved,
                    matched_ref: Some(el.ref_id.clone()),
                };
            }

            return StepMatchOutcome::NeedsVlmRecovery {
                step_id: self.id.clone(),
                missing_anchors: vec![target_label.clone()],
                reason: format!("Target semantic label '{target_label}' not found."),
            };
        }

        StepMatchOutcome::Deterministic {
            step_id: self.id.clone(),
            resolved_action: self.fallback_action.clone(),
            matched_ref: None,
        }
    }

    pub fn verify_postcondition(&self, snapshot: &ScreenSnapshot) -> bool {
        if self.postcondition_anchors.is_empty() {
            return true;
        }
        self.postcondition_anchors.iter().all(|anchor| {
            let needle = anchor.to_ascii_lowercase();
            snapshot
                .elements
                .iter()
                .any(|e| e.label.to_ascii_lowercase().contains(&needle))
        })
    }
}
