-- Shared native novel source configurations and bounded definition trees.
CREATE TABLE novel_sources (
    installation_id TEXT PRIMARY KEY NOT NULL,
    position INTEGER NOT NULL CHECK (position >= 0),
    revision INTEGER NOT NULL CHECK (revision >= 1),
    name TEXT NOT NULL,
    source_url TEXT NOT NULL DEFAULT '',
    source_group TEXT NOT NULL DEFAULT '',
    sort_order REAL NOT NULL DEFAULT 0 CHECK (sort_order = sort_order AND sort_order > -1e308 AND sort_order < 1e308),
    enabled INTEGER NOT NULL DEFAULT 1 CHECK (enabled IN (0, 1)),
    enabled_explore INTEGER NOT NULL DEFAULT 1 CHECK (enabled_explore IN (0, 1)),
    enabled_search INTEGER NOT NULL DEFAULT 1 CHECK (enabled_search IN (0, 1)),
    detection_result TEXT CHECK (detection_result IS NULL OR detection_result IN ('valid', 'explore_error', 'search_error', 'invalid')),
    detection_checked_at_ms INTEGER CHECK (detection_checked_at_ms IS NULL OR detection_checked_at_ms BETWEEN 0 AND 9007199254740991),
    protocol TEXT NOT NULL CHECK (protocol IN ('legado', 'qysg')),
    CHECK ((detection_result IS NULL) = (detection_checked_at_ms IS NULL))
) STRICT;

CREATE INDEX idx_novel_sources_order ON novel_sources(position, installation_id);

CREATE TABLE novel_source_probe_steps (
    installation_id TEXT NOT NULL,
    position INTEGER NOT NULL CHECK (position >= 0),
    operation TEXT NOT NULL,
    state TEXT NOT NULL,
    error TEXT,
    PRIMARY KEY (installation_id, position),
    FOREIGN KEY (installation_id)
        REFERENCES novel_sources(installation_id) ON DELETE CASCADE
) STRICT;

-- Bounded third-party novel source definition value tree.
CREATE TABLE novel_source_definition_nodes (
    installation_id TEXT NOT NULL REFERENCES novel_sources(installation_id) ON DELETE CASCADE,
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
    PRIMARY KEY (installation_id, node_id),
    FOREIGN KEY (installation_id, parent_id)
        REFERENCES novel_source_definition_nodes(installation_id, node_id)
) STRICT;

CREATE INDEX idx_novel_source_definition_nodes_parent ON novel_source_definition_nodes(installation_id, parent_id);

-- Shared native App novel bookshelf, reading progress, dynamic source variables, reading settings, and replacement rules (Windows & iOS).
CREATE TABLE novel_books (
    book_id TEXT PRIMARY KEY NOT NULL,
    installation_id TEXT NOT NULL,
    book_url TEXT NOT NULL,
    identity_key TEXT NOT NULL DEFAULT '',
    name TEXT NOT NULL,
    author TEXT NOT NULL DEFAULT '',
    toc_url TEXT NOT NULL DEFAULT '',
    cover_url TEXT NOT NULL DEFAULT '',
    intro TEXT NOT NULL DEFAULT '',
    latest_chapter_title TEXT NOT NULL DEFAULT '',
    on_shelf INTEGER NOT NULL CHECK (on_shelf IN (0, 1)),
    pinned_at_ms INTEGER,
    added_at_ms INTEGER NOT NULL DEFAULT 0,
    UNIQUE (installation_id, book_url)
) STRICT;

CREATE UNIQUE INDEX idx_novel_books_identity ON novel_books(identity_key) WHERE identity_key <> '';

CREATE TABLE novel_progress (
    book_id TEXT PRIMARY KEY NOT NULL REFERENCES novel_books(book_id) ON DELETE CASCADE,
    chapter_url TEXT NOT NULL,
    chapter_title TEXT NOT NULL,
    chapter_index INTEGER NOT NULL CHECK (chapter_index >= 0),
    block_index INTEGER NOT NULL CHECK (block_index >= 0),
    utf16_offset INTEGER NOT NULL CHECK (utf16_offset >= 0),
    ratio REAL NOT NULL CHECK (ratio BETWEEN 0 AND 1),
    read_at_ms INTEGER NOT NULL
) STRICT;

-- Third-party book source dynamic variable / extra attribute tree.
CREATE TABLE novel_book_variables (
    book_id TEXT NOT NULL REFERENCES novel_books(book_id) ON DELETE CASCADE,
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
    PRIMARY KEY (book_id, node_id),
    FOREIGN KEY (book_id, parent_id)
        REFERENCES novel_book_variables(book_id, node_id)
) STRICT;

CREATE INDEX idx_novel_book_variables_parent ON novel_book_variables(book_id, parent_id);

CREATE TABLE novel_reading_settings (
    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
    mode TEXT NOT NULL,
    font_size REAL NOT NULL,
    font_weight INTEGER NOT NULL DEFAULT 400 CHECK (font_weight >= 100 AND font_weight <= 900),
    font_family TEXT NOT NULL,
    line_spacing REAL NOT NULL,
    paragraph_spacing REAL NOT NULL,
    margin REAL NOT NULL,
    content_width REAL NOT NULL,
    conversion TEXT NOT NULL,
    theme INTEGER NOT NULL,
    foreground TEXT NOT NULL,
    background TEXT NOT NULL,
    auto_speed REAL NOT NULL,
    background_image_blob BLOB
) STRICT;

CREATE TABLE novel_rules (
    rule_id TEXT PRIMARY KEY NOT NULL,
    position INTEGER NOT NULL DEFAULT 0 CHECK (position >= 0),
    name TEXT NOT NULL,
    rule_group TEXT NOT NULL DEFAULT '',
    pattern TEXT NOT NULL,
    replacement TEXT NOT NULL DEFAULT '',
    is_regex INTEGER NOT NULL CHECK (is_regex IN (0, 1)),
    is_enabled INTEGER NOT NULL CHECK (is_enabled IN (0, 1)),
    scope_title INTEGER NOT NULL CHECK (scope_title IN (0, 1)),
    scope_content INTEGER NOT NULL CHECK (scope_content IN (0, 1)),
    scope TEXT NOT NULL DEFAULT '',
    exclude_scope TEXT NOT NULL DEFAULT '',
    sort_order INTEGER NOT NULL DEFAULT 0,
    timeout_ms INTEGER NOT NULL DEFAULT 3000 CHECK (timeout_ms > 0 AND timeout_ms <= 3000)
) STRICT;

CREATE INDEX idx_novel_rules_order ON novel_rules(position, rule_id);
