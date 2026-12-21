//! Which files the agent may read: anything under /etc and /var/lib (configs and services' state) and the Nix store
//! (where most of /etc points), except where secrets live. Checked on the path as asked and again once symlinks are
//! resolved, so a link can't lead out of bounds or into a secret.

use std::path::{Path, PathBuf};
use std::sync::LazyLock;

use anyhow::{Context, Result, bail};
use regex::Regex;

const ALLOWED: &[&str] = &["/etc", "/var/lib", "/nix/store"];

/// Folders and files that hold keys and passwords whatever they are called.
const DENIED: &[&str] = &[
    "/etc/shadow",
    "/etc/gshadow",
    "/etc/shadow-",
    "/etc/gshadow-",
    "/etc/secureboot",
    "/etc/netbird",
    "/etc/NetworkManager/system-connections",
    "/etc/wpa_supplicant",
    "/etc/wpa_supplicant.conf",
    "/var/lib/sops-nix",
    "/var/lib/sbctl",
    "/var/lib/netbird",
    "/var/lib/iwd",
    "/var/lib/systemd/credential.secret",
    "/var/lib/systemd/random-seed",
];

/// A path component that says it is a secret: key files, environment files, password files.
static SECRET_COMPONENT: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(concat!(
        r"(?i)(secret|credential|passw|token|shadow|htpasswd",
        r"|^ssh_host_.*_key$|^id_(rsa|ed25519|ecdsa|dsa)$",
        r"|\.(key|pem|p12|pfx|age|jks|keystore|kdbx|gpg)$|^\.env($|\.)|\.env$)",
    ))
    .unwrap()
});

fn refuse_secret(path: &Path) -> Result<()> {
    if DENIED
        .iter()
        .any(|denied| path == Path::new(denied) || path.starts_with(denied))
    {
        bail!("{} holds secrets: not readable", path.display());
    }
    for component in path.components() {
        let name = component.as_os_str().to_string_lossy();
        if SECRET_COMPONENT.is_match(&name) {
            bail!(
                "{} looks like a secret ({name}): not readable",
                path.display()
            );
        }
    }
    Ok(())
}

/// The real path to read, if it may be read.
pub fn check(requested: &str) -> Result<PathBuf> {
    let path = Path::new(requested);
    if !path.is_absolute() {
        bail!("give an absolute path");
    }
    refuse_secret(path)?;
    let real = std::fs::canonicalize(path).with_context(|| format!("{requested}"))?;
    if !ALLOWED.iter().any(|root| real.starts_with(root)) {
        bail!(
            "{} is outside /etc, /var/lib and the Nix store",
            real.display()
        );
    }
    refuse_secret(&real)?;
    Ok(real)
}

/// The start of a text file. Binary files (databases, images) are refused: they say nothing readable.
pub fn read_text(path: &Path, limit: usize) -> Result<(String, u64)> {
    use std::io::Read;
    let meta = std::fs::metadata(path)?;
    if !meta.is_file() {
        bail!("{} is not a regular file", path.display());
    }
    let mut bytes = Vec::new();
    std::fs::File::open(path)?
        .take(limit as u64)
        .read_to_end(&mut bytes)?;
    if bytes[..bytes.len().min(8192)].contains(&0) {
        bail!("{} is a binary file ({} bytes)", path.display(), meta.len());
    }
    Ok((String::from_utf8_lossy(&bytes).into_owned(), meta.len()))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn refused(path: &str) -> bool {
        refuse_secret(Path::new(path)).is_err()
    }

    #[test]
    fn secrets_are_refused() {
        assert!(refused("/etc/shadow"));
        assert!(refused("/etc/ssh/ssh_host_ed25519_key"));
        assert!(refused("/var/lib/sops-nix/key.txt"));
        assert!(refused("/var/lib/acme/example.org/key.pem"));
        assert!(refused("/var/lib/app/.env"));
        assert!(refused("/var/lib/app/secrets/db"));
        assert!(refused("/etc/nginx/htpasswd"));
        assert!(refused("/var/lib/netbird/config.json"));
    }

    #[test]
    fn configs_and_state_are_allowed() {
        assert!(!refused("/etc/ssh/ssh_host_ed25519_key.pub"));
        assert!(!refused("/etc/nginx/nginx.conf"));
        assert!(!refused("/var/lib/sonarr/config.xml"));
        assert!(!refused("/var/lib/private/foo/state.json"));
        assert!(!refused("/etc/systemd/system/sonarr.service"));
    }

    #[test]
    fn outside_the_allowed_folders() {
        assert!(check("/root/.bash_history").is_err());
        assert!(check("relative/path").is_err());
        assert!(check("/etc/../root").is_err());
    }
}
