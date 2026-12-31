CREATE TABLE cached_music_search_queries (
    scope TEXT NOT NULL,
    kind TEXT NOT NULL CHECK (kind IN ('songs', 'playlists')),
    query_text TEXT NOT NULL,
    policy_signature TEXT NOT NULL,
    round INTEGER NOT NULL CHECK (round >= 0),
    updated_at_ms INTEGER NOT NULL CHECK (updated_at_ms > 0),
    last_used_at_ms INTEGER NOT NULL CHECK (last_used_at_ms > 0),
    expires_at_ms INTEGER NOT NULL CHECK (expires_at_ms > 0),
    estimated_bytes INTEGER NOT NULL CHECK (estimated_bytes >= 0),
    PRIMARY KEY (scope, kind, query_text, policy_signature)
) STRICT;

CREATE INDEX idx_cached_music_search_expires ON cached_music_search_queries(expires_at_ms);
CREATE INDEX idx_cached_music_search_used ON cached_music_search_queries(last_used_at_ms);

CREATE TABLE cached_music_search_providers (
    scope TEXT NOT NULL,
    kind TEXT NOT NULL,
    query_text TEXT NOT NULL,
    policy_signature TEXT NOT NULL,
    platform TEXT NOT NULL,
    next_page INTEGER NOT NULL CHECK (next_page >= 1),
    has_more INTEGER NOT NULL CHECK (has_more IN (0, 1)),
    completed INTEGER NOT NULL CHECK (completed IN (0, 1)),
    error_code TEXT,
    PRIMARY KEY (scope, kind, query_text, policy_signature, platform),
    FOREIGN KEY (scope, kind, query_text, policy_signature)
        REFERENCES cached_music_search_queries(scope, kind, query_text, policy_signature) ON DELETE CASCADE
) STRICT;

CREATE TABLE cached_music_search_items (
    scope TEXT NOT NULL,
    kind TEXT NOT NULL,
    query_text TEXT NOT NULL,
    policy_signature TEXT NOT NULL,
    platform TEXT NOT NULL,
    position INTEGER NOT NULL CHECK (position >= 0),
    rank INTEGER NOT NULL CHECK (rank >= 0),
    item_key TEXT NOT NULL,
    song_id TEXT,
    remote_id TEXT,
    title TEXT NOT NULL,
    artist TEXT NOT NULL DEFAULT '',
    album TEXT NOT NULL DEFAULT '',
    duration_sec REAL,
    cover_url TEXT NOT NULL DEFAULT '',
    creator TEXT NOT NULL DEFAULT '',
    song_count INTEGER,
    play_count INTEGER,
    PRIMARY KEY (scope, kind, query_text, policy_signature, platform, position),
    FOREIGN KEY (scope, kind, query_text, policy_signature, platform)
        REFERENCES cached_music_search_providers(scope, kind, query_text, policy_signature, platform) ON DELETE CASCADE
) STRICT;

CREATE TABLE cached_music_search_item_artists (
    scope TEXT NOT NULL,
    kind TEXT NOT NULL,
    query_text TEXT NOT NULL,
    policy_signature TEXT NOT NULL,
    platform TEXT NOT NULL,
    item_position INTEGER NOT NULL CHECK (item_position >= 0),
    artist_position INTEGER NOT NULL CHECK (artist_position >= 0),
    name TEXT NOT NULL,
    PRIMARY KEY (scope, kind, query_text, policy_signature, platform, item_position, artist_position),
    FOREIGN KEY (scope, kind, query_text, policy_signature, platform, item_position)
        REFERENCES cached_music_search_items(scope, kind, query_text, policy_signature, platform, position) ON DELETE CASCADE
) STRICT;

