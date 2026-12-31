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
    source_engine TEXT NOT NULL DEFAULT '',
    installation_id TEXT NOT NULL DEFAULT '',
    danmaku_disabled INTEGER NOT NULL DEFAULT 0 CHECK (danmaku_disabled IN (0, 1)),
    danmaku_url TEXT CHECK (danmaku_url IS NULL OR length(danmaku_url) > 0),
    danmaku_format TEXT CHECK (danmaku_format IS NULL OR danmaku_format IN ('xml', 'json', 'auto')),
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

CREATE INDEX idx_film_play_routes_install ON film_play_routes(source_engine, installation_id);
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

CREATE TABLE film_play_route_danmaku_headers (
    route_key TEXT NOT NULL REFERENCES film_play_routes(route_key) ON DELETE CASCADE,
    header_name TEXT NOT NULL CHECK (length(header_name) > 0),
    header_value TEXT NOT NULL,
    PRIMARY KEY (route_key, header_name)
) STRICT;

-- module: cache/runtime/12_film_search_cache.sql
CREATE TABLE film_search_cache_sessions (
    cache_key TEXT PRIMARY KEY NOT NULL,
    query_text TEXT NOT NULL,
    sources_fingerprint TEXT NOT NULL,
    rules_revision TEXT NOT NULL CHECK (length(rules_revision) > 0),
    tmdb_fingerprint TEXT NOT NULL,
    cover_site_key TEXT NOT NULL DEFAULT '',
    site_state TEXT NOT NULL,
    metadata_state TEXT NOT NULL,
    metadata_error TEXT,
    tmdb_mapped INTEGER NOT NULL CHECK (tmdb_mapped IN (0, 1)),
    round INTEGER NOT NULL CHECK (round >= 0),
    first_round_settled INTEGER NOT NULL CHECK (first_round_settled IN (0, 1)),
    updated_at_ms INTEGER NOT NULL CHECK (updated_at_ms > 0),
    last_used_at_ms INTEGER NOT NULL CHECK (last_used_at_ms > 0),
    expires_at_ms INTEGER NOT NULL CHECK (expires_at_ms > 0),
    estimated_bytes INTEGER NOT NULL CHECK (estimated_bytes >= 0)
) STRICT;

CREATE INDEX idx_film_search_cache_expires ON film_search_cache_sessions(expires_at_ms, cache_key);
CREATE INDEX idx_film_search_cache_used ON film_search_cache_sessions(last_used_at_ms, cache_key);

CREATE TABLE film_search_cache_orders (
    cache_key TEXT NOT NULL REFERENCES film_search_cache_sessions(cache_key) ON DELETE CASCADE,
    kind TEXT NOT NULL CHECK (kind IN ('aggregate', 'raw')),
    position INTEGER NOT NULL CHECK (position >= 0),
    display_key TEXT NOT NULL,
    PRIMARY KEY (cache_key, kind, position)
) STRICT;

CREATE TABLE film_search_cache_cursors (
    cache_key TEXT NOT NULL REFERENCES film_search_cache_sessions(cache_key) ON DELETE CASCADE,
    position INTEGER NOT NULL CHECK (position >= 0),
    source_key TEXT NOT NULL,
    confirmed_page INTEGER NOT NULL CHECK (confirmed_page >= 0),
    next_page INTEGER NOT NULL CHECK (next_page >= 1),
    ended INTEGER NOT NULL CHECK (ended IN (0, 1)),
    failed INTEGER NOT NULL CHECK (failed IN (0, 1)),
    recovery INTEGER NOT NULL CHECK (recovery IN (0, 1)),
    PRIMARY KEY (cache_key, position)
) STRICT;

CREATE TABLE film_search_cache_site_items (
    cache_key TEXT NOT NULL REFERENCES film_search_cache_sessions(cache_key) ON DELETE CASCADE,
    site_key TEXT NOT NULL,
    detail_id_kind TEXT NOT NULL CHECK (detail_id_kind IN ('text', 'number')),
    detail_id_text TEXT NOT NULL,
    position INTEGER NOT NULL CHECK (position >= 0),
    title TEXT NOT NULL,
    raw_title TEXT NOT NULL DEFAULT '',
    keyword TEXT NOT NULL DEFAULT '',
    aggregate_content_key TEXT NOT NULL DEFAULT '',
    poster TEXT NOT NULL DEFAULT '',
    text_badge TEXT NOT NULL DEFAULT '',
    season_hint INTEGER CHECK (season_hint IS NULL OR season_hint > 0),
    content_kind TEXT,
    release_year TEXT,
    season_hint_label TEXT NOT NULL,
    group_key TEXT NOT NULL,
    score REAL NOT NULL,
    site_page INTEGER NOT NULL,
    seq INTEGER NOT NULL,
    PRIMARY KEY (cache_key, site_key, detail_id_kind, detail_id_text)
) STRICT;

CREATE TABLE film_search_cache_tmdb_items (
    cache_key TEXT NOT NULL REFERENCES film_search_cache_sessions(cache_key) ON DELETE CASCADE,
    tmdb_type TEXT NOT NULL CHECK (tmdb_type IN ('movie', 'tv')),
    tmdb_id INTEGER NOT NULL CHECK (tmdb_id > 0),
    position INTEGER NOT NULL CHECK (position >= 0),
    title TEXT NOT NULL,
    original_title TEXT NOT NULL DEFAULT '',
    poster TEXT NOT NULL DEFAULT '',
    backdrop TEXT NOT NULL DEFAULT '',
    year INTEGER,
    vote_average REAL,
    text_badge TEXT NOT NULL,
    keyword TEXT NOT NULL,
    content_key TEXT NOT NULL,
    group_key TEXT NOT NULL,
    score REAL NOT NULL,
    seq INTEGER NOT NULL,
    detail_completed INTEGER NOT NULL CHECK (detail_completed IN (0, 1)),
    PRIMARY KEY (cache_key, tmdb_type, tmdb_id)
) STRICT;
