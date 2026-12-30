-- module: cache/core/00_identity.sql
-- Core database identity and monotonic owner revisions (disposable rebuildable cache database).
CREATE TABLE storage_identity (
    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
    schema_hash TEXT NOT NULL CHECK (length(schema_hash) = 64)
) STRICT;

CREATE TABLE owner_revisions (
    owner TEXT PRIMARY KEY NOT NULL,
    revision INTEGER NOT NULL CHECK (revision >= 1)
) STRICT;

-- module: cache/runtime/10_metadata_cache.sql
-- TMDB and Douban component-level metadata cache (dynamic external upstream responses stored as bounded typed value trees).
CREATE TABLE metadata_cache_entries (
    cache_key TEXT PRIMARY KEY NOT NULL,
    provider TEXT NOT NULL CHECK (provider IN ('tmdb', 'douban')),
    parent_signature TEXT,
    summary_parent_signature TEXT,
    updated_at_ms INTEGER NOT NULL,
    estimated_bytes INTEGER NOT NULL CHECK (estimated_bytes >= 0)
) STRICT;

CREATE INDEX idx_metadata_cache_provider ON metadata_cache_entries(provider);
CREATE INDEX idx_metadata_cache_updated ON metadata_cache_entries(updated_at_ms DESC, cache_key, estimated_bytes);

CREATE TABLE metadata_cache_components (
    cache_key TEXT NOT NULL REFERENCES metadata_cache_entries(cache_key) ON DELETE CASCADE,
    component_name TEXT NOT NULL,
    status TEXT NOT NULL CHECK (status IN ('ready', 'empty', 'missing', 'failed')),
    error_code TEXT,
    fetched_at_ms INTEGER,
    expires_at_ms INTEGER,
    PRIMARY KEY (cache_key, component_name)
) STRICT;

CREATE TABLE metadata_cache_value_nodes (
    cache_key TEXT NOT NULL REFERENCES metadata_cache_entries(cache_key) ON DELETE CASCADE,
    slot_name TEXT NOT NULL CHECK (slot_name IN ('base', 'summary')),
    node_id INTEGER NOT NULL CHECK (node_id >= 0),
    parent_id INTEGER,
    prop_key TEXT,
    item_index INTEGER CHECK (item_index IS NULL OR item_index >= 0),
    kind TEXT NOT NULL CHECK (kind IN ('null', 'boolean', 'integer', 'real', 'number_text', 'text', 'array', 'object')),
    bool_value INTEGER CHECK (bool_value IN (0, 1)),
    int_value INTEGER,
    real_value REAL,
    text_value TEXT,
    CHECK ((kind = 'boolean') = (bool_value IS NOT NULL)
        AND (kind = 'integer') = (int_value IS NOT NULL)
        AND (kind = 'real') = (real_value IS NOT NULL)
        AND (kind IN ('text', 'number_text')) = (text_value IS NOT NULL)),
    CHECK (CASE WHEN node_id = 0 THEN parent_id IS NULL AND prop_key IS NULL AND item_index IS NULL
        ELSE parent_id IS NOT NULL AND parent_id >= 0 AND parent_id < node_id AND (prop_key IS NULL) <> (item_index IS NULL) END),
    PRIMARY KEY (cache_key, slot_name, node_id),
    FOREIGN KEY (cache_key, slot_name, parent_id)
        REFERENCES metadata_cache_value_nodes(cache_key, slot_name, node_id)
) STRICT;

CREATE INDEX idx_metadata_cache_value_nodes_parent ON metadata_cache_value_nodes(cache_key, slot_name, parent_id);

-- module: cache/runtime/11_film_play_routes.sql
CREATE TABLE film_play_routes (
    route_key TEXT PRIMARY KEY NOT NULL,
    source_key TEXT NOT NULL,
    site_key TEXT NOT NULL DEFAULT '',
    account_revision TEXT NOT NULL DEFAULT '',
    format TEXT NOT NULL CHECK (format IN ('direct', 'hls', 'dash', 'cenc', 'unknown')),
    needs_cleaner INTEGER NOT NULL DEFAULT 0 CHECK (needs_cleaner IN (0, 1)),
    entity_id TEXT,
    probe_content_type TEXT NOT NULL DEFAULT '',
    probe_total_bytes INTEGER CHECK (probe_total_bytes IS NULL OR probe_total_bytes >= 0),
    probe_accept_ranges INTEGER NOT NULL DEFAULT 0 CHECK (probe_accept_ranges IN (0, 1)),
    created_at_ms INTEGER NOT NULL CHECK (created_at_ms > 0),
    updated_at_ms INTEGER NOT NULL CHECK (updated_at_ms > 0),
    expires_at_ms INTEGER NOT NULL CHECK (expires_at_ms > 0)
) STRICT;

CREATE INDEX idx_film_play_routes_source ON film_play_routes(source_key, site_key);
CREATE INDEX idx_film_play_routes_expires ON film_play_routes(expires_at_ms, route_key);
CREATE INDEX idx_film_play_routes_updated ON film_play_routes(updated_at_ms, route_key);

CREATE TABLE film_play_route_urls (
    route_key TEXT NOT NULL REFERENCES film_play_routes(route_key) ON DELETE CASCADE,
    position INTEGER NOT NULL CHECK (position >= 0),
    url TEXT NOT NULL CHECK (length(url) > 0),
    label TEXT NOT NULL DEFAULT '',
    format TEXT NOT NULL DEFAULT 'unknown' CHECK (format IN ('direct', 'hls', 'dash', 'cenc', 'unknown')),
    PRIMARY KEY (route_key, position)
) STRICT;

CREATE TABLE film_play_route_headers (
    route_key TEXT NOT NULL,
    url_position INTEGER NOT NULL CHECK (url_position >= 0),
    header_name TEXT NOT NULL CHECK (length(header_name) > 0),
    header_value TEXT NOT NULL,
    PRIMARY KEY (route_key, url_position, header_name),
    FOREIGN KEY (route_key, url_position) REFERENCES film_play_route_urls(route_key, position) ON DELETE CASCADE
) STRICT;
