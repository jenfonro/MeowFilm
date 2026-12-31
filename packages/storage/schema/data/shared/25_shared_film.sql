-- Shared native App film configuration inputs, favorites, and video sources (Windows & iOS).
CREATE TABLE film_source_deletions (
    installation_id TEXT NOT NULL,
    site_key TEXT NOT NULL,
    position INTEGER NOT NULL DEFAULT 0 CHECK (position >= 0),
    PRIMARY KEY (installation_id, site_key)
) STRICT;

CREATE TABLE film_favorites (
    target_id TEXT PRIMARY KEY NOT NULL CHECK (target_id LIKE 'work:%'),
    position INTEGER NOT NULL DEFAULT 0 CHECK (position >= 0),
    keyword TEXT NOT NULL,
    title TEXT NOT NULL,
    poster TEXT NOT NULL DEFAULT '',
    score TEXT NOT NULL DEFAULT '',
    text_badge TEXT NOT NULL DEFAULT '',
    subtitle TEXT NOT NULL DEFAULT '',
    content_kind TEXT CHECK (content_kind IS NULL OR content_kind IN ('movie', 'tv')),
    year INTEGER,
    tmdb_kind TEXT CHECK (tmdb_kind IS NULL OR tmdb_kind IN ('movie', 'tv')),
    tmdb_id INTEGER CHECK (tmdb_id IS NULL OR tmdb_id > 0),
    douban_kind TEXT CHECK (douban_kind IS NULL OR douban_kind IN ('movie', 'tv')),
    douban_id TEXT,
    site_source_key TEXT CHECK (site_source_key IS NULL OR length(site_source_key) > 0),
    site_installation_id TEXT CHECK (site_installation_id IS NULL OR length(site_installation_id) > 0),
    site_key TEXT CHECK (site_key IS NULL OR length(site_key) > 0),
    site_detail_id_kind TEXT CHECK (site_detail_id_kind IS NULL OR site_detail_id_kind IN ('text', 'number')),
    site_detail_id_text TEXT,
    site_raw_title TEXT,
    site_remark TEXT,
    site_poster TEXT,
    added_at_ms INTEGER NOT NULL DEFAULT 0,
    CHECK ((tmdb_kind IS NULL) = (tmdb_id IS NULL)),
    CHECK ((douban_kind IS NULL) = (douban_id IS NULL)),
    CHECK ((site_detail_id_kind IS NULL) = (site_detail_id_text IS NULL))
) STRICT;

CREATE INDEX idx_film_favorites_order ON film_favorites(position, target_id);

CREATE TABLE film_video_sources (
    installation_id TEXT NOT NULL,
    site_key TEXT NOT NULL,
    position INTEGER NOT NULL CHECK (position >= 0),
    sort_order INTEGER NOT NULL DEFAULT 0,
    name TEXT NOT NULL,
    api TEXT NOT NULL,
    enabled INTEGER NOT NULL CHECK (enabled IN (0, 1)),
    home_visible INTEGER NOT NULL CHECK (home_visible IN (0, 1)),
    search_enabled INTEGER NOT NULL CHECK (search_enabled IN (0, 1)),
    aggregate_images INTEGER NOT NULL CHECK (aggregate_images IN (0, 1)),
    detection_result TEXT,
    detection_checked_at_ms INTEGER CHECK (detection_checked_at_ms IS NULL OR detection_checked_at_ms BETWEEN 0 AND 9007199254740991),
    detection_playback_resolved INTEGER CHECK (detection_playback_resolved IS NULL OR detection_playback_resolved IN (0, 1)),
    PRIMARY KEY (installation_id, site_key),
    CHECK (
        (detection_result IS NULL) = (detection_checked_at_ms IS NULL) AND
        (detection_result IS NULL) = (detection_playback_resolved IS NULL)
    )
) STRICT;

CREATE INDEX idx_film_video_sources_order ON film_video_sources(position);
CREATE UNIQUE INDEX idx_film_video_one_aggregate_images ON film_video_sources(aggregate_images) WHERE aggregate_images = 1;

CREATE TABLE film_video_actions (
    installation_id TEXT NOT NULL,
    site_key TEXT NOT NULL,
    position INTEGER NOT NULL CHECK (position >= 0),
    action TEXT NOT NULL,
    PRIMARY KEY (installation_id, site_key, position),
    FOREIGN KEY (installation_id, site_key)
        REFERENCES film_video_sources(installation_id, site_key) ON DELETE CASCADE
) STRICT;

CREATE TABLE film_video_methods (
    installation_id TEXT NOT NULL,
    site_key TEXT NOT NULL,
    action TEXT NOT NULL,
    method TEXT NOT NULL,
    PRIMARY KEY (installation_id, site_key, action),
    FOREIGN KEY (installation_id, site_key)
        REFERENCES film_video_sources(installation_id, site_key) ON DELETE CASCADE
) STRICT;

CREATE TABLE film_video_probe_steps (
    installation_id TEXT NOT NULL,
    site_key TEXT NOT NULL,
    position INTEGER NOT NULL CHECK (position >= 0),
    operation TEXT NOT NULL,
    state TEXT NOT NULL,
    error TEXT,
    PRIMARY KEY (installation_id, site_key, position),
    FOREIGN KEY (installation_id, site_key)
        REFERENCES film_video_sources(installation_id, site_key) ON DELETE CASCADE
) STRICT;

CREATE TABLE film_danmaku_settings (
    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
    enabled INTEGER NOT NULL DEFAULT 1 CHECK (enabled IN (0, 1)),
    display_area INTEGER NOT NULL DEFAULT 50 CHECK (display_area IN (25, 50, 75, 100)),
    opacity INTEGER NOT NULL DEFAULT 80 CHECK (opacity BETWEEN 10 AND 100),
    font_scale INTEGER NOT NULL DEFAULT 100 CHECK (font_scale IN (75, 85, 100, 115, 130)),
    block_fixed INTEGER NOT NULL DEFAULT 0 CHECK (block_fixed IN (0, 1)),
    block_scroll INTEGER NOT NULL DEFAULT 0 CHECK (block_scroll IN (0, 1)),
    block_color INTEGER NOT NULL DEFAULT 0 CHECK (block_color IN (0, 1)),
    block_advanced INTEGER NOT NULL DEFAULT 0 CHECK (block_advanced IN (0, 1)),
    block_repeat_count INTEGER NOT NULL DEFAULT 0 CHECK (block_repeat_count IN (0, 1))
) STRICT;
