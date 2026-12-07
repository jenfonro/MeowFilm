-- Windows-specific novel bookshelf ordering and chapter metadata.
CREATE TABLE windows_novel_book_extras (
    book_id TEXT PRIMARY KEY NOT NULL REFERENCES novel_books(book_id) ON DELETE CASCADE,
    position INTEGER NOT NULL DEFAULT 0 CHECK (position >= 0),
    chapter_count INTEGER NOT NULL DEFAULT 0 CHECK (chapter_count >= 0),
    content_signature TEXT NOT NULL DEFAULT '',
    book_revision INTEGER NOT NULL DEFAULT 0
) STRICT;

CREATE INDEX idx_windows_novel_book_extras_order ON windows_novel_book_extras(position);
