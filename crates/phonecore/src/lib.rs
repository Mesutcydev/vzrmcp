//! vzrmcp Core (`phonecore`)
//!
//! Zero-dependency, clean-room Rust engine powering both:
//! - On-device iOS self-control (compiled via `phonecore-ffi` -> XCFramework)
//! - Host Mac / Linux / Web / Server multi-transport control (`phoned`)

pub mod json;
pub mod playbook;
pub mod policy;
pub mod redactor;
pub mod schema;
pub mod tile_hash;
pub mod transport;

#[cfg(test)]
mod tests {
    use super::*;
    use playbook::{PlaybookStep, StepMatchOutcome};
    use policy::{PolicyConfig, PolicyFirewall, PolicyVerdict};
    use schema::{
        ActionCommand, ActionTarget, CapabilityFlags, ElementSource, NormalizedRect, RiskTier,
        ScreenSnapshot, UiElement,
    };
    use tile_hash::TileGridHash;
    use transport::{negotiate_best_transport, DeviceDescriptor, FrameSlot, NegotiationProfile};

    fn sample_snapshot(frame_seq: u64) -> ScreenSnapshot {
        ScreenSnapshot {
            version: "1.0".into(),
            device_id: "iphone-pro".into(),
            transport: "coredevice_hid".into(),
            frame_seq,
            screen_hash: "tile4x8:0000000000000000".into(),
            changed_tiles: vec![],
            active_app: Some("com.example.shop".into()),
            elements: vec![
                UiElement {
                    ref_id: "e1".into(),
                    role: "button".into(),
                    label: "Search Products".into(),
                    value: None,
                    bounds: NormalizedRect::new(40, 120, 960, 180),
                    source: ElementSource::Accessibility,
                    is_secure: false,
                    enabled: true,
                },
                UiElement {
                    ref_id: "e2".into(),
                    role: "button".into(),
                    label: "Pay $49.99 Now".into(),
                    value: None,
                    bounds: NormalizedRect::new(80, 820, 920, 900),
                    source: ElementSource::Accessibility,
                    is_secure: false,
                    enabled: true,
                },
                UiElement {
                    ref_id: "e3".into(),
                    role: "secure_text_field".into(),
                    label: "Account Password".into(),
                    value: Some("hunter2-secret".into()),
                    bounds: NormalizedRect::new(80, 420, 920, 480),
                    source: ElementSource::Accessibility,
                    is_secure: true,
                    enabled: true,
                },
            ],
            redactions: vec![],
            screenshot_b64: None,
        }
    }

    #[test]
    fn json_roundtrip_and_unicode() {
        let raw = r#"{"ok":true,"n":42,"arr":[1,2.5,"hi\n\"there\""],"null":null}"#;
        let parsed = json::parse(raw).expect("parse ok");
        assert_eq!(parsed.get("ok").and_then(|v| v.as_bool()), Some(true));
        assert_eq!(parsed.get("n").and_then(|v| v.as_u64()), Some(42));
        let serialized = parsed.to_json_string();
        let reparsed = json::parse(&serialized).expect("reparse ok");
        assert_eq!(parsed, reparsed);
    }

    #[test]
    fn tile_hash_ignores_status_bar_but_catches_content_change() {
        let w = 128;
        let h = 256;
        let mut frame_a = vec![40u8; w * h];
        for y in 0..h {
            for x in 0..w {
                frame_a[y * w + x] = ((x * 3 + y * 5) % 251) as u8;
            }
        }
        let mut frame_b = frame_a.clone();
        // Modify ONLY top status bar (row 0 -> y in 0..32)
        for y in 0..24 {
            for x in 0..w {
                frame_b[y * w + x] = 255 - frame_b[y * w + x];
            }
        }
        let ha = TileGridHash::from_luma(w, h, &frame_a).unwrap();
        let hb = TileGridHash::from_luma(w, h, &frame_b).unwrap();
        assert!(ha.diff(&hb, 4, true).is_empty(), "status bar noise must be ignored");
        assert!(!ha.diff(&hb, 4, false).is_empty(), "status bar change visible when unmasked");

        // Now modify center region (row 4, col 2)
        let mut frame_c = frame_a.clone();
        for y in 128..160 {
            for x in 64..96 {
                frame_c[y * w + x] = 255 - frame_c[y * w + x];
            }
        }
        let hc = TileGridHash::from_luma(w, h, &frame_c).unwrap();
        let diff = ha.diff(&hc, 4, true);
        assert!(diff.contains(&(4 * 4 + 2)));
        assert!(!ha.target_region_stable(&hc, NormalizedRect::new(500, 500, 700, 620), 4));
    }

