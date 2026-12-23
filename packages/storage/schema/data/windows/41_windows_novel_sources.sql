-- Windows-specific novel bookshelf ordering and chapter metadata.
CREATE TABLE windows_novel_book_extras (
    book_id TEXT PRIMARY KEY NOT NULL REFERENCES novel_books(book_id) ON DELETE CASCADE,
    position INTEGER NOT NULL DEFAULT 0 CHECK (position >= 0),
    chapter_count INTEGER NOT NULL DEFAULT 0 CHECK (chapter_count >= 0),
    content_signature TEXT NOT NULL DEFAULT '',
    book_revision INTEGER NOT NULL DEFAULT 0,
    subline_ratio REAL NOT NULL DEFAULT 0 CHECK (subline_ratio >= 0 AND subline_ratio <= 1),
    in_title_zone INTEGER NOT NULL DEFAULT 0 CHECK (in_title_zone IN (0, 1))
) STRICT;

CREATE INDEX idx_windows_novel_book_extras_order ON windows_novel_book_extras(position);

CREATE TABLE windows_novel_preferences (
    singleton INTEGER PRIMARY KEY NOT NULL CHECK (singleton = 1),
    auto_switch_source INTEGER NOT NULL DEFAULT 1 CHECK (auto_switch_source IN (0, 1)),
    click_zones_csv TEXT NOT NULL DEFAULT 'prev,menu,next,prev,menu,next,prev,menu,next',
    animate_ms INTEGER NOT NULL DEFAULT 220 CHECK (animate_ms >= 0 AND animate_ms <= 500),
    brightness INTEGER NOT NULL DEFAULT 100 CHECK (brightness >= 20 AND brightness <= 100),
    font_weight INTEGER NOT NULL DEFAULT 400 CHECK (font_weight >= 100 AND font_weight <= 900),
    letter_spacing REAL NOT NULL DEFAULT 0,
    title_size REAL NOT NULL DEFAULT 26 CHECK (title_size > 0),
    title_top_spacing REAL NOT NULL DEFAULT 12 CHECK (title_top_spacing >= 0),
    title_bottom_spacing REAL NOT NULL DEFAULT 20 CHECK (title_bottom_spacing >= 0),
    paragraph_indent INTEGER NOT NULL DEFAULT 2 CHECK (paragraph_indent >= 0 AND paragraph_indent <= 6),
    tip_header_left TEXT NOT NULL DEFAULT 'title',
    tip_header_center TEXT NOT NULL DEFAULT 'none',
    tip_header_right TEXT NOT NULL DEFAULT 'none',
    tip_footer_left TEXT NOT NULL DEFAULT 'chapter',
    tip_footer_center TEXT NOT NULL DEFAULT 'none',
    tip_footer_right TEXT NOT NULL DEFAULT 'progress',
    header_show_divider INTEGER NOT NULL DEFAULT 0 CHECK (header_show_divider IN (0, 1)),
    footer_show_divider INTEGER NOT NULL DEFAULT 0 CHECK (footer_show_divider IN (0, 1))
) STRICT;

CREATE TABLE windows_novel_search_clean_rules (
    rule_id TEXT PRIMARY KEY NOT NULL CHECK (length(rule_id) > 0),
    position INTEGER NOT NULL DEFAULT 0 CHECK (position >= 0),
    pattern TEXT NOT NULL CHECK (length(pattern) > 0),
    replacement TEXT NOT NULL DEFAULT '',
    is_regex INTEGER NOT NULL DEFAULT 1 CHECK (is_regex IN (0, 1)),
    is_enabled INTEGER NOT NULL DEFAULT 1 CHECK (is_enabled IN (0, 1)),
    timeout_ms INTEGER NOT NULL DEFAULT 3000 CHECK (timeout_ms > 0)
) STRICT;

CREATE INDEX idx_windows_novel_search_clean_rules_order ON windows_novel_search_clean_rules(position);
