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

-- module: cache/ios/30_ios_cache.sql
-- iOS-specific rebuildable caches: song palettes, audio URLs, audio file index, source discovery, and music home display snapshot.
CREATE TABLE ios_music_account_details (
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

CREATE TABLE ios_music_account_audio_levels (
    platform TEXT NOT NULL REFERENCES ios_music_account_details(platform) ON DELETE CASCADE,
    position INTEGER NOT NULL CHECK (position >= 0),
    level TEXT NOT NULL,
    PRIMARY KEY (platform, position)
) STRICT;

CREATE TABLE ios_music_song_palettes (
    song_key TEXT PRIMARY KEY NOT NULL,
    palette TEXT NOT NULL,
    used_at_ms INTEGER NOT NULL
) STRICT;

CREATE INDEX idx_ios_music_song_palettes_recent ON ios_music_song_palettes(used_at_ms DESC, song_key);

CREATE TABLE ios_music_palette_state (
    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
    last_palette TEXT NOT NULL
) STRICT;

CREATE TABLE ios_music_audio_urls (
    scope TEXT NOT NULL,
    platform TEXT NOT NULL,
    native_id TEXT NOT NULL,
    quality TEXT NOT NULL,
    url TEXT NOT NULL CHECK (length(url) > 0),
    full INTEGER CHECK (full IS NULL OR full IN (0, 1)),
    actual_quality TEXT,
    bitrate REAL CHECK (bitrate IS NULL OR bitrate > 0),
    sample_rate REAL CHECK (sample_rate IS NULL OR sample_rate > 0),
    duration REAL CHECK (duration IS NULL OR duration > 0),
    expires_at_ms INTEGER,
    saved_at_ms INTEGER NOT NULL CHECK (saved_at_ms >= 0),
    PRIMARY KEY (scope, platform, native_id, quality)
) STRICT;

CREATE INDEX idx_ios_music_audio_urls_age ON ios_music_audio_urls(saved_at_ms);
CREATE INDEX idx_ios_music_audio_urls_expiry ON ios_music_audio_urls(expires_at_ms) WHERE expires_at_ms IS NOT NULL;
CREATE INDEX idx_ios_music_audio_urls_lookup ON ios_music_audio_urls(scope, platform, native_id, saved_at_ms DESC);

CREATE TABLE ios_music_audio_files (
    cache_key TEXT PRIMARY KEY NOT NULL CHECK (length(cache_key) = 64),
    file TEXT NOT NULL UNIQUE,
    quality TEXT NOT NULL,
    last_played_at_ms INTEGER NOT NULL,
    expires_at_ms INTEGER NOT NULL,
    scope TEXT NOT NULL,
    song_id TEXT NOT NULL,
    source_key TEXT NOT NULL,
    platform TEXT NOT NULL,
    native_id TEXT NOT NULL,
    requested_quality TEXT NOT NULL,
    provider TEXT NOT NULL,
    file_size INTEGER NOT NULL CHECK (file_size > 0),
    container TEXT NOT NULL,
    codec TEXT NOT NULL,
    duration REAL NOT NULL CHECK (duration > 0),
    decoded_frames INTEGER NOT NULL CHECK (decoded_frames > 0),
    sample_rate REAL NOT NULL CHECK (sample_rate > 0),
    channels INTEGER NOT NULL CHECK (channels > 0),
    bitrate REAL NOT NULL CHECK (bitrate > 0),
    bit_depth INTEGER,
    lossless INTEGER NOT NULL CHECK (lossless IN (0, 1)),
    CHECK (bit_depth IS NULL OR bit_depth > 0),
    CHECK (last_played_at_ms >= 0 AND expires_at_ms >= 0)
) STRICT;

CREATE INDEX idx_ios_music_audio_files_expiry ON ios_music_audio_files(expires_at_ms);
CREATE INDEX idx_ios_music_audio_files_lru ON ios_music_audio_files(last_played_at_ms, cache_key);
CREATE INDEX idx_ios_music_audio_files_lookup ON ios_music_audio_files(scope, song_id, last_played_at_ms DESC);
CREATE INDEX idx_ios_music_audio_files_song ON ios_music_audio_files(song_id, expires_at_ms);
CREATE INDEX idx_ios_music_audio_files_provider ON ios_music_audio_files(provider, platform);

-- Disposable source discovery cache (logical song_id reference; never holds cross-DB FK into permanent data DB).
CREATE TABLE ios_music_source_discovery (
    song_id TEXT PRIMARY KEY NOT NULL,
    updated_at_ms INTEGER NOT NULL,
    stored_bytes INTEGER NOT NULL CHECK (stored_bytes >= 0)
) STRICT;

CREATE INDEX idx_ios_music_source_discovery_updated ON ios_music_source_discovery(updated_at_ms, song_id);

CREATE TABLE ios_music_source_discovery_platforms (
    song_id TEXT NOT NULL REFERENCES ios_music_source_discovery(song_id) ON DELETE CASCADE,
    platform TEXT NOT NULL,
    checked_at_ms INTEGER NOT NULL,
    PRIMARY KEY (song_id, platform)
) STRICT;

CREATE TABLE ios_music_source_discovery_keys (
    song_id TEXT NOT NULL,
    platform TEXT NOT NULL,
    position INTEGER NOT NULL CHECK (position >= 0),
    source_key TEXT NOT NULL,
    PRIMARY KEY (song_id, platform, source_key),
    FOREIGN KEY (song_id, platform)
        REFERENCES ios_music_source_discovery_platforms(song_id, platform) ON DELETE CASCADE
) STRICT;

CREATE TABLE ios_music_source_discovery_observations (
    song_id TEXT NOT NULL,
    platform TEXT NOT NULL,
    position INTEGER NOT NULL CHECK (position >= 0),
    request_id TEXT NOT NULL,
    started_at_ms INTEGER NOT NULL,
    sort_order INTEGER NOT NULL,
    checked_at_ms INTEGER NOT NULL,
    obs_platform TEXT NOT NULL,
    query_text TEXT NOT NULL,
    context TEXT NOT NULL,
    page INTEGER NOT NULL CHECK (page >= 1),
    limit_count INTEGER NOT NULL CHECK (limit_count >= 1),
    obs_scope TEXT NOT NULL,
    outcome TEXT NOT NULL,
    failure_code TEXT,
    PRIMARY KEY (song_id, platform, position),
    FOREIGN KEY (song_id, platform)
        REFERENCES ios_music_source_discovery_platforms(song_id, platform) ON DELETE CASCADE
) STRICT;

CREATE TABLE ios_music_home_state (
    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
    source TEXT NOT NULL
) STRICT;

CREATE TABLE ios_music_home_sections (
    section_id TEXT PRIMARY KEY NOT NULL,
    position INTEGER NOT NULL CHECK (position >= 0),
    title TEXT NOT NULL DEFAULT '',
    layout TEXT NOT NULL DEFAULT '',
    selected_filter TEXT,
    selected_tab TEXT,
    channel_id TEXT,
    channel_title TEXT,
    channel_kind TEXT,
    channel_page_code TEXT,
    channel_platform TEXT
) STRICT;

CREATE TABLE ios_music_home_section_avatars (
    section_id TEXT NOT NULL REFERENCES ios_music_home_sections(section_id) ON DELETE CASCADE,
    position INTEGER NOT NULL CHECK (position >= 0),
    avatar_url TEXT NOT NULL,
    PRIMARY KEY (section_id, position)
) STRICT;

CREATE TABLE ios_music_home_section_filters (
    section_id TEXT NOT NULL REFERENCES ios_music_home_sections(section_id) ON DELETE CASCADE,
    filter_id TEXT NOT NULL,
    position INTEGER NOT NULL CHECK (position >= 0),
    title TEXT NOT NULL,
    group_name TEXT,
    PRIMARY KEY (section_id, filter_id)
) STRICT;

CREATE TABLE ios_music_home_section_tabs (
    section_id TEXT NOT NULL REFERENCES ios_music_home_sections(section_id) ON DELETE CASCADE,
    tab_id TEXT NOT NULL,
    position INTEGER NOT NULL CHECK (position >= 0),
    title TEXT NOT NULL,
    PRIMARY KEY (section_id, tab_id)
) STRICT;

CREATE TABLE ios_music_home_items (
    item_uid TEXT PRIMARY KEY NOT NULL,
    section_id TEXT NOT NULL REFERENCES ios_music_home_sections(section_id) ON DELETE CASCADE,
    tab_id TEXT,
    item_id TEXT NOT NULL,
    position INTEGER NOT NULL CHECK (position >= 0),
    title TEXT NOT NULL DEFAULT '',
    subtitle TEXT,
    artwork TEXT,
    cover_label TEXT,
    requires_account INTEGER CHECK (requires_account IS NULL OR requires_account IN (0, 1)),
    kind TEXT,
    label TEXT,
    context_text TEXT,
    play_count INTEGER,
    presentation TEXT,
    cover_ref_platform TEXT,
    cover_ref_kind TEXT,
    cover_ref_id TEXT,
    ranking_song_artwork TEXT,
    ranking_update_frequency TEXT,
    content_kind TEXT,
    content_record TEXT,
    content_col_platform TEXT,
    content_col_native_id TEXT,
    content_col_kind TEXT,
    content_col_title TEXT,
    content_col_creator TEXT,
    content_col_artwork TEXT,
    content_col_count INTEGER,
    content_col_play_count INTEGER,
    content_chan_id TEXT,
    content_chan_title TEXT,
    content_chan_kind TEXT,
    content_chan_page_code TEXT,
    content_chan_platform TEXT,
    action_type TEXT,
    action_provider TEXT,
    action_mode TEXT,
    action_submode TEXT,
    action_entry TEXT,
    action_rule_id TEXT,
    action_tab_tag_id TEXT,
    action_source_name TEXT,
    action_source_type TEXT,
    action_branch TEXT,
    action_song_id TEXT,
    FOREIGN KEY (section_id, tab_id) REFERENCES ios_music_home_section_tabs(section_id, tab_id) ON DELETE CASCADE
) STRICT;

CREATE INDEX idx_ios_music_home_items_parent ON ios_music_home_items(section_id, tab_id, position);
CREATE UNIQUE INDEX idx_ios_music_home_items_root_order ON ios_music_home_items(section_id, position) WHERE tab_id IS NULL;
CREATE UNIQUE INDEX idx_ios_music_home_items_tab_order ON ios_music_home_items(section_id, tab_id, position) WHERE tab_id IS NOT NULL;

CREATE TABLE ios_music_home_item_lists (
    item_uid TEXT NOT NULL REFERENCES ios_music_home_items(item_uid) ON DELETE CASCADE,
    list_kind TEXT NOT NULL CHECK (list_kind IN ('previewSongIDs', 'actionSourceIds', 'actionIds')),
    position INTEGER NOT NULL CHECK (position >= 0),
    item_value TEXT NOT NULL,
    PRIMARY KEY (item_uid, list_kind, position)
) STRICT;

CREATE TABLE ios_music_home_item_previews (
    item_uid TEXT NOT NULL REFERENCES ios_music_home_items(item_uid) ON DELETE CASCADE,
    preview_kind TEXT NOT NULL CHECK (preview_kind IN ('displayOnly', 'ranking')),
    position INTEGER NOT NULL CHECK (position >= 0),
    preview_id TEXT,
    title TEXT NOT NULL DEFAULT '',
    artist TEXT NOT NULL DEFAULT '',
    album TEXT,
    artwork TEXT,
    duration REAL,
    rank INTEGER,
    last_rank INTEGER,
    PRIMARY KEY (item_uid, preview_kind, position)
) STRICT;