    #[test]
    fn redactor_masks_otp_cards_keys_and_secure_fields() {
        let r1 = redactor::redact_text("Your verification code is 482910 for login.");
        assert_eq!(r1.redacted_text, "Your verification code is [REDACTED:OTP] for login.");

        let r2 = redactor::redact_text("Card 4532-0151-1283-0366 and key sk-proj1234567890abcdef");
        assert!(r2.redacted_text.contains("[REDACTED:CARD]"));
        assert!(r2.redacted_text.contains("[REDACTED:API_SECRET]"));

        let mut snap = sample_snapshot(1);
        redactor::redact_snapshot(&mut snap, true);
        assert_eq!(snap.elements[2].value.as_deref(), Some("[REDACTED:SECRET]"));
        assert!(!snap.redactions.is_empty());
    }

    #[test]
    fn policy_firewall_gates_payments_and_enforces_anti_toctou() {
        let mut fw = PolicyFirewall::new(PolicyConfig::default());
        let snap1 = sample_snapshot(10);

        // Low-risk navigation tap is auto-allowed
        let v_ok = fw.evaluate(
            &ActionCommand::Tap {
                target: ActionTarget::Ref("e1".into()),
            },
            Some(&snap1),
            None,
        );
        assert!(matches!(v_ok, PolicyVerdict::Allow { risk: RiskTier::LowRiskAction, .. }));

        // High-risk payment tap requires explicit approval
        let v_pay = fw.evaluate(
            &ActionCommand::Tap {
                target: ActionTarget::Ref("e2".into()),
            },
            Some(&snap1),
            None,
        );
        let ticket_id = match v_pay {
            PolicyVerdict::RequireApproval {
                ticket_id,
                risk: RiskTier::HighRiskAction,
                ..
            } => ticket_id,
            other => panic!("expected high-risk approval, got {other:?}"),
        };

        fw.decide_ticket(&ticket_id, true);

        // If screen mutated before tap (frame 11 != frame 10), anti-TOCTOU denies!
        let snap2 = sample_snapshot(11);
        let v_stale = fw.evaluate(
            &ActionCommand::Tap {
                target: ActionTarget::Ref("e2".into()),
            },
            Some(&snap2),
            Some(&ticket_id),
        );
        assert!(matches!(v_stale, PolicyVerdict::Deny { .. }));
    }

    #[test]
    fn turkish_high_risk_labels_require_approval() {
        let mut snap = sample_snapshot(20);
        snap.elements[1].label = "Ödeme Yap".into();
        let mut fw = PolicyFirewall::new(PolicyConfig::default());
        let v = fw.evaluate(
            &ActionCommand::Tap {
                target: ActionTarget::Ref("e2".into()),
            },
            Some(&snap),
            None,
        );
        assert!(
            matches!(v, PolicyVerdict::RequireApproval { risk: RiskTier::HighRiskAction, .. }),
            "expected Turkish payment label to require high-risk approval, got {v:?}"
        );
    }

