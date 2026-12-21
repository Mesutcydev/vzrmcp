//! Local PII & secret redaction pass that executes BEFORE any snapshot or text
//! ever leaves the device/host to an external LLM.

use crate::schema::{NormalizedRect, RedactionRegion, ScreenSnapshot};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RedactionResult {
    pub redacted_text: String,
    pub kinds: Vec<String>,
}

/// Redacts sensitive text tokens (OTP/2FA codes, Luhn-valid payment cards, API keys,
/// bearer tokens, emails) locally without external regex crate dependencies.
pub fn redact_text(input: &str) -> RedactionResult {
    let mut text = input.to_string();
    let mut kinds = Vec::new();

    if let Some((next, hit)) = redact_api_keys(&text) {
        if hit {
            text = next;
            push_unique(&mut kinds, "api_secret");
        }
    }

    if let Some((next, hit)) = redact_payment_cards(&text) {
        if hit {
            text = next;
            push_unique(&mut kinds, "payment_card");
        }
    }

    if let Some((next, hit)) = redact_otp_codes(&text) {
        if hit {
            text = next;
            push_unique(&mut kinds, "otp_code");
        }
    }

    if let Some((next, hit)) = redact_emails(&text) {
        if hit {
            text = next;
            push_unique(&mut kinds, "email");
        }
    }

    RedactionResult {
        redacted_text: text,
        kinds,
    }
}

/// Scrubs sensitive labels/values inside a `ScreenSnapshot` in-place and records exact
/// normalized bounding boxes so the frame renderer can paint solid black masks over pixels.
pub fn redact_snapshot(snapshot: &mut ScreenSnapshot, mask_top_banner: bool) {
    for el in &mut snapshot.elements {
        // Mask secure text inputs unconditionally.
        if el.is_secure
            || el.role.eq_ignore_ascii_case("secure_text_field")
            || contains_password_hint(&el.label)
        {
            if el.value.is_some() {
                el.value = Some("[REDACTED:SECRET]".to_string());
            }
            snapshot.redactions.push(RedactionRegion {
                kind: "secure_field".to_string(),
                bounds: el.bounds,
            });
            continue;
        }

        // Mask incoming top notification banners (y1 < 130) when enabled.
        if mask_top_banner && el.bounds.y2 <= 145 && el.bounds.y1 >= 35 {
            let lower = el.label.to_ascii_lowercase();
            if lower.contains("code")
                || lower.contains("verification")
                || lower.contains("messages")
                || lower.contains("whatsapp")
                || lower.contains("bank")
            {
                el.label = "[REDACTED:NOTIFICATION_BANNER]".to_string();
                snapshot.redactions.push(RedactionRegion {
                    kind: "notification_banner".to_string(),
                    bounds: el.bounds,
                });
                continue;
            }
        }

        let label_res = redact_text(&el.label);
        if !label_res.kinds.is_empty() {
            el.label = label_res.redacted_text;
            for k in label_res.kinds {
                snapshot.redactions.push(RedactionRegion {
                    kind: k,
                    bounds: el.bounds,
                });
            }
        }

        if let Some(val) = &el.value {
            let val_res = redact_text(val);
            if !val_res.kinds.is_empty() {
                el.value = Some(val_res.redacted_text);
                for k in val_res.kinds {
                    snapshot.redactions.push(RedactionRegion {
                        kind: k,
                        bounds: el.bounds,
                    });
                }
            }
        }
    }

    // Also add a protective box for the iOS status bar banner zone if a banner was caught.
    if snapshot.redactions.iter().any(|r| r.kind == "notification_banner") {
        snapshot.redactions.push(RedactionRegion {
            kind: "banner_zone".to_string(),
            bounds: NormalizedRect::new(20, 35, 980, 145),
        });
    }
}

fn push_unique(vec: &mut Vec<String>, item: &str) {
    if !vec.iter().any(|v| v == item) {
        vec.push(item.to_string());
    }
}

fn contains_password_hint(label: &str) -> bool {
    let l = label.to_ascii_lowercase();
    l.contains("password") || l.contains("passcode") || l.contains("pin code") || l.contains("cvv")
}

