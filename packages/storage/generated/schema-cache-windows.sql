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

-- module: cache/shared/20_media_cache.sql
-- Shared rebuildable media presentation caches: images, online lyrics, and chorus timestamps (Windows & iOS).
CREATE TABLE cached_images (
    resource_key TEXT PRIMARY KEY NOT NULL,
    filename TEXT NOT NULL,
    bytes INTEGER NOT NULL CHECK (bytes > 0),
    updated_at_ms INTEGER NOT NULL CHECK (updated_at_ms > 0)
) STRICT;

CREATE INDEX idx_cached_images_filename ON cached_images(filename);
CREATE INDEX idx_cached_images_updated ON cached_images(updated_at_ms, resource_key);

CREATE TABLE cached_music_lyrics (
    song_id TEXT PRIMARY KEY NOT NULL,
    source_key TEXT NOT NULL,
    provider_label TEXT NOT NULL DEFAULT '',
    updated_at_ms INTEGER NOT NULL,
    stored_bytes INTEGER NOT NULL CHECK (stored_bytes >= 0)
) STRICT;

CREATE INDEX idx_cached_music_lyrics_updated ON cached_music_lyrics(updated_at_ms, song_id);

CREATE TABLE cached_music_lyric_lines (
    song_id TEXT NOT NULL REFERENCES cached_music_lyrics(song_id) ON DELETE CASCADE,
    position INTEGER NOT NULL CHECK (position >= 0),
    line_index INTEGER NOT NULL CHECK (line_index >= 0),
    time_sec REAL NOT NULL,
    end_sec REAL,
    text TEXT NOT NULL,
    translation TEXT,
    romanization TEXT,
    PRIMARY KEY (song_id, position)
) STRICT;

CREATE TABLE cached_music_lyric_words (
    song_id TEXT NOT NULL,
    line_position INTEGER NOT NULL,
    position INTEGER NOT NULL CHECK (position >= 0),
    time_sec REAL NOT NULL,
    duration_sec REAL NOT NULL,
    text TEXT NOT NULL,
    PRIMARY KEY (song_id, line_position, position),
    FOREIGN KEY (song_id, line_position) REFERENCES cached_music_lyric_lines(song_id, position) ON DELETE CASCADE
) STRICT;

CREATE TABLE cached_music_chorus (
    scope TEXT NOT NULL,
    platform TEXT NOT NULL,
    native_id TEXT NOT NULL,
    recording_duration REAL NOT NULL CHECK (recording_duration > 0),
    start_sec REAL NOT NULL CHECK (start_sec >= 0),
    end_sec REAL NOT NULL CHECK (end_sec > start_sec),
    updated_at_ms INTEGER NOT NULL,
    expires_at_ms INTEGER NOT NULL,
    PRIMARY KEY (scope, platform, native_id, recording_duration)
) STRICT;

CREATE INDEX idx_cached_music_chorus_updated ON cached_music_chorus(updated_at_ms);
CREATE INDEX idx_cached_music_chorus_expiry ON cached_music_chorus(expires_at_ms);

-- module: cache/shared/21_film_video_cache.sql
CREATE TABLE film_video_cache_entities (
    entity_id TEXT PRIMARY KEY NOT NULL,
    total_bytes INTEGER NOT NULL CHECK (total_bytes > 0),
    block_size_bytes INTEGER NOT NULL CHECK (block_size_bytes > 0),
    head_sha256 TEXT NOT NULL,
    tail_sha256 TEXT NOT NULL,
    content_type TEXT NOT NULL DEFAULT '',
    stored_bytes INTEGER NOT NULL DEFAULT 0 CHECK (stored_bytes >= 0),
    created_at_ms INTEGER NOT NULL CHECK (created_at_ms > 0),
    last_accessed_at_ms INTEGER NOT NULL CHECK (last_accessed_at_ms > 0)
) STRICT;

CREATE INDEX idx_film_video_cache_entities_accessed ON film_video_cache_entities(last_accessed_at_ms, entity_id);