CREATE TABLE cached_music_search_item_sources (
    scope TEXT NOT NULL,
    kind TEXT NOT NULL,
    query_text TEXT NOT NULL,
    policy_signature TEXT NOT NULL,
    platform TEXT NOT NULL,
    item_position INTEGER NOT NULL CHECK (item_position >= 0),
    source_position INTEGER NOT NULL CHECK (source_position >= 0),
    source_key TEXT NOT NULL,
    source_platform TEXT NOT NULL,
    info_source TEXT NOT NULL,
    songmid TEXT,
    mid TEXT,
    native_id TEXT,
    hash TEXT,
    name TEXT,
    singer TEXT,
    album_name TEXT,
    duration REAL CHECK (duration IS NULL OR duration > 0),
    img TEXT,
    quality_known INTEGER CHECK (quality_known IS NULL OR quality_known IN (0, 1)),
    PRIMARY KEY (scope, kind, query_text, policy_signature, platform, item_position, source_position),
    FOREIGN KEY (scope, kind, query_text, policy_signature, platform, item_position)
        REFERENCES cached_music_search_items(scope, kind, query_text, policy_signature, platform, position) ON DELETE CASCADE
) STRICT;

CREATE TABLE cached_music_search_item_source_artists (
    scope TEXT NOT NULL,
    kind TEXT NOT NULL,
    query_text TEXT NOT NULL,
    policy_signature TEXT NOT NULL,
    platform TEXT NOT NULL,
    item_position INTEGER NOT NULL CHECK (item_position >= 0),
    source_position INTEGER NOT NULL CHECK (source_position >= 0),
    artist_position INTEGER NOT NULL CHECK (artist_position >= 0),
    name TEXT NOT NULL,
    PRIMARY KEY (scope, kind, query_text, policy_signature, platform, item_position, source_position, artist_position),
    FOREIGN KEY (scope, kind, query_text, policy_signature, platform, item_position, source_position)
        REFERENCES cached_music_search_item_sources(scope, kind, query_text, policy_signature, platform, item_position, source_position) ON DELETE CASCADE
) STRICT;

CREATE TABLE cached_music_search_item_source_extras (
    scope TEXT NOT NULL,
    kind TEXT NOT NULL,
    query_text TEXT NOT NULL,
    policy_signature TEXT NOT NULL,
    platform TEXT NOT NULL,
    item_position INTEGER NOT NULL CHECK (item_position >= 0),
    source_position INTEGER NOT NULL CHECK (source_position >= 0),
    node_id INTEGER NOT NULL CHECK (node_id >= 0),
    parent_id INTEGER,
    prop_key TEXT,
    item_index INTEGER CHECK (item_index IS NULL OR item_index >= 0),
    value_kind TEXT NOT NULL CHECK (value_kind IN ('null', 'boolean', 'integer', 'real', 'number_text', 'text', 'array', 'object')),
    bool_value INTEGER CHECK (bool_value IN (0, 1)),
    int_value INTEGER,
    real_value REAL,
    text_value TEXT,
    CHECK ((value_kind = 'boolean') = (bool_value IS NOT NULL)
        AND (value_kind = 'integer') = (int_value IS NOT NULL)
        AND (value_kind = 'real') = (real_value IS NOT NULL)
        AND (value_kind IN ('text', 'number_text')) = (text_value IS NOT NULL)),
    CHECK (CASE WHEN node_id = 0 THEN parent_id IS NULL AND prop_key IS NULL AND item_index IS NULL
        ELSE parent_id IS NOT NULL AND parent_id >= 0 AND parent_id < node_id AND (prop_key IS NULL) <> (item_index IS NULL) END),
    PRIMARY KEY (scope, kind, query_text, policy_signature, platform, item_position, source_position, node_id),
    FOREIGN KEY (scope, kind, query_text, policy_signature, platform, item_position, source_position)
        REFERENCES cached_music_search_item_sources(scope, kind, query_text, policy_signature, platform, item_position, source_position) ON DELETE CASCADE,
    FOREIGN KEY (scope, kind, query_text, policy_signature, platform, item_position, source_position, parent_id)
        REFERENCES cached_music_search_item_source_extras(scope, kind, query_text, policy_signature, platform, item_position, source_position, node_id) ON DELETE CASCADE
) STRICT;

