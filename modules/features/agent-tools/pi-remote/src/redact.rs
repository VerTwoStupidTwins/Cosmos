//! Secrets out of whatever leaves the host. Configs and logs are read for diagnosis, but what the agent reads goes to
//! the model and, through the owner's chat, off the homelab: passwords, tokens and keys are replaced with [redacted]
//! first. It errs towards hiding: a setting that only looks like a secret is hidden too.

use std::sync::LazyLock;

use regex::{Captures, Regex};

const HIDDEN: &str = "[redacted]";

static PRIVATE_KEY: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?s)-----BEGIN [A-Z0-9 ]*PRIVATE KEY( BLOCK)?-----.*?(-----END [A-Z0-9 ]*PRIVATE KEY( BLOCK)?-----|\z)")
        .unwrap()
});

/// Tokens recognisable by their own shape, wherever they appear.
static TOKEN: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(concat!(
        r"\bAGE-SECRET-KEY-1[0-9A-Z]+",
        r"|\b(?:sk|rk)-[A-Za-z0-9_\-]{20,}",
        r"|\bgh[pousr]_[A-Za-z0-9]{20,}",
        r"|\bglpat-[A-Za-z0-9_\-]{16,}",
        r"|\bxox[abposr]-[A-Za-z0-9\-]{10,}",
        r"|\btskey-[A-Za-z0-9\-]{10,}",
        // JSON web tokens: three base64url parts, the first a JSON header.
        r"|\beyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}",
    ))
    .unwrap()
});

/// A password inside a URL: scheme://user:password@host.
static URL_PASSWORD: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)\b([a-z][a-z0-9+.\-]*://[^/\s:@]+):[^@\s/]+@").unwrap());

/// What a secret setting is called: the part of a name that gives it away.
const SECRET_NAME: &str = r"(?:passw(?:or)?d|passphrase|secret|token|api[_\-]?key|apikey|access[_\-]?key|private[_\-]?key|privkey|credential|auth[_\-]?key|salt|psk|session[_\-]?key|encryption[_\-]?key|signing[_\-]?key|bearer)";

/// name = value, name: value, "name": "value", NAME=value, in any case.
static SETTING: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(&format!(
        r#"(?i)((?:^|[\s{{,;"'(\[])[A-Za-z0-9_.\-]*{SECRET_NAME}[A-Za-z0-9_.\-]*["']?\s*[:=]\s*)(["']?)([^\s"',;}}<\]]+)"#
    ))
    .unwrap()
});

/// <ApiKey>value</ApiKey> and the like, as the *arr apps keep their settings.
static ELEMENT: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(&format!(
        r"(?i)<([A-Za-z0-9_.\-]*(?:{SECRET_NAME}|key)[A-Za-z0-9_.\-]*)>([^<]+)</"
    ))
    .unwrap()
});

/// Values that name where a secret is, or nothing at all, rather than the secret: worth keeping for diagnosis.
fn harmless(value: &str) -> bool {
    value.is_empty()
        || value.starts_with('/')
        || value.starts_with('$')
        || value.starts_with('%')
        || value.starts_with('{')
        || value.starts_with('<')
        || value == HIDDEN
        || [
            "null", "none", "true", "false", "yes", "no", "on", "off", "required", "optional",
            "\"\"", "''",
        ]
        .contains(&value.to_ascii_lowercase().as_str())
}

pub fn redact(text: &str) -> String {
    let text = PRIVATE_KEY.replace_all(text, "[redacted private key]");
    let text = TOKEN.replace_all(&text, HIDDEN);
    let text = URL_PASSWORD.replace_all(&text, format!("$1:{HIDDEN}@"));
    let text = ELEMENT.replace_all(&text, |c: &Captures| {
        if harmless(c[2].trim()) {
            c[0].to_string()
        } else {
            format!("<{}>{HIDDEN}</", &c[1])
        }
    });
    let text = SETTING.replace_all(&text, |c: &Captures| {
        if harmless(&c[3]) {
            c[0].to_string()
        } else {
            format!("{}{}{HIDDEN}", &c[1], &c[2])
        }
    });
    text.into_owned()
}

#[cfg(test)]
mod tests {
    use super::redact;

    #[test]
    fn settings_in_the_usual_formats() {
        assert_eq!(redact("password = hunter2"), "password = [redacted]");
        assert_eq!(
            redact("DB_PASSWORD=hunter2 next"),
            "DB_PASSWORD=[redacted] next"
        );
        assert_eq!(
            redact(r#"{"api_key": "abc123", "port": 80}"#),
            r#"{"api_key": "[redacted]", "port": 80}"#
        );
        assert_eq!(
            redact("  client_secret: 'x9y8'"),
            "  client_secret: '[redacted]'"
        );
        assert_eq!(redact("SECRET_KEY = abcdef"), "SECRET_KEY = [redacted]");
        assert_eq!(
            redact("<ApiKey>0123abcd</ApiKey>"),
            "<ApiKey>[redacted]</ApiKey>"
        );
        assert_eq!(redact("<Port>8989</Port>"), "<Port>8989</Port>");
    }

    #[test]
    fn where_a_secret_lives_is_kept() {
        assert_eq!(
            redact("passwordFile = /run/secrets/db"),
            "passwordFile = /run/secrets/db"
        );
        assert_eq!(redact("token=$TOKEN"), "token=$TOKEN");
        assert_eq!(
            redact("PasswordAuthentication no"),
            "PasswordAuthentication no"
        );
        assert_eq!(redact("password: null"), "password: null");
    }

    #[test]
    fn tokens_urls_and_keys() {
        assert_eq!(
            redact("using ghp_abcdefghijklmnopqrstuvwxyz0123"),
            "using [redacted]"
        );
        assert_eq!(
            redact("postgres://app:s3cret@db/app"),
            "postgres://app:[redacted]@db/app"
        );
        assert_eq!(
            redact("https://example.org/path"),
            "https://example.org/path"
        );
        assert_eq!(
            redact(
                "a\n-----BEGIN OPENSSH PRIVATE KEY-----\nAAAA\n-----END OPENSSH PRIVATE KEY-----\nb"
            ),
            "a\n[redacted private key]\nb"
        );
        assert_eq!(redact("AGE-SECRET-KEY-1QQQQQQQQQ"), "[redacted]");
    }

    #[test]
    fn ordinary_logs_pass_unchanged() {
        let line = "Dec 16 07:00:01 nisaba sonarr[812]: Started Sonarr; listening on 8989 (token bucket: 5/s)";
        assert_eq!(redact(line), line);
    }
}
