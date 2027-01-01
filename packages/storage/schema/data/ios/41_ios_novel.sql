CREATE TABLE ios_novel_preferences (
    singleton_id INTEGER PRIMARY KEY CHECK (singleton_id = 1),
    auto_switch_source INTEGER NOT NULL DEFAULT 1 CHECK (auto_switch_source IN (0, 1)),
    search_concurrency INTEGER NOT NULL DEFAULT 64 CHECK (search_concurrency >= 1),
    auto_switch_concurrency INTEGER NOT NULL DEFAULT 10 CHECK (auto_switch_concurrency >= 1)
) STRICT;

CREATE TABLE ios_novel_search_purify_rules (
    rule_id TEXT PRIMARY KEY NOT NULL CHECK (length(rule_id) > 0),
    name TEXT NOT NULL DEFAULT '',
    pattern TEXT NOT NULL CHECK (length(pattern) > 0),
    replacement TEXT NOT NULL DEFAULT '',
    is_regex INTEGER NOT NULL DEFAULT 1 CHECK (is_regex IN (0, 1)),
    is_enabled INTEGER NOT NULL DEFAULT 1 CHECK (is_enabled IN (0, 1)),
    sort_order INTEGER NOT NULL DEFAULT 0
) STRICT;

CREATE TABLE ios_novel_reading_extras (
    singleton_id INTEGER PRIMARY KEY CHECK (singleton_id = 1),
    brightness INTEGER NOT NULL DEFAULT 100 CHECK (brightness BETWEEN 30 AND 100),
    body_color TEXT NOT NULL DEFAULT '' CHECK (body_color = '' OR body_color GLOB '#[0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]'),
    popup_color TEXT NOT NULL DEFAULT '' CHECK (popup_color = '' OR popup_color GLOB '#[0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]'),
    top_margin REAL NOT NULL DEFAULT 12 CHECK (top_margin >= 0),
    bottom_margin REAL NOT NULL DEFAULT 12 CHECK (bottom_margin >= 0),
    animate_duration_ms INTEGER NOT NULL DEFAULT 220 CHECK (animate_duration_ms BETWEEN 0 AND 500),
    auto_read_mode TEXT NOT NULL DEFAULT 'scroll' CHECK (auto_read_mode IN ('paged', 'scroll')),
    click_area_mode TEXT NOT NULL DEFAULT 'three-zone' CHECK (click_area_mode IN ('three-zone', 'nine-grid'))
) STRICT;

CREATE TABLE ios_novel_click_area_actions (
    mode TEXT NOT NULL CHECK (mode IN ('three-zone', 'nine-grid')),
    zone_index INTEGER NOT NULL CHECK ((mode = 'three-zone' AND zone_index BETWEEN 0 AND 2) OR (mode = 'nine-grid' AND zone_index BETWEEN 0 AND 8)),
    action TEXT NOT NULL CHECK (action IN ('none', 'menu', 'prev', 'next')),
    PRIMARY KEY (mode, zone_index)
) STRICT;

CREATE TABLE ios_novel_progress_extras (
    book_id TEXT PRIMARY KEY NOT NULL REFERENCES novel_progress(book_id) ON DELETE CASCADE,
    subline_ratio REAL NOT NULL DEFAULT 0 CHECK (subline_ratio >= 0 AND subline_ratio <= 1),
    in_title_zone INTEGER NOT NULL DEFAULT 0 CHECK (in_title_zone IN (0, 1))
) STRICT;

CREATE INDEX idx_ios_novel_search_purify_rules_order ON ios_novel_search_purify_rules(sort_order, rule_id);
