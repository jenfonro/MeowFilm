-- Reserved for multi-device synchronization.
CREATE TABLE sync_profile (
    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
    endpoint TEXT NOT NULL,
    remote_path TEXT NOT NULL,
    device_id TEXT NOT NULL,
    updated_at_ms INTEGER NOT NULL
) STRICT;

CREATE TABLE sync_domain_cursors (
    domain TEXT PRIMARY KEY NOT NULL,
    remote_cursor TEXT NOT NULL,
    synced_at_ms INTEGER NOT NULL
) STRICT;

CREATE TABLE sync_tombstones (
    domain TEXT NOT NULL,
    record_key TEXT NOT NULL,
    deleted_at_ms INTEGER NOT NULL,
    PRIMARY KEY (domain, record_key)
) STRICT;
