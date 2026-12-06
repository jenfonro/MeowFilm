-- Windows-owned native novel source configurations (pushed to source-runtime via library.apply).
CREATE TABLE windows_novel_sources (
    installation_id TEXT PRIMARY KEY NOT NULL,
    position INTEGER NOT NULL CHECK (position >= 0),
    revision INTEGER NOT NULL CHECK (revision >= 1),
    name TEXT NOT NULL,
    source_url TEXT NOT NULL,
    source_group TEXT NOT NULL DEFAULT '',
    sort_order INTEGER NOT NULL DEFAULT 0,
    enabled INTEGER NOT NULL CHECK (enabled IN (0, 1)),
    enabled_explore INTEGER NOT NULL CHECK (enabled_explore IN (0, 1)),
    protocol TEXT NOT NULL
) STRICT;

CREATE INDEX idx_windows_novel_sources_order ON windows_novel_sources(position, installation_id);

-- Bounded third-party novel source definition value tree.
CREATE TABLE windows_novel_source_definition_nodes (
    installation_id TEXT NOT NULL REFERENCES windows_novel_sources(installation_id) ON DELETE CASCADE,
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
        REFERENCES windows_novel_source_definition_nodes(installation_id, node_id)
) STRICT;

CREATE INDEX idx_windows_novel_source_definition_nodes_parent ON windows_novel_source_definition_nodes(installation_id, parent_id);

-- Windows-specific novel bookshelf ordering, chapter metadata, and background image path.
CREATE TABLE windows_novel_book_extras (
    book_id TEXT PRIMARY KEY NOT NULL REFERENCES novel_books(book_id) ON DELETE CASCADE,
    position INTEGER NOT NULL DEFAULT 0 CHECK (position >= 0),
    chapter_count INTEGER NOT NULL DEFAULT 0 CHECK (chapter_count >= 0),
    content_signature TEXT NOT NULL DEFAULT '',
    book_revision INTEGER NOT NULL DEFAULT 0
) STRICT;

CREATE INDEX idx_windows_novel_book_extras_order ON windows_novel_book_extras(position);

CREATE TABLE windows_novel_reading_background (
    singleton INTEGER PRIMARY KEY CHECK (singleton = 1) REFERENCES novel_reading_settings(singleton) ON DELETE CASCADE,
    background_image_path TEXT NOT NULL
) STRICT;
