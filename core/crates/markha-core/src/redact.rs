//! Credential scrubbing.
//!
//! rclone logs full API URLs, and for Mail.ru those carry a live
//! `access_token`. Every rclone message passes through [`redact`] before it is
//! logged, stored in `skipped.json` or shown to the user.

const SECRET_KEYS: [&str; 8] =
    ["access_token", "refresh_token", "client_secret", "token", "password", "pass", "api_key", "apikey"];

const SEPARATORS: [&str; 3] = ["=", "\":\"", "\": \""];

/// Characters that end a secret value.
fn ends_value(c: char) -> bool {
    matches!(c, '&' | '"' | '\'' | ' ' | ',' | '}' | '\n' | '\t')
}

/// Replace the value after every `key=` / `"key":"` with `REDACTED`.
pub fn redact(s: &str) -> String {
    if !s.contains('=') && !s.contains(':') {
        return s.to_string();
    }
    let mut out = s.to_string();
    for key in SECRET_KEYS {
        for sep in SEPARATORS {
            let needle = format!("{key}{sep}");
            let mut from = 0;
            while let Some(found) = find_ascii_ci(&out[from..], &needle) {
                let value_start = from + found + needle.len();
                let value_len = out[value_start..].find(ends_value).unwrap_or(out.len() - value_start);
                if value_len > 0 && &out[value_start..value_start + value_len] != "REDACTED" {
                    out.replace_range(value_start..value_start + value_len, "REDACTED");
                    from = value_start + "REDACTED".len();
                } else {
                    from = value_start + value_len;
                }
                if from >= out.len() {
                    break;
                }
            }
        }
    }
    out
}

/// Case-insensitive search for an ASCII needle; returns a byte offset that is
/// always a char boundary (the needle is ASCII, so a match starts on one).
fn find_ascii_ci(haystack: &str, needle: &str) -> Option<usize> {
    let h = haystack.as_bytes();
    let n = needle.as_bytes();
    if n.len() > h.len() {
        return None;
    }
    (0..=h.len() - n.len()).find(|&i| h[i..i + n.len()].eq_ignore_ascii_case(n))
}

#[cfg(test)]
mod tests {
    use super::redact;

    #[test]
    fn scrubs_mailru_url_tokens() {
        let line = r#"Post "https://cloud.mail.ru/api/m1/folder?access_token=abc.DEF-123&limit=5": dial tcp"#;
        let out = redact(line);
        assert!(!out.contains("abc.DEF-123"), "{out}");
        assert!(out.contains("access_token=REDACTED&limit=5"), "{out}");
    }

    #[test]
    fn scrubs_json_secrets_case_insensitively() {
        let out = redact(r#"{"Refresh_Token":"r1","client_secret": "s2","name":"ok"}"#);
        assert!(!out.contains("r1") && !out.contains("s2"), "{out}");
        assert!(out.contains(r#""name":"ok""#), "{out}");
    }

    #[test]
    fn is_idempotent_and_leaves_plain_text_alone() {
        let once = redact("token=xyz");
        assert_eq!(redact(&once), once);
        assert_eq!(redact("Copied (new) to: Курсы/план.pdf"), "Copied (new) to: Курсы/план.pdf");
    }
}
