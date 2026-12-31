-- Multi-backend (HTTP / OpenList / WebDAV) synchronization profile, typed dirty-pointer outbox, cursors, and tombstones.
CREATE TABLE sync_profile (
    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
    enabled INTEGER NOT NULL DEFAULT 0 CHECK (enabled IN (0, 1)),
    provider_kind TEXT NOT NULL DEFAULT 'http' CHECK (provider_kind IN ('http', 'openlist', 'webdav')),
    mode TEXT NOT NULL DEFAULT 'single' CHECK (mode IN ('single', 'server')),
    endpoint TEXT NOT NULL DEFAULT '',
    base_path TEXT NOT NULL DEFAULT '',
    username TEXT NOT NULL DEFAULT '',
    password TEXT NOT NULL DEFAULT '',
    cached_token TEXT NOT NULL DEFAULT '',
    server_username TEXT NOT NULL DEFAULT '',
    server_password TEXT NOT NULL DEFAULT '',
    server_role TEXT NOT NULL DEFAULT 'none' CHECK (server_role IN ('none', 'admin', 'user')),
    credentials_hidden INTEGER NOT NULL DEFAULT 0 CHECK (credentials_hidden IN (0, 1)),
    music_sync_mode TEXT NOT NULL DEFAULT 'server' CHECK (music_sync_mode IN ('server', 'shared')),
    novel_follow_server INTEGER NOT NULL DEFAULT 1 CHECK (novel_follow_server IN (0, 1)),
    device_id TEXT NOT NULL,
    last_server_seq INTEGER NOT NULL DEFAULT 0 CHECK (last_server_seq >= 0),
    migration_paused INTEGER NOT NULL DEFAULT 0 CHECK (migration_paused IN (0, 1)),
    migration_status_text TEXT NOT NULL DEFAULT '',
    last_synced_at_ms INTEGER NOT NULL DEFAULT 0 CHECK (last_synced_at_ms >= 0),
    updated_at_ms INTEGER NOT NULL
) STRICT;

-- Typed dirty-pointer sync outbox (inserted as state='pending' in the same SQLite transaction as the business mutation; available_at_ms & state isolate throttled windows and inflight pushes; rows deleted per exact (domain, entity_key, seq <= maxSeqIncluded) upon remote ACK).
CREATE TABLE sync_outbox_events (
    seq INTEGER PRIMARY KEY AUTOINCREMENT,
    domain TEXT NOT NULL,
    entity_key TEXT NOT NULL,
    op TEXT NOT NULL CHECK (op IN ('upsert', 'delete')),
    state TEXT NOT NULL DEFAULT 'pending' CHECK (state IN ('pending', 'inflight')),
    available_at_ms INTEGER NOT NULL DEFAULT 0 CHECK (available_at_ms >= 0),
    updated_at_ms INTEGER NOT NULL
) STRICT;

CREATE INDEX idx_sync_outbox_domain_key ON sync_outbox_events(domain, entity_key);
CREATE INDEX idx_sync_outbox_available ON sync_outbox_events(available_at_ms, seq);

-- Per-peer applied sequence watermark (used by file backends OpenList / WebDAV; updated only after sync.pull.ack).
CREATE TABLE sync_peer_cursors (
    peer_device_id TEXT PRIMARY KEY NOT NULL,
    last_applied_seq INTEGER NOT NULL DEFAULT 0 CHECK (last_applied_seq >= 0),
    updated_at_ms INTEGER NOT NULL
) STRICT;

-- Per-domain / shared-config sync cursors, ETags, and provider identity metadata (e.g., http.user_id, http.replace_anchor_seq).
CREATE TABLE sync_domain_cursors (
    domain TEXT PRIMARY KEY NOT NULL,
    remote_cursor TEXT NOT NULL,
    synced_at_ms INTEGER NOT NULL
) STRICT;

-- Local tombstone log for deterministic deletion propagation (inserted in the same SQLite transaction as deletion; pruned after 90 days).
CREATE TABLE sync_tombstones (
    domain TEXT NOT NULL,
    record_key TEXT NOT NULL,
    deleted_at_ms INTEGER NOT NULL,
    PRIMARY KEY (domain, record_key)
) STRICT;

CREATE INDEX idx_sync_tombstones_deleted ON sync_tombstones(deleted_at_ms);