CREATE TABLE film_video_cache_blocks (
    entity_id TEXT NOT NULL REFERENCES film_video_cache_entities(entity_id) ON DELETE CASCADE,
    block_index INTEGER NOT NULL CHECK (block_index >= 0),
    filename TEXT NOT NULL CHECK (length(filename) > 0),
    byte_length INTEGER NOT NULL CHECK (byte_length > 0),
    pinned INTEGER NOT NULL DEFAULT 0 CHECK (pinned IN (0, 1)),
    last_accessed_at_ms INTEGER NOT NULL CHECK (last_accessed_at_ms > 0),
    PRIMARY KEY (entity_id, block_index)
) STRICT;

CREATE INDEX idx_film_video_cache_blocks_lru ON film_video_cache_blocks(pinned, last_accessed_at_ms, entity_id, block_index);
CREATE INDEX idx_film_video_cache_blocks_filename ON film_video_cache_blocks(filename);

CREATE TABLE film_video_route_entities (
    route_key TEXT PRIMARY KEY NOT NULL,
    entity_id TEXT NOT NULL REFERENCES film_video_cache_entities(entity_id) ON DELETE CASCADE,
    updated_at_ms INTEGER NOT NULL CHECK (updated_at_ms > 0)
) STRICT;

CREATE INDEX idx_film_video_route_entities_entity ON film_video_route_entities(entity_id);


CREATE TABLE film_video_episode_entities (
    target_id TEXT NOT NULL CHECK (target_id LIKE 'work:%'),
    episode_scope TEXT NOT NULL CHECK (length(episode_scope) > 0),
    entity_id TEXT NOT NULL REFERENCES film_video_cache_entities(entity_id) ON DELETE CASCADE,
    content_kind TEXT NOT NULL CHECK (content_kind IN ('movie', 'tv')),
    season INTEGER NOT NULL DEFAULT 0 CHECK (season >= 0),
    episode INTEGER NOT NULL DEFAULT 0 CHECK (episode >= 0),
    global_episode INTEGER NOT NULL DEFAULT 0 CHECK (global_episode >= 0),
    candidate_id TEXT NOT NULL DEFAULT '',
    route_key TEXT NOT NULL DEFAULT '',
    quality_key TEXT NOT NULL DEFAULT '',
    pan_provider TEXT NOT NULL DEFAULT '',
    source_key TEXT NOT NULL DEFAULT '',
    source_label TEXT NOT NULL DEFAULT '',
    site_label TEXT NOT NULL DEFAULT '',
    line_label TEXT NOT NULL DEFAULT '',
    file_path TEXT NOT NULL DEFAULT '',
    file_name TEXT NOT NULL DEFAULT '',
    display_url TEXT NOT NULL DEFAULT '',
    duration_sec REAL NOT NULL DEFAULT 0 CHECK (duration_sec >= 0),
    updated_at_ms INTEGER NOT NULL CHECK (updated_at_ms > 0),
    PRIMARY KEY (target_id, episode_scope, entity_id)
) STRICT;

CREATE INDEX idx_film_video_episode_entities_entity
    ON film_video_episode_entities(entity_id);
CREATE INDEX idx_film_video_episode_entities_lookup
    ON film_video_episode_entities(target_id, content_kind, season, episode, updated_at_ms DESC);

-- module: cache/shared/22_search_cache.sql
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

-- module: cache/windows/30_windows_cache.sql
-- Windows-specific rebuildable caches: account profile/rights details, playback sources, audio file index, source matches, and music home display snapshot.
CREATE TABLE windows_music_account_details (
    platform TEXT PRIMARY KEY NOT NULL,
    account_scope TEXT NOT NULL,
    user_id TEXT NOT NULL,
    profile_fetched_at_ms INTEGER,
    profile_expires_at_ms INTEGER,
    profile_platform TEXT,
    profile_user_id TEXT,
    profile_display_name TEXT,
    profile_avatar TEXT,
    rights_vip INTEGER CHECK (rights_vip IS NULL OR rights_vip IN (0, 1)),
    rights_tier TEXT,
    rights_expires_at_ms INTEGER,
    rights_checked_at_ms INTEGER,
    rights_recheck_at_ms INTEGER,
    rights_verification_deferred INTEGER CHECK (rights_verification_deferred IS NULL OR rights_verification_deferred IN (0, 1)),
    rights_error_code TEXT
) STRICT;

