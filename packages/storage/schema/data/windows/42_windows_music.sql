-- Windows-specific permanent music FM preferences, feedback outbox, network playlists, sync state, policy revisions, desktop lyrics, and user-imported local lyrics.
CREATE TABLE windows_music_fm_preferences (
    account_id TEXT PRIMARY KEY NOT NULL,
    mode TEXT NOT NULL,
    submode TEXT,
    rule_id TEXT,
    tab_tag_id TEXT
) STRICT;

CREATE TABLE windows_music_feedback_outbox (
    playback_id TEXT PRIMARY KEY NOT NULL,
    position INTEGER NOT NULL CHECK (position >= 0),
    consent_revision INTEGER NOT NULL CHECK (consent_revision >= 0),
    recording_id TEXT NOT NULL,
    source TEXT,
    source_id TEXT,
    algorithm TEXT,
    start_confirmed INTEGER NOT NULL CHECK (start_confirmed IN (0, 1)),
    play_scene TEXT,
    account_scope TEXT NOT NULL,
    account_user_id TEXT NOT NULL,
    start_event_id TEXT,
    start_at_ms INTEGER CHECK (start_at_ms IS NULL OR start_at_ms >= 0),
    start_inflight INTEGER CHECK (start_inflight IS NULL OR start_inflight IN (0, 1)),
    start_position_sec REAL CHECK (start_position_sec IS NULL OR start_position_sec >= 0),
    start_realtime_sec REAL CHECK (start_realtime_sec IS NULL OR start_realtime_sec >= 0),
    start_reason TEXT,
    start_rate REAL CHECK (start_rate IS NULL OR start_rate > 0),
    end_event_id TEXT,
    end_at_ms INTEGER CHECK (end_at_ms IS NULL OR end_at_ms >= 0),
    end_inflight INTEGER CHECK (end_inflight IS NULL OR end_inflight IN (0, 1)),
    end_position_sec REAL CHECK (end_position_sec IS NULL OR end_position_sec >= 0),
    end_realtime_sec REAL CHECK (end_realtime_sec IS NULL OR end_realtime_sec >= 0),
    end_reason TEXT,
    end_rate REAL CHECK (end_rate IS NULL OR end_rate > 0),
    CHECK ((start_event_id IS NULL AND start_at_ms IS NULL AND start_inflight IS NULL AND start_position_sec IS NULL AND start_realtime_sec IS NULL AND start_reason IS NULL AND start_rate IS NULL) OR (start_event_id IS NOT NULL AND start_at_ms IS NOT NULL)),
    CHECK ((end_event_id IS NULL AND end_at_ms IS NULL AND end_inflight IS NULL AND end_position_sec IS NULL AND end_realtime_sec IS NULL AND end_reason IS NULL AND end_rate IS NULL) OR (end_event_id IS NOT NULL AND end_at_ms IS NOT NULL))
) STRICT;

CREATE INDEX idx_windows_music_feedback_order ON windows_music_feedback_outbox(position);

CREATE TABLE windows_music_network_playlists (
    scope TEXT NOT NULL REFERENCES music_library_state(scope) ON DELETE CASCADE,
    playlist_id TEXT NOT NULL,
    position INTEGER NOT NULL CHECK (position >= 0),
    platform TEXT NOT NULL,
    remote_id TEXT NOT NULL,
    name TEXT NOT NULL,
    cover TEXT NOT NULL DEFAULT '',
    song_count INTEGER NOT NULL DEFAULT 0 CHECK (song_count >= 0),
    revision INTEGER NOT NULL DEFAULT 0 CHECK (revision >= 0),
    present INTEGER NOT NULL DEFAULT 1 CHECK (present IN (0, 1)),
    sub_account_id TEXT,
    sub_present INTEGER CHECK (sub_present IS NULL OR sub_present IN (0, 1)),
    sub_list_id TEXT,
    sub_creator_id TEXT,
    sub_creator_list_id TEXT,
    intent_account_id TEXT,
    intent_present INTEGER CHECK (intent_present IS NULL OR intent_present IN (0, 1)),
    PRIMARY KEY (scope, playlist_id)
) STRICT;

CREATE INDEX idx_windows_music_network_playlists_order ON windows_music_network_playlists(scope, position);

