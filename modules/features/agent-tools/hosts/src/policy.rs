//! Which units the decision model may never fix alone, whatever it answers: what keeps the hosts reachable (SSH,
//! NetBird, networking, DNS), the agent itself, databases, storage, mounts and backups. A mistake there costs more
//! than waiting for the owner.

const NEVER_PREFIX: &[&str] = &[
    "sshd",
    "netbird",
    "network",
    "systemd-networkd",
    "systemd-resolved",
    "nftables",
    "firewall",
    "wpa_supplicant",
    "iwd",
    "dhcpcd",
    "blocky",
    "unbound",
    "hermes",
    "memory",
    "postgresql",
    "mysql",
    "mariadb",
    "redis",
    "qdrant",
    "nix-daemon",
    "dbus",
    "polkit",
    "display-manager",
    "greetd",
    "user@",
    "systemd-",
    "sops",
    "bcachefs",
    "zfs",
    "mdmonitor",
];
const NEVER_CONTAINS: &[&str] = &[
    "backup", "restic", "borg", "snapshot", "postgres", "database",
];
const NEVER_SUFFIX: &[&str] = &[
    ".mount",
    ".automount",
    ".swap",
    ".target",
    ".device",
    ".slice",
];

/// A unit as systemd names it: `sonarr` is `sonarr.service`.
pub fn unit_name(unit: &str) -> String {
    let typed = [
        ".service",
        ".socket",
        ".timer",
        ".mount",
        ".automount",
        ".swap",
        ".target",
        ".path",
        ".device",
        ".slice",
        ".scope",
    ];
    if typed.iter().any(|t| unit.ends_with(t)) {
        unit.to_string()
    } else {
        format!("{unit}.service")
    }
}

/// Why the decision model may not fix this unit alone, if it may not.
pub fn owner_only(unit: &str) -> Option<&'static str> {
    let unit = unit_name(unit).to_ascii_lowercase();
    if NEVER_PREFIX.iter().any(|p| unit.starts_with(p))
        || NEVER_CONTAINS.iter().any(|c| unit.contains(c))
        || NEVER_SUFFIX.iter().any(|s| unit.ends_with(s))
    {
        return Some(
            "it keeps a host reachable or holds data (SSH, NetBird, networking, DNS, the agent, databases, storage, \
             mounts, backups): only the owner approves fixing it",
        );
    }
    None
}

/// The decision model's fixes per unit per day; past this the owner decides, since a unit that keeps failing needs
/// more than a restart.
pub const SOLO_PER_DAY: i64 = 2;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn names() {
        assert_eq!(unit_name("sonarr"), "sonarr.service");
        assert_eq!(unit_name("tank.mount"), "tank.mount");
    }

    #[test]
    fn what_the_decision_model_may_fix_alone() {
        for unit in [
            "sonarr",
            "jellyfin.service",
            "media-av1.service",
            "gazette-daily.service",
            "llama-swap",
        ] {
            assert!(owner_only(unit).is_none(), "{unit}");
        }
        for unit in [
            "sshd",
            "netbird-wt0.service",
            "NetworkManager",
            "systemd-resolved",
            "postgresql",
            "restic-backups-nightly.service",
            "hermes-hosts@3.service",
            "hermes-agent",
            "memory.service",
            "tank.mount",
            "postgresqlBackup-all",
            "user@1000.service",
        ] {
            assert!(owner_only(unit).is_some(), "{unit}");
        }
    }
}
