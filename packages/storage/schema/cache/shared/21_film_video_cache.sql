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