CREATE TABLE windows_music_account_audio_levels (
    platform TEXT NOT NULL REFERENCES windows_music_account_details(platform) ON DELETE CASCADE,
    position INTEGER NOT NULL CHECK (position >= 0),
    level TEXT NOT NULL,
    PRIMARY KEY (platform, position)
) STRICT;

CREATE TABLE windows_music_playback_sources (
    account_scope TEXT NOT NULL,
    song_id TEXT NOT NULL,
    entry_kind TEXT NOT NULL CHECK (entry_kind IN ('urls', 'pointers')),
    signature TEXT NOT NULL,
    updated_at_ms INTEGER NOT NULL,
    expires_until_ms INTEGER NOT NULL,
    stored_bytes INTEGER NOT NULL CHECK (stored_bytes >= 0),
    info_ok INTEGER CHECK (info_ok IS NULL OR info_ok IN (0, 1)),
    info_kind TEXT,
    info_platform TEXT,
    info_source_key TEXT,
    info_scope TEXT,
    info_quality TEXT,
    info_actual_quality TEXT,
    info_quality_verified INTEGER CHECK (info_quality_verified IS NULL OR info_quality_verified IN (0, 1)),
    info_playback_verified INTEGER CHECK (info_playback_verified IS NULL OR info_playback_verified IN (0, 1)),
    info_quality_policy_signature TEXT,
    info_quality_cache_signature TEXT,
    info_url TEXT,
    info_expires_at_ms INTEGER,
    info_duration REAL,
    info_size INTEGER,
    info_full INTEGER CHECK (info_full IS NULL OR info_full IN (0, 1)),
    info_delivery TEXT,
    info_requested_quality TEXT,
    rec_source_key TEXT,
    rec_platform TEXT,
    rec_info_source TEXT,
    rec_songmid TEXT,
    rec_mid TEXT,
    rec_native_id TEXT,
    rec_hash TEXT,
    rec_name TEXT,
    rec_singer TEXT,
    rec_album_name TEXT,
    rec_duration REAL,
    rec_img TEXT,
    rec_quality_known INTEGER CHECK (rec_quality_known IS NULL OR rec_quality_known IN (0, 1)),
    CHECK (expires_until_ms >= updated_at_ms),
    PRIMARY KEY (account_scope, song_id, entry_kind, signature)
) STRICT;

CREATE INDEX idx_windows_music_playback_sources_cap ON windows_music_playback_sources(account_scope, entry_kind, updated_at_ms, song_id);
CREATE INDEX idx_windows_music_playback_sources_updated ON windows_music_playback_sources(updated_at_ms, account_scope, song_id);
CREATE INDEX idx_windows_music_playback_sources_expires ON windows_music_playback_sources(expires_until_ms);

CREATE TABLE windows_music_playback_source_rec_artists (
    account_scope TEXT NOT NULL,
    song_id TEXT NOT NULL,
    entry_kind TEXT NOT NULL,
    signature TEXT NOT NULL,
    position INTEGER NOT NULL CHECK (position >= 0),
    name TEXT NOT NULL,
    PRIMARY KEY (account_scope, song_id, entry_kind, signature, position),
    FOREIGN KEY (account_scope, song_id, entry_kind, signature)
        REFERENCES windows_music_playback_sources(account_scope, song_id, entry_kind, signature) ON DELETE CASCADE
) STRICT;

-- Bounded third-party recording wire metadata for cached playback pointers.
CREATE TABLE windows_music_playback_source_rec_extras (
    account_scope TEXT NOT NULL,
    song_id TEXT NOT NULL,
    entry_kind TEXT NOT NULL,
    signature TEXT NOT NULL,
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
    PRIMARY KEY (account_scope, song_id, entry_kind, signature, node_id),
    FOREIGN KEY (account_scope, song_id, entry_kind, signature)
        REFERENCES windows_music_playback_sources(account_scope, song_id, entry_kind, signature) ON DELETE CASCADE,
    FOREIGN KEY (account_scope, song_id, entry_kind, signature, parent_id)
        REFERENCES windows_music_playback_source_rec_extras(account_scope, song_id, entry_kind, signature, node_id)
) STRICT;

