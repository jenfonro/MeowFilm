-- Windows desktop shell appearance, window close behavior, media shortcut bindings, and file grants.
CREATE TABLE windows_app_appearance (
    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
    theme_color TEXT NOT NULL CHECK (theme_color GLOB '#[0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]')
) STRICT;

CREATE TABLE windows_app_window (
    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
    close_behavior TEXT NOT NULL CHECK (close_behavior IN ('ask', 'minimizeToTray', 'exit'))
) STRICT;

CREATE TABLE windows_app_media_controls (
    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
    global_enabled INTEGER NOT NULL CHECK (global_enabled IN (0, 1)),
    system_media_enabled INTEGER NOT NULL CHECK (system_media_enabled IN (0, 1))
) STRICT;

CREATE TABLE windows_app_media_bindings (
    action TEXT PRIMARY KEY NOT NULL,
    position INTEGER NOT NULL CHECK (position >= 0),
    local_key TEXT,
    local_modifiers INTEGER,
    global_key TEXT,
    global_modifiers INTEGER,
    CHECK ((local_key IS NULL) = (local_modifiers IS NULL)),
    CHECK ((global_key IS NULL) = (global_modifiers IS NULL))
) STRICT;

CREATE TABLE windows_file_grants (
    grant_id TEXT PRIMARY KEY NOT NULL,
    position INTEGER NOT NULL CHECK (position >= 0),
    file_path TEXT NOT NULL CHECK (length(trim(file_path)) > 0),
    title TEXT NOT NULL DEFAULT ''
) STRICT;

CREATE INDEX idx_windows_file_grants_order ON windows_file_grants(position, grant_id);

CREATE TABLE windows_app_search_history (
    query_text TEXT PRIMARY KEY NOT NULL CHECK (length(trim(query_text)) > 0),
    used_at_ms INTEGER NOT NULL CHECK (used_at_ms >= 0)
) STRICT;

CREATE INDEX idx_windows_app_search_history_recent ON windows_app_search_history(used_at_ms DESC, query_text);

CREATE TABLE windows_film_player_preferences (
    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
    default_rate REAL NOT NULL DEFAULT 1 CHECK (default_rate > 0)
) STRICT;
