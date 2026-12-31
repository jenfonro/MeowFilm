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
