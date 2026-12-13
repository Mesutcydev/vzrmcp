#ifndef PHONECORE_H
#define PHONECORE_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Redacts OTPs, payment cards, API keys, and emails locally before LLM transmission.
/// Caller MUST free the returned UTF-8 JSON string using `phoneloom_free_string`.
char *phoneloom_redact_text(const char *input_utf8);

/// Evaluates an action JSON payload against the deterministic 4-tier Policy Firewall.
/// Input JSON: {"action": "tap"|"type_text"|"launch_app"|"swipe"|"observe", "label": "...", "active_app": "...", "is_secure": false, "submit": false}
/// Returns JSON verdict: {"decision":"allow"|"require_approval"|"deny","risk_level":"...","reason":"..."}
/// Caller MUST free the returned string using `phoneloom_free_string`.
char *phoneloom_evaluate_action(const char *request_json_utf8);

/// Computes a 4x8 tile perceptual fingerprint from an 8-bit grayscale buffer.
/// Caller MUST free the returned string using `phoneloom_free_string`.
char *phoneloom_tile_fingerprint(const uint8_t *luma_ptr, size_t width, size_t height, uint8_t ignore_status_bar);

/// Frees a C string previously returned by any `phoneloom_*` function.
void phoneloom_free_string(char *ptr);

#ifdef __cplusplus
}
#endif

#endif /* PHONECORE_H */
