//! C-ABI FFI surface for embedding `phonecore` inside iOS & macOS Swift targets.

use std::ffi::{CStr, CString};
use std::os::raw::c_char;

use phonecore::json::{self, JsonValue};
use phonecore::policy::{PolicyConfig, PolicyFirewall};
use phonecore::redactor;
use phonecore::schema::{
    ActionCommand, ActionTarget, ElementSource, NormalizedRect, ScreenSnapshot, UiElement,
};
use phonecore::tile_hash::TileGridHash;

fn to_c_string(s: String) -> *mut c_char {
    let safe = s.replace('\0', "");
    CString::new(safe)
        .map(|c| c.into_raw())
        .unwrap_or(std::ptr::null_mut())
}

#[no_mangle]
pub extern "C" fn phoneloom_redact_text(input_utf8: *const c_char) -> *mut c_char {
    if input_utf8.is_null() {
        return std::ptr::null_mut();
    }
    let raw = unsafe { CStr::from_ptr(input_utf8) };
    let Ok(text) = raw.to_str() else {
        return std::ptr::null_mut();
    };
    let result = redactor::redact_text(text);
    let payload = JsonValue::object(vec![
        ("redacted_text", JsonValue::String(result.redacted_text)),
        (
            "kinds",
            JsonValue::Array(result.kinds.into_iter().map(JsonValue::String).collect()),
        ),
    ]);
    to_c_string(payload.to_json_string())
}

#[no_mangle]
pub extern "C" fn phoneloom_evaluate_action(request_json_utf8: *const c_char) -> *mut c_char {
    if request_json_utf8.is_null() {
        return std::ptr::null_mut();
    }
    let raw = unsafe { CStr::from_ptr(request_json_utf8) };
    let Ok(text) = raw.to_str() else {
        return std::ptr::null_mut();
    };
    let Ok(req) = json::parse(text) else {
        let err = JsonValue::object(vec![
            ("decision", JsonValue::String("deny".into())),
            ("risk_level", JsonValue::String("HIGH_RISK_ACTION".into())),
            ("reason", JsonValue::String("Malformed JSON request.".into())),
        ]);
        return to_c_string(err.to_json_string());
    };

    let action_name = req.get("action").and_then(|v| v.as_str()).unwrap_or("tap");
    let label = req.get("label").and_then(|v| v.as_str()).unwrap_or("");
    let active_app = req
        .get("active_app")
        .and_then(|v| v.as_str())
        .map(|s| s.to_string());
    let is_secure = req.get("is_secure").and_then(|v| v.as_bool()).unwrap_or(false);
    let submit = req.get("submit").and_then(|v| v.as_bool()).unwrap_or(false);

    let snap = ScreenSnapshot {
        version: "1.0".into(),
        device_id: "on-device".into(),
        transport: "loopback_coredevice".into(),
        frame_seq: 1,
        screen_hash: "tile4x8:0".into(),
        changed_tiles: vec![],
        active_app: active_app.clone(),
        elements: vec![UiElement {
            ref_id: "e1".into(),
            role: if is_secure { "secure_text_field" } else { "button" }.into(),
            label: label.into(),
            value: None,
            bounds: NormalizedRect::new(100, 100, 900, 200),
            source: ElementSource::Ocr,
            is_secure,
            enabled: true,
        }],
        redactions: vec![],
        screenshot_b64: None,
    };

    let cmd = match action_name {
        "observe" => ActionCommand::Observe,
        "swipe" => ActionCommand::Swipe {
            from_x: 500,
            from_y: 700,
            to_x: 500,
            to_y: 300,
            duration_ms: 250,
        },
        "type_text" => ActionCommand::TypeText {
            text: label.into(),
            submit,
        },
        "launch_app" => ActionCommand::LaunchApp {
            bundle_id: active_app.unwrap_or_default(),
        },
        _ => ActionCommand::Tap {
            target: ActionTarget::Ref("e1".into()),
        },
    };

    let mut fw = PolicyFirewall::new(PolicyConfig::default());
    let verdict = fw.evaluate(&cmd, Some(&snap), None);
    to_c_string(verdict.to_json().to_json_string())
}

#[no_mangle]
pub extern "C" fn phoneloom_tile_fingerprint(
    luma_ptr: *const u8,
    width: usize,
    height: usize,
    ignore_status_bar: u8,
) -> *mut c_char {
    if luma_ptr.is_null() || width == 0 || height == 0 {
        return std::ptr::null_mut();
    }
    let Some(len) = width.checked_mul(height) else {
        return std::ptr::null_mut();
    };
    let slice = unsafe { std::slice::from_raw_parts(luma_ptr, len) };
    let Some(grid) = TileGridHash::from_luma(width, height, slice) else {
        return std::ptr::null_mut();
    };
    to_c_string(grid.compact_fingerprint(ignore_status_bar != 0))
}

#[no_mangle]
pub extern "C" fn phoneloom_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        unsafe {
            let _ = CString::from_raw(ptr);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ffi_redact_and_policy_roundtrip() {
        let input = CString::new("OTP code is 991234").unwrap();
        let out_ptr = phoneloom_redact_text(input.as_ptr());
        assert!(!out_ptr.is_null());
        let out_str = unsafe { CStr::from_ptr(out_ptr).to_str().unwrap().to_string() };
        phoneloom_free_string(out_ptr);
        assert!(out_str.contains("[REDACTED:OTP]"));

        let req = CString::new(r#"{"action":"tap","label":"Pay $19.99"}"#).unwrap();
        let verdict_ptr = phoneloom_evaluate_action(req.as_ptr());
        let verdict_str = unsafe { CStr::from_ptr(verdict_ptr).to_str().unwrap().to_string() };
        phoneloom_free_string(verdict_ptr);
        assert!(verdict_str.contains("require_approval"));
        assert!(verdict_str.contains("HIGH_RISK_ACTION"));
    }
}