CREATE TABLE windows_music_sync_state (
    scope TEXT PRIMARY KEY NOT NULL,
    revision INTEGER NOT NULL DEFAULT 0 CHECK (revision BETWEEN 0 AND 9007199254740991),
    pending_platform TEXT,
    pending_account_id TEXT,
    pending_account_scope TEXT,
    pending_collection_id TEXT,
    pending_remote_id TEXT,
    pending_operation TEXT,
    pending_before_present INTEGER CHECK (pending_before_present IS NULL OR pending_before_present IN (0, 1)),
    pending_desired_present INTEGER CHECK (pending_desired_present IS NULL OR pending_desired_present IN (0, 1)),
    pending_name TEXT,
    pending_acknowledged_id TEXT,
    pending_acknowledged_name TEXT,
    pending_system_default INTEGER CHECK (pending_system_default IS NULL OR pending_system_default IN (0, 1)),
    pending_from_overwrite INTEGER CHECK (pending_from_overwrite IS NULL OR pending_from_overwrite IN (0, 1)),
    pending_locator_list_id TEXT,
    pending_locator_creator_id TEXT,
    pending_locator_creator_list_id TEXT,
    confirmation_token TEXT,
    confirmation_code TEXT,
    confirmation_count INTEGER CHECK (confirmation_count IS NULL OR confirmation_count >= 0),
    confirmation_platform TEXT,
    confirmation_account_id TEXT,
    confirmation_account_scope TEXT,
    status_phase TEXT,
    status_at_ms INTEGER,
    status_code TEXT,
    CHECK ((pending_platform IS NULL AND pending_account_id IS NULL AND pending_account_scope IS NULL AND pending_collection_id IS NULL AND pending_remote_id IS NULL AND pending_operation IS NULL AND pending_before_present IS NULL AND pending_desired_present IS NULL AND pending_name IS NULL AND pending_acknowledged_id IS NULL AND pending_acknowledged_name IS NULL AND pending_system_default IS NULL AND pending_from_overwrite IS NULL AND pending_locator_list_id IS NULL AND pending_locator_creator_id IS NULL AND pending_locator_creator_list_id IS NULL) OR (pending_platform IS NOT NULL AND pending_account_id IS NOT NULL AND pending_account_scope IS NOT NULL AND pending_collection_id IS NOT NULL AND pending_remote_id IS NOT NULL AND pending_operation IS NOT NULL)),
    CHECK ((confirmation_token IS NULL AND confirmation_code IS NULL AND confirmation_count IS NULL AND confirmation_platform IS NULL AND confirmation_account_id IS NULL AND confirmation_account_scope IS NULL) OR (confirmation_token IS NOT NULL AND confirmation_code IS NOT NULL AND confirmation_count IS NOT NULL AND confirmation_count >= 0 AND confirmation_platform IS NOT NULL AND confirmation_account_id IS NOT NULL AND confirmation_account_scope IS NOT NULL)),
    CHECK ((status_phase IS NULL AND status_at_ms IS NULL AND status_code IS NULL) OR (status_phase IS NOT NULL AND status_at_ms IS NOT NULL AND status_at_ms >= 0))
) STRICT;

CREATE TABLE windows_music_sync_platforms (
    scope TEXT NOT NULL REFERENCES windows_music_sync_state(scope) ON DELETE CASCADE,
    platform TEXT NOT NULL,
    favorites INTEGER NOT NULL CHECK (favorites IN (0, 1)),
    playlists INTEGER NOT NULL CHECK (playlists IN (0, 1)),
    account_id TEXT,
    account_scope TEXT,
    approved_confirmation_token TEXT,
    overwrite_favorites_digest TEXT,
    overwrite_playlists_digest TEXT,
    PRIMARY KEY (scope, platform)
) STRICT;

CREATE TABLE windows_music_sync_pending_items (
    scope TEXT NOT NULL REFERENCES windows_music_sync_state(scope) ON DELETE CASCADE,
    list_kind TEXT NOT NULL CHECK (list_kind IN ('before', 'desired', 'ids', 'directory')),
    position INTEGER NOT NULL CHECK (position >= 0),
    item_value TEXT NOT NULL,
    PRIMARY KEY (scope, list_kind, position)
) STRICT;

CREATE TABLE windows_music_sync_issues (
    scope TEXT NOT NULL REFERENCES windows_music_sync_state(scope) ON DELETE CASCADE,
    position INTEGER NOT NULL CHECK (position >= 0),
    platform TEXT,
    collection_id TEXT,
    code TEXT NOT NULL,
    PRIMARY KEY (scope, position)
) STRICT;