CREATE INDEX idx_windows_music_playback_source_rec_extras_parent ON windows_music_playback_source_rec_extras(account_scope, song_id, entry_kind, signature, parent_id);

CREATE TABLE windows_music_audio_files (
    resource_key TEXT PRIMARY KEY NOT NULL,
    file_name TEXT NOT NULL UNIQUE,
    file_size INTEGER NOT NULL CHECK (file_size >= 0),
    signature TEXT NOT NULL,
    confirmed_at_ms INTEGER NOT NULL,
    duration REAL,
    info_kind TEXT,
    info_platform TEXT,
    info_song_id TEXT,
    info_source_key TEXT,
    info_scope TEXT,
    info_installation_id TEXT,
    info_provider_name TEXT,
    info_quality TEXT,
    info_requested_quality TEXT,
    info_actual_quality TEXT,
    info_quality_verified INTEGER CHECK (info_quality_verified IS NULL OR info_quality_verified IN (0, 1)),
    info_playback_verified INTEGER CHECK (info_playback_verified IS NULL OR info_playback_verified IN (0, 1)),
    info_quality_policy_signature TEXT,
    info_full INTEGER CHECK (info_full IS NULL OR info_full IN (0, 1)),
    info_delivery TEXT,
    info_quality_evidence TEXT,
    info_codec TEXT,
    info_sample_rate INTEGER,
    info_bit_depth INTEGER,
    info_channels INTEGER,
    info_bitrate INTEGER
) STRICT;

CREATE INDEX idx_windows_music_audio_confirmed ON windows_music_audio_files(confirmed_at_ms, resource_key);
CREATE INDEX idx_windows_music_audio_song ON windows_music_audio_files(info_song_id, info_kind);
CREATE INDEX idx_windows_music_audio_kind ON windows_music_audio_files(info_kind);

CREATE TABLE windows_music_source_matches (
    song_id TEXT PRIMARY KEY NOT NULL,
    updated_at_ms INTEGER NOT NULL,
    stored_bytes INTEGER NOT NULL CHECK (stored_bytes >= 0)
) STRICT;

CREATE INDEX idx_windows_music_source_matches_updated ON windows_music_source_matches(updated_at_ms, song_id);

CREATE TABLE windows_music_source_match_platforms (
    song_id TEXT NOT NULL REFERENCES windows_music_source_matches(song_id) ON DELETE CASCADE,
    platform TEXT NOT NULL,
    state TEXT NOT NULL,
    checked_at_ms INTEGER NOT NULL,
    context TEXT,
    query_text TEXT,
    code TEXT,
    matched_at_ms INTEGER,
    PRIMARY KEY (song_id, platform)
) STRICT;

-- Normalized Windows music home display snapshot.
CREATE TABLE windows_music_home_state (
    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
    platform TEXT NOT NULL
) STRICT;

CREATE TABLE windows_music_home_pages (
    page_index INTEGER PRIMARY KEY CHECK (page_index >= 0),
    platform TEXT NOT NULL
) STRICT;

CREATE TABLE windows_music_home_locators (
    locator_uid TEXT PRIMARY KEY NOT NULL,
    page_index INTEGER NOT NULL REFERENCES windows_music_home_pages(page_index) ON DELETE CASCADE,
    kind TEXT,
    locator_id TEXT,
    playlist_id TEXT,
    dir_id TEXT,
    list_id TEXT,
    version TEXT,
    total_version TEXT,
    creator_id TEXT,
    creator_list_id TEXT
) STRICT;

CREATE INDEX idx_windows_music_home_locators_page ON windows_music_home_locators(page_index);

