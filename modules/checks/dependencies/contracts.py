"""Independent expectations catch a removed edge even when both Requires and After disappear."""

MEDIA = (
    "sonarr", "sonarr-anime", "radarr", "radarr-anime", "podman-whisparr",
    "media-av1", "bazarr", "bazarr-anime", "sabnzbd", "podman-bookshelf", "jellyfin", "shoko",
)

POLICY = {
    "nisaba": {
        "mounts": {
            name: ["/tank"]
            for name in (*MEDIA, "media-subvolume", "backup-subvolume", "knowledge-archive")
        },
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
            "romm": ["redis-romm"],
            "miniflux": ["miniflux-dbsetup"],
        },
        "postgres": ["romm", "miniflux", "miniflux-dbsetup", "postgresqlBackup"],
        "mounts": {
            "podman-wolf": ["/games"],
            "romm": ["/games"],
            "knowledge-index": ["/srv/knowledge/wikis"],
            "knowledge-reader": ["/srv/knowledge/inbox"],
        },
    },
    "nabu": {"mounts": {"podman-radiance": ["/models"]}},
}