    #[test]
    fn playbook_replays_zero_token_and_flags_drift() {
        let step = PlaybookStep {
            id: "s1".into(),
            description: "Tap Search".into(),
            expect_app: Some("com.example.shop".into()),
            precondition_anchors: vec!["Search Products".into()],
            target_label: Some("Search Products".into()),
            fallback_action: ActionCommand::Tap {
                target: ActionTarget::Point { x: 500, y: 150 },
            },
            postcondition_anchors: vec!["Results".into()],
            max_risk: RiskTier::LowRiskAction,
        };

        let snap = sample_snapshot(5);
        let matched = step.match_against(&snap);
        assert!(matches!(
            matched,
            StepMatchOutcome::Deterministic {
                matched_ref: Some(ref r),
                ..
            } if r == "e1"
        ));

        let mut drifted = sample_snapshot(6);
        drifted.elements.clear();
        assert!(matches!(
            step.match_against(&drifted),
            StepMatchOutcome::NeedsVlmRecovery { .. }
        ));
    }

    #[test]
    fn negotiator_respects_app_store_safe_profile_and_frame_slot_drops_stale() {
        let devices = vec![
            DeviceDescriptor {
                device_id: "d1".into(),
                name: "CoreDevice iPhone".into(),
                transport_name: "coredevice".into(),
                os_version: "27.2".into(),
                capabilities: CapabilityFlags {
                    display_stream: true,
                    hid_touch: true,
                    app_store_safe: false,
                    zero_phone_install: true,
                    ..Default::default()
                },
                connected: true,
            },
            DeviceDescriptor {
                device_id: "d2".into(),
                name: "Vezir AppIntents + ReplayKit".into(),
                transport_name: "appintents_replaykit".into(),
                os_version: "27.2".into(),
                capabilities: CapabilityFlags {
                    app_intents: true,
                    ocr_local: true,
                    app_store_safe: true,
                    ..Default::default()
                },
                connected: true,
            },
        ];

        assert_eq!(negotiate_best_transport(&devices, NegotiationProfile::BestFidelity), Some(0));
        assert_eq!(negotiate_best_transport(&devices, NegotiationProfile::AppStoreSafeOnly), Some(1));

        let slot = FrameSlot::new();
        let v1 = slot.publish(sample_snapshot(1));
        let v2 = slot.publish(sample_snapshot(2));
        assert_eq!(v1, 1);
        assert_eq!(v2, 2);
        let (latest_v, latest_snap) = slot.latest_if_newer(v1).unwrap();
        assert_eq!(latest_v, 2);
        assert_eq!(latest_snap.frame_seq, 2);
        assert!(slot.latest_if_newer(v2).is_none());
        slot.clear();
        assert!(slot.latest().is_none());
    }

    #[test]
    fn json_parses_large_base64_string_in_linear_time() {
        let big = "A".repeat(256 * 1024);
        let raw = format!(r#"{{"screenshot_b64":"{big}","label":"İstanbul ✓"}}"#);
        let t0 = std::time::Instant::now();
        let parsed = json::parse(&raw).expect("large json parses");
        assert!(t0.elapsed() < std::time::Duration::from_secs(1), "O(N^2) regression detected");
        assert_eq!(
            parsed.get("screenshot_b64").and_then(|v| v.as_str()).map(|s| s.len()),
            Some(256 * 1024)
        );
        assert_eq!(parsed.get("label").and_then(|v| v.as_str()), Some("İstanbul ✓"));
    }

    #[test]
    fn premature_retry_does_not_destroy_pending_approval_ticket() {
        let mut fw = PolicyFirewall::new(PolicyConfig::default());
        let snap = sample_snapshot(10);
        let pay = ActionCommand::Tap {
            target: ActionTarget::Ref("e3".into()),
        };
        let tid = match fw.evaluate(&pay, Some(&snap), None) {
            PolicyVerdict::RequireApproval { ticket_id, .. } => ticket_id,
            other => panic!("expected approval, got {other:?}"),
        };
        // Retrying before human approval must deny WITHOUT deleting the ticket.
        assert!(matches!(
            fw.evaluate(&pay, Some(&snap), Some(&tid)),
            PolicyVerdict::Deny { .. }
        ));
        assert_eq!(fw.list_pending_tickets().len(), 1);
        // Human approves afterwards -> action now succeeds.
        assert!(fw.decide_ticket(&tid, true).is_some());
        assert!(matches!(
            fw.evaluate(&pay, Some(&snap), Some(&tid)),
            PolicyVerdict::Allow { .. }
        ));
    }
}