CREATE TABLE windows_music_home_actions (
    action_uid TEXT PRIMARY KEY NOT NULL,
    page_index INTEGER NOT NULL REFERENCES windows_music_home_pages(page_index) ON DELETE CASCADE,
    type TEXT,
    action_id TEXT,
    branch TEXT,
    page_code TEXT,
    provider TEXT,
    mode TEXT,
    submode TEXT,
    rule_id TEXT,
    tab_tag_id TEXT,
    source_type TEXT,
    source_name TEXT,
    entry TEXT,
    song_id TEXT,
    channel_id TEXT,
    channel_name TEXT,
    channel_page_code TEXT,
    channel_kind TEXT,
    channel_placement TEXT,
    locator_uid TEXT REFERENCES windows_music_home_locators(locator_uid) ON DELETE SET NULL
) STRICT;

CREATE INDEX idx_windows_music_home_actions_page ON windows_music_home_actions(page_index);
CREATE INDEX idx_windows_music_home_actions_locator ON windows_music_home_actions(locator_uid);

CREATE TABLE windows_music_home_action_items (
    action_uid TEXT NOT NULL REFERENCES windows_music_home_actions(action_uid) ON DELETE CASCADE,
    list_kind TEXT NOT NULL CHECK (list_kind IN ('sourceIds', 'ids')),
    position INTEGER NOT NULL CHECK (position >= 0),
    item_value TEXT NOT NULL,
    PRIMARY KEY (action_uid, list_kind, position)
) STRICT;

CREATE TABLE windows_music_home_sections (
    section_uid TEXT PRIMARY KEY NOT NULL,
    page_index INTEGER NOT NULL REFERENCES windows_music_home_pages(page_index) ON DELETE CASCADE,
    section_index INTEGER NOT NULL CHECK (section_index >= 0),
    section_id TEXT,
    title TEXT,
    type TEXT,
    layout TEXT,
    error_code TEXT,
    requires_account INTEGER CHECK (requires_account IS NULL OR requires_account IN (0, 1)),
    display INTEGER CHECK (display IS NULL OR display IN (0, 1)),
    selected_tab TEXT,
    action_uid TEXT REFERENCES windows_music_home_actions(action_uid) ON DELETE SET NULL,
    UNIQUE (page_index, section_index)
) STRICT;

CREATE INDEX idx_windows_music_home_sections_action ON windows_music_home_sections(action_uid);

CREATE TABLE windows_music_home_tabs (
    tab_uid TEXT PRIMARY KEY NOT NULL,
    section_uid TEXT NOT NULL REFERENCES windows_music_home_sections(section_uid) ON DELETE CASCADE,
    tab_index INTEGER NOT NULL CHECK (tab_index >= 0),
    tab_id TEXT,
    name TEXT,
    UNIQUE (section_uid, tab_index)
) STRICT;

CREATE TABLE windows_music_home_cards (
    card_uid TEXT PRIMARY KEY NOT NULL,
    section_uid TEXT NOT NULL REFERENCES windows_music_home_sections(section_uid) ON DELETE CASCADE,
    tab_uid TEXT REFERENCES windows_music_home_tabs(tab_uid) ON DELETE CASCADE,
    card_index INTEGER NOT NULL CHECK (card_index >= 0),
    ref_song_id TEXT,
    card_id TEXT,
    card_key TEXT,
    title TEXT,
    label TEXT,
    subtitle TEXT,
    context_text TEXT,
    cover TEXT,
    cover_label TEXT,
    kind TEXT,
    page_code TEXT,
    channel_kind TEXT,
    available INTEGER CHECK (available IS NULL OR available IN (0, 1)),
    error_code TEXT,
    requires_account INTEGER CHECK (requires_account IS NULL OR requires_account IN (0, 1)),
    display INTEGER CHECK (display IS NULL OR display IN (0, 1)),
    placement TEXT,
    can_play INTEGER CHECK (can_play IS NULL OR can_play IN (0, 1)),
    rank_text TEXT,
    sales_text TEXT,
    relationship TEXT,
    item_count INTEGER,
    play_count INTEGER,
    presentation TEXT,
    day_of_month INTEGER,
    decoration TEXT,
    update_frequency TEXT,
    cover_ref_kind TEXT,
    cover_ref_id TEXT,
    locator_uid TEXT REFERENCES windows_music_home_locators(locator_uid) ON DELETE SET NULL,
    action_uid TEXT REFERENCES windows_music_home_actions(action_uid) ON DELETE SET NULL,
    playback_action_uid TEXT REFERENCES windows_music_home_actions(action_uid) ON DELETE SET NULL
) STRICT;