CREATE INDEX idx_cached_music_search_item_source_extras_parent
    ON cached_music_search_item_source_extras(scope, kind, query_text, policy_signature, platform, item_position, source_position, parent_id);

CREATE TABLE cached_novel_search_queries (
    query_text TEXT NOT NULL,
    sources_fingerprint TEXT NOT NULL,
    updated_at_ms INTEGER NOT NULL CHECK (updated_at_ms > 0),
    last_used_at_ms INTEGER NOT NULL CHECK (last_used_at_ms > 0),
    expires_at_ms INTEGER NOT NULL CHECK (expires_at_ms > 0),
    estimated_bytes INTEGER NOT NULL CHECK (estimated_bytes >= 0),
    PRIMARY KEY (query_text, sources_fingerprint)
) STRICT;

CREATE INDEX idx_cached_novel_search_expires ON cached_novel_search_queries(expires_at_ms);
CREATE INDEX idx_cached_novel_search_used ON cached_novel_search_queries(last_used_at_ms);

CREATE TABLE cached_novel_search_sources (
    query_text TEXT NOT NULL,
    sources_fingerprint TEXT NOT NULL,
    installation_id TEXT NOT NULL,
    source_revision INTEGER NOT NULL CHECK (source_revision >= 1),
    next_page INTEGER NOT NULL DEFAULT 1 CHECK (next_page >= 1),
    has_more INTEGER NOT NULL DEFAULT 0 CHECK (has_more IN (0, 1)),
    completed INTEGER NOT NULL CHECK (completed IN (0, 1)),
    error_code TEXT,
    PRIMARY KEY (query_text, sources_fingerprint, installation_id),
    FOREIGN KEY (query_text, sources_fingerprint)
        REFERENCES cached_novel_search_queries(query_text, sources_fingerprint) ON DELETE CASCADE
) STRICT;

CREATE TABLE cached_novel_search_books (
    query_text TEXT NOT NULL,
    sources_fingerprint TEXT NOT NULL,
    installation_id TEXT NOT NULL,
    book_url TEXT NOT NULL,
    position INTEGER NOT NULL CHECK (position >= 0),
    source_revision INTEGER NOT NULL CHECK (source_revision >= 1),
    name TEXT NOT NULL,
    author TEXT NOT NULL DEFAULT '',
    cover_url TEXT NOT NULL DEFAULT '',
    intro TEXT NOT NULL DEFAULT '',
    toc_url TEXT NOT NULL DEFAULT '',
    latest_chapter_title TEXT NOT NULL DEFAULT '',
    kind_text TEXT NOT NULL DEFAULT '',
    word_count TEXT NOT NULL DEFAULT '',
    PRIMARY KEY (query_text, sources_fingerprint, installation_id, book_url),
    FOREIGN KEY (query_text, sources_fingerprint, installation_id)
        REFERENCES cached_novel_search_sources(query_text, sources_fingerprint, installation_id) ON DELETE CASCADE
) STRICT;

CREATE TABLE cached_novel_search_book_variables (
    query_text TEXT NOT NULL,
    sources_fingerprint TEXT NOT NULL,
    installation_id TEXT NOT NULL,
    book_url TEXT NOT NULL,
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
    PRIMARY KEY (query_text, sources_fingerprint, installation_id, book_url, node_id),
    FOREIGN KEY (query_text, sources_fingerprint, installation_id, book_url)
        REFERENCES cached_novel_search_books(query_text, sources_fingerprint, installation_id, book_url) ON DELETE CASCADE,
    FOREIGN KEY (query_text, sources_fingerprint, installation_id, book_url, parent_id)
        REFERENCES cached_novel_search_book_variables(query_text, sources_fingerprint, installation_id, book_url, node_id)
) STRICT;

CREATE INDEX idx_cached_novel_search_book_variables_parent
    ON cached_novel_search_book_variables(query_text, sources_fingerprint, installation_id, book_url, parent_id);