CREATE TABLE windows_music_policy_revisions (
    scope TEXT NOT NULL REFERENCES music_playback_settings(scope) ON DELETE CASCADE,
    policy_area TEXT NOT NULL CHECK (policy_area IN ('online', 'quality', 'official', 'metadata', 'exclusions')),
    revision INTEGER NOT NULL DEFAULT 0 CHECK (revision BETWEEN 0 AND 9007199254740991),
    PRIMARY KEY (scope, policy_area)
) STRICT;

CREATE TABLE windows_music_desktop_lyrics (
    scope TEXT PRIMARY KEY NOT NULL,
    revision INTEGER NOT NULL DEFAULT 0 CHECK (revision BETWEEN 0 AND 9007199254740991),
    layout TEXT NOT NULL CHECK (layout IN ('single', 'double')),
    normal_color TEXT NOT NULL,
    highlight_color TEXT NOT NULL,
    geom_monitor TEXT,
    geom_x REAL,
    geom_y REAL,
    geom_width REAL,
    geom_height REAL,
    CHECK ((geom_monitor IS NULL AND geom_x IS NULL AND geom_y IS NULL AND geom_width IS NULL AND geom_height IS NULL) OR (geom_monitor IS NOT NULL AND geom_x IS NOT NULL AND geom_y IS NOT NULL AND geom_width IS NOT NULL AND geom_height IS NOT NULL))
) STRICT;

CREATE TABLE windows_music_lyric_preferences (
    scope TEXT PRIMARY KEY NOT NULL CHECK (length(trim(scope)) > 0),
    show_translation INTEGER NOT NULL DEFAULT 1 CHECK (show_translation IN (0, 1))
) STRICT;

CREATE TABLE windows_music_song_local_files (
    song_id TEXT PRIMARY KEY NOT NULL REFERENCES music_songs(song_id) ON DELETE CASCADE,
    local_file_id TEXT NOT NULL
) STRICT;

CREATE INDEX idx_windows_music_song_local_file_id ON windows_music_song_local_files(local_file_id);

CREATE TABLE windows_music_play_context_extras (
    context_id TEXT PRIMARY KEY NOT NULL REFERENCES music_play_contexts(context_id) ON DELETE CASCADE,
    playlist_id TEXT,
    source_platform TEXT,
    heartbeat_playlist_id TEXT,
    heartbeat_account_id TEXT
) STRICT;

CREATE TABLE windows_music_queue_source_kind (
    scope TEXT PRIMARY KEY NOT NULL REFERENCES music_queue_state(scope) ON DELETE CASCADE,
    source_kind TEXT NOT NULL
) STRICT;

CREATE TABLE windows_music_history_playlist_source_kind (
    scope TEXT NOT NULL,
    playlist_id TEXT NOT NULL,
    source_kind TEXT NOT NULL,
    PRIMARY KEY (scope, playlist_id),
    FOREIGN KEY (scope, playlist_id) REFERENCES music_history_playlists(scope, playlist_id) ON DELETE CASCADE
) STRICT;

CREATE TABLE windows_music_local_lyrics (
    scope TEXT NOT NULL,
    song_id TEXT NOT NULL REFERENCES music_songs(song_id),
    position INTEGER NOT NULL CHECK (position >= 0),
    content_hash TEXT NOT NULL,
    PRIMARY KEY (scope, song_id)
) STRICT;

CREATE INDEX idx_windows_music_local_lyrics_song ON windows_music_local_lyrics(song_id);

CREATE TABLE windows_music_local_lyric_lines (
    scope TEXT NOT NULL,
    song_id TEXT NOT NULL,
    line_index INTEGER NOT NULL CHECK (line_index >= 0),
    time_sec REAL NOT NULL,
    text TEXT NOT NULL,
    translation TEXT,
    romanization TEXT,
    end_sec REAL,
    PRIMARY KEY (scope, song_id, line_index),
    FOREIGN KEY (scope, song_id) REFERENCES windows_music_local_lyrics(scope, song_id) ON DELETE CASCADE
) STRICT;

CREATE TABLE windows_music_local_lyric_words (
    scope TEXT NOT NULL,
    song_id TEXT NOT NULL,
    line_index INTEGER NOT NULL,
    word_index INTEGER NOT NULL CHECK (word_index >= 0),
    time_sec REAL NOT NULL,
    text TEXT NOT NULL,
    duration_sec REAL NOT NULL,
    offset_sec REAL,
    PRIMARY KEY (scope, song_id, line_index, word_index),
    FOREIGN KEY (scope, song_id, line_index)
        REFERENCES windows_music_local_lyric_lines(scope, song_id, line_index) ON DELETE CASCADE
) STRICT;