CREATE INDEX idx_windows_music_home_cards_parent ON windows_music_home_cards(section_uid, tab_uid, card_index);
CREATE UNIQUE INDEX idx_windows_music_home_cards_without_tab ON windows_music_home_cards(section_uid, card_index) WHERE tab_uid IS NULL;
CREATE UNIQUE INDEX idx_windows_music_home_cards_with_tab ON windows_music_home_cards(section_uid, tab_uid, card_index) WHERE tab_uid IS NOT NULL;
CREATE INDEX idx_windows_music_home_cards_tab ON windows_music_home_cards(tab_uid);
CREATE INDEX idx_windows_music_home_cards_locator ON windows_music_home_cards(locator_uid);
CREATE INDEX idx_windows_music_home_cards_action ON windows_music_home_cards(action_uid);
CREATE INDEX idx_windows_music_home_cards_playback ON windows_music_home_cards(playback_action_uid);

CREATE TABLE windows_music_home_card_previews (
    card_uid TEXT NOT NULL REFERENCES windows_music_home_cards(card_uid) ON DELETE CASCADE,
    position INTEGER NOT NULL CHECK (position >= 0),
    title TEXT,
    artist TEXT,
    cover TEXT,
    rank INTEGER,
    last_rank INTEGER,
    song_id TEXT,
    PRIMARY KEY (card_uid, position)
) STRICT;

-- Windows-specific karaoke word offset metadata paired 1:1 with cached_music_lyric_words.
CREATE TABLE windows_cached_music_lyric_word_extras (
    song_id TEXT NOT NULL,
    line_position INTEGER NOT NULL CHECK (line_position >= 0),
    position INTEGER NOT NULL CHECK (position >= 0),
    offset_sec REAL NOT NULL,
    PRIMARY KEY (song_id, line_position, position),
    FOREIGN KEY (song_id, line_position, position)
        REFERENCES cached_music_lyric_words(song_id, line_position, position) ON DELETE CASCADE
) STRICT;

CREATE TABLE windows_novel_book_candidates (
    identity_key TEXT NOT NULL,
    position INTEGER NOT NULL CHECK (position >= 0),
    installation_id TEXT NOT NULL,
    source_revision INTEGER NOT NULL CHECK (source_revision >= 1),
    book_url TEXT NOT NULL,
    name TEXT NOT NULL,
    author TEXT NOT NULL,
    cover_url TEXT NOT NULL,
    intro TEXT NOT NULL,
    toc_url TEXT NOT NULL,
    latest_chapter_title TEXT NOT NULL,
    PRIMARY KEY (identity_key, installation_id, book_url),
    UNIQUE (identity_key, position)
) STRICT;

CREATE TABLE windows_novel_book_candidate_extras (
    identity_key TEXT NOT NULL,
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
    PRIMARY KEY (identity_key, installation_id, book_url, node_id),
    FOREIGN KEY (identity_key, installation_id, book_url)
        REFERENCES windows_novel_book_candidates(identity_key, installation_id, book_url) ON DELETE CASCADE,
    FOREIGN KEY (identity_key, installation_id, book_url, parent_id)
        REFERENCES windows_novel_book_candidate_extras(identity_key, installation_id, book_url, node_id)
) STRICT;

CREATE INDEX idx_windows_novel_book_candidate_extras_parent ON windows_novel_book_candidate_extras(identity_key, installation_id, book_url, parent_id);

CREATE TABLE windows_music_playback_source_headers (
    account_scope TEXT NOT NULL,
    song_id TEXT NOT NULL,
    entry_kind TEXT NOT NULL,
    signature TEXT NOT NULL,
    header_name TEXT NOT NULL CHECK (length(header_name) > 0),
    header_value TEXT NOT NULL,
    PRIMARY KEY (account_scope, song_id, entry_kind, signature, header_name),
    FOREIGN KEY (account_scope, song_id, entry_kind, signature)
        REFERENCES windows_music_playback_sources(account_scope, song_id, entry_kind, signature) ON DELETE CASCADE
) STRICT;