fn redact_api_keys(input: &str) -> Option<(String, bool)> {
    const PREFIXES: &[&str] = &[
        "sk-",
        "ghp_",
        "github_pat_",
        "xoxb-",
        "AIza",
        "AKIA",
        "vz_",
        "vzc_",
        "vzp_",
        "vz-",
    ];
    let mut out = String::with_capacity(input.len());
    let mut hit = false;
    let bytes = input.as_bytes();
    let mut i = 0;

    while i < bytes.len() {
        let rest = &input[i..];
        let matched = PREFIXES.iter().find(|p| rest.starts_with(*p));
        if let Some(prefix) = matched {
            let mut end = i + prefix.len();
            while end < bytes.len()
                && (bytes[end].is_ascii_alphanumeric() || matches!(bytes[end], b'_' | b'-'))
            {
                end += 1;
            }
            if end - i >= 14 {
                out.push_str("[REDACTED:API_SECRET]");
                i = end;
                hit = true;
                continue;
            }
        }
        let ch = rest.chars().next()?;
        out.push(ch);
        i += ch.len_utf8();
    }
    Some((out, hit))
}

fn redact_payment_cards(input: &str) -> Option<(String, bool)> {
    let chars: Vec<char> = input.chars().collect();
    let mut out = String::with_capacity(input.len());
    let mut i = 0;
    let mut hit = false;

    while i < chars.len() {
        if chars[i].is_ascii_digit() {
            let mut j = i;
            let mut digits = Vec::new();
            while j < chars.len() && (chars[j].is_ascii_digit() || chars[j] == ' ' || chars[j] == '-')
            {
                if chars[j].is_ascii_digit() {
                    digits.push((chars[j] as u8) - b'0');
                }
                j += 1;
            }
            // Trim trailing spaces/dashes from span
            while j > i && !chars[j - 1].is_ascii_digit() {
                j -= 1;
            }
            if (13..=19).contains(&digits.len()) && luhn_valid(&digits) {
                out.push_str("[REDACTED:CARD]");
                i = j;
                hit = true;
                continue;
            }
        }
        out.push(chars[i]);
        i += 1;
    }
    Some((out, hit))
}

fn luhn_valid(digits: &[u8]) -> bool {
    let mut sum = 0u32;
    let mut double = false;
    for &d in digits.iter().rev() {
        let mut val = d as u32;
        if double {
            val *= 2;
            if val > 9 {
                val -= 9;
            }
        }
        sum += val;
        double = !double;
    }
    sum % 10 == 0
}

fn redact_otp_codes(input: &str) -> Option<(String, bool)> {
    let lower = input.to_ascii_lowercase();
    let has_otp_context = lower.contains("code")
        || lower.contains("otp")
        || lower.contains("verify")
        || lower.contains("verification")
        || lower.contains("one-time")
        || lower.contains("passcode")
        || lower.contains("2fa")
        || lower.contains("security");

    if !has_otp_context {
        return Some((input.to_string(), false));
    }

    let chars: Vec<char> = input.chars().collect();
    let mut out = String::with_capacity(input.len());
    let mut i = 0;
    let mut hit = false;

    while i < chars.len() {
        if chars[i].is_ascii_digit() {
            let prev_ok = i == 0 || !chars[i - 1].is_ascii_alphanumeric();
            let mut j = i;
            let mut digit_count = 0;
            while j < chars.len() && (chars[j].is_ascii_digit() || chars[j] == '-') {
                if chars[j].is_ascii_digit() {
                    digit_count += 1;
                }
                j += 1;
            }
            while j > i && chars[j - 1] == '-' {
                j -= 1;
            }
            let next_ok = j == chars.len() || !chars[j].is_ascii_alphanumeric();
            if prev_ok && next_ok && (4..=8).contains(&digit_count) {
                out.push_str("[REDACTED:OTP]");
                i = j;
                hit = true;
                continue;
            }
        }
        out.push(chars[i]);
        i += 1;
    }
    Some((out, hit))
}

fn redact_emails(input: &str) -> Option<(String, bool)> {
    let mut out = String::with_capacity(input.len());
    let mut hit = false;
    let mut i = 0;
    let bytes = input.as_bytes();

    while i < bytes.len() {
        if is_email_char(bytes[i]) {
            let start = i;
            while i < bytes.len() && (is_email_char(bytes[i]) || bytes[i] == b'@') {
                i += 1;
            }
            let token = &input[start..i];
            if let Some(at) = token.find('@') {
                let local = &token[..at];
                let domain = &token[at + 1..];
                if !local.is_empty() && domain.contains('.') && !domain.ends_with('.') && !domain.starts_with('.') {
                    out.push_str("[REDACTED:EMAIL]");
                    hit = true;
                    continue;
                }
            }
            out.push_str(token);
        } else {
            let ch = input[i..].chars().next()?;
            out.push(ch);
            i += ch.len_utf8();
        }
    }
    Some((out, hit))
}

fn is_email_char(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'%' | b'+' | b'-')
}