CREATE TABLE windows_music_recommendation_checkpoints (
    scope TEXT NOT NULL REFERENCES music_queue_state(scope) ON DELETE CASCADE,
    checkpoint_id TEXT NOT NULL,
    current_id TEXT,
    serial INTEGER NOT NULL DEFAULT 0 CHECK (serial >= 0),
    revision INTEGER NOT NULL DEFAULT 0 CHECK (revision BETWEEN 0 AND 9007199254740991),
    source_id TEXT,
    source_title TEXT,
    source_platform TEXT,
    source_kind TEXT,
    PRIMARY KEY (scope, checkpoint_id)
) STRICT;

CREATE TABLE windows_music_recommendation_checkpoint_entries (
    scope TEXT NOT NULL,
    checkpoint_id TEXT NOT NULL,
    entry_id TEXT NOT NULL,
    position INTEGER NOT NULL CHECK (position >= 0),
    song_id TEXT NOT NULL REFERENCES music_songs(song_id),
    context_id TEXT REFERENCES music_play_contexts(context_id),
    PRIMARY KEY (scope, checkpoint_id, entry_id),
    FOREIGN KEY (scope, checkpoint_id)
        REFERENCES windows_music_recommendation_checkpoints(scope, checkpoint_id) ON DELETE CASCADE
) STRICT;

CREATE INDEX idx_windows_music_rec_cp_entries_order ON windows_music_recommendation_checkpoint_entries(scope, checkpoint_id, position);
CREATE INDEX idx_windows_music_rec_cp_entries_song ON windows_music_recommendation_checkpoint_entries(song_id);
CREATE INDEX idx_windows_music_rec_cp_entries_context ON windows_music_recommendation_checkpoint_entries(context_id);

CREATE TABLE windows_music_recommendation_checkpoint_lists (
    scope TEXT NOT NULL,
    checkpoint_id TEXT NOT NULL,
    list_kind TEXT NOT NULL CHECK (list_kind IN ('priority', 'history', 'failed')),
    position INTEGER NOT NULL CHECK (position >= 0),
    item_value TEXT NOT NULL,
    PRIMARY KEY (scope, checkpoint_id, list_kind, position),
    FOREIGN KEY (scope, checkpoint_id)
        REFERENCES windows_music_recommendation_checkpoints(scope, checkpoint_id) ON DELETE CASCADE
) STRICT;

CREATE TABLE windows_music_recommendation_sessions (
    scope TEXT PRIMARY KEY NOT NULL REFERENCES music_queue_state(scope) ON DELETE CASCADE,
    session_id TEXT NOT NULL,
    kind TEXT NOT NULL CHECK (kind IN ('similar', 'heartbeat', 'queue')),
    platform TEXT NOT NULL,
    source_type TEXT NOT NULL DEFAULT '',
    seed TEXT NOT NULL DEFAULT '',
    fixed_seed TEXT NOT NULL DEFAULT '',
    restore INTEGER NOT NULL DEFAULT 0 CHECK (restore IN (0, 1)),
    continue_enabled INTEGER NOT NULL DEFAULT 0 CHECK (continue_enabled IN (0, 1)),
    exhausted INTEGER NOT NULL DEFAULT 0 CHECK (exhausted IN (0, 1)),
    offset_val INTEGER NOT NULL DEFAULT 0 CHECK (offset_val >= 0),
    batch INTEGER NOT NULL DEFAULT 0 CHECK (batch >= 0),
    recommendation_started INTEGER NOT NULL DEFAULT 0 CHECK (recommendation_started IN (0, 1)),
    checkpoint_id TEXT NOT NULL DEFAULT '',
    heartbeat_entry TEXT,
    heartbeat_playlist_id TEXT,
    heartbeat_start_music_id TEXT,
    heartbeat_song_id TEXT,
    heartbeat_from_home INTEGER CHECK (heartbeat_from_home IS NULL OR heartbeat_from_home IN (0, 1)),
    heartbeat_count INTEGER,
    heartbeat_account_id TEXT
) STRICT;

CREATE TABLE windows_music_recommendation_session_lists (
    scope TEXT NOT NULL REFERENCES windows_music_recommendation_sessions(scope) ON DELETE CASCADE,
    list_kind TEXT NOT NULL CHECK (list_kind IN ('source_ids', 'attempted')),
    position INTEGER NOT NULL CHECK (position >= 0),
    item_value TEXT NOT NULL,
    PRIMARY KEY (scope, list_kind, position)
) STRICT;
