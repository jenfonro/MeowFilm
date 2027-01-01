-- Windows-specific novel bookshelf ordering and chapter metadata.
CREATE TABLE windows_novel_book_extras (
    book_id TEXT PRIMARY KEY NOT NULL REFERENCES novel_books(book_id) ON DELETE CASCADE,
    position INTEGER NOT NULL DEFAULT 0 CHECK (position >= 0),
    chapter_count INTEGER NOT NULL DEFAULT 0 CHECK (chapter_count >= 0),
    content_signature TEXT NOT NULL DEFAULT '',
    book_revision INTEGER NOT NULL DEFAULT 0 CHECK (book_revision >= 0),
    subline_ratio REAL NOT NULL DEFAULT 0 CHECK (subline_ratio >= 0 AND subline_ratio <= 1),
    in_title_zone INTEGER NOT NULL DEFAULT 0 CHECK (in_title_zone IN (0, 1))
) STRICT;

CREATE INDEX idx_windows_novel_book_extras_order ON windows_novel_book_extras(position);

CREATE TABLE windows_novel_preferences (
    singleton INTEGER PRIMARY KEY NOT NULL CHECK (singleton = 1),
    auto_switch_source INTEGER NOT NULL DEFAULT 1 CHECK (auto_switch_source IN (0, 1)),
    search_concurrency INTEGER NOT NULL DEFAULT 64 CHECK (search_concurrency >= 1),
    auto_switch_concurrency INTEGER NOT NULL DEFAULT 10 CHECK (auto_switch_concurrency >= 1),
    animate_ms INTEGER NOT NULL DEFAULT 300 CHECK (animate_ms >= 0 AND animate_ms <= 500),
    brightness INTEGER NOT NULL DEFAULT 100 CHECK (brightness >= 30 AND brightness <= 100),
    top_margin REAL NOT NULL DEFAULT 0 CHECK (top_margin >= 0),
    bottom_margin REAL NOT NULL DEFAULT 0 CHECK (bottom_margin >= 0),
    stage_color TEXT NOT NULL DEFAULT '',
    popup_color TEXT NOT NULL DEFAULT '',
    auto_read_mode TEXT NOT NULL DEFAULT 'scroll' CHECK (auto_read_mode IN ('paged', 'scroll')),
    click_area_mode TEXT NOT NULL DEFAULT 'three-zone' CHECK (click_area_mode IN ('three-zone', 'nine-grid'))
) STRICT;

CREATE TABLE windows_novel_click_area_actions (
    mode TEXT NOT NULL CHECK (mode IN ('three-zone', 'nine-grid')),
    zone_index INTEGER NOT NULL CHECK ((mode = 'three-zone' AND zone_index BETWEEN 0 AND 2) OR (mode = 'nine-grid' AND zone_index BETWEEN 0 AND 8)),
    action TEXT NOT NULL CHECK (action IN ('none', 'menu', 'prev', 'next')),
    PRIMARY KEY (mode, zone_index)
) STRICT;

CREATE TABLE windows_novel_search_clean_rules (
    rule_id TEXT PRIMARY KEY NOT NULL CHECK (length(trim(rule_id)) > 0),
    position INTEGER NOT NULL DEFAULT 0 CHECK (position >= 0),
    pattern TEXT NOT NULL CHECK (length(trim(pattern)) > 0),
    replacement TEXT NOT NULL DEFAULT '',
    is_regex INTEGER NOT NULL DEFAULT 1 CHECK (is_regex IN (0, 1)),
    is_enabled INTEGER NOT NULL DEFAULT 1 CHECK (is_enabled IN (0, 1)),
    timeout_ms INTEGER NOT NULL DEFAULT 3000 CHECK (timeout_ms > 0)
) STRICT;

CREATE INDEX idx_windows_novel_search_clean_rules_order ON windows_novel_search_clean_rules(position);
