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
