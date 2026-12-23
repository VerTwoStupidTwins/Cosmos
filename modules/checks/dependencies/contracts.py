"""Independent expectations catch a removed edge even when both Requires and After disappear."""

MEDIA = (
    "sonarr", "sonarr-anime", "radarr", "radarr-anime", "podman-whisparr",
    "media-av1", "bazarr", "bazarr-anime", "sabnzbd", "podman-bookshelf", "jellyfin", "shoko",
)

POLICY = {
    "nisaba": {
        "mounts": {name: ["/tank"] for name in (*MEDIA, "media-subvolume", "backup-subvolume")},
        "requires": {
            **{name: ["media-subvolume"] for name in MEDIA},
            "backup-snapshot": ["backup-subvolume"],
        },
    },
    "kuebiko": {
        "mounts": {
            "frigate": [f"/var/lib/frigate/{name}" for name in ("recordings", "clips", "exports")],
        },
    },
    "lugh": {
        "requires": {
            "postgresql-setup": ["postgresql"],
            "hermes-incidents-schema": ["postgresql-setup"],
            "hermes-hosts-schema": ["postgresql-setup"],
            "romm": ["redis-romm"],
            "miniflux": ["miniflux-dbsetup"],
        },
        "postgres": ["romm", "miniflux", "miniflux-dbsetup", "postgresqlBackup"],
        # These clients currently allow degraded operation if a schema job fails.
        "wants": {
            "hermes-agent": ["hermes-incidents-schema"],
            "hermes-backend": ["hermes-incidents-schema"],
        },
        "after": {
            "hermes-hosts@": ["hermes-hosts-schema"],
            "hermes-telegram": ["hermes-hosts-schema", "hermes-incidents-schema"],
        },
        "mounts": {"podman-wolf": ["/games"], "romm": ["/games"]},
    },
    "nabu": {"mounts": {"podman-radiance": ["/models"]}},
}
