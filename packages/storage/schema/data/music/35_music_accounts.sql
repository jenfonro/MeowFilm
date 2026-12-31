-- Shared native music platform credentials and account profiles.
CREATE TABLE music_accounts (
    share_enabled INTEGER NOT NULL DEFAULT 0 CHECK (share_enabled IN (0, 1)),
    platform TEXT PRIMARY KEY NOT NULL CHECK (platform IN ('wy', 'tx', 'kg')),
    generation INTEGER NOT NULL CHECK (generation >= 1),
    cookie TEXT,
    scope TEXT,
    validated_at_ms INTEGER,
    profile_platform TEXT,
    profile_user_id TEXT,
    profile_display_name TEXT,
    profile_avatar TEXT,
    CHECK (
        (cookie IS NULL AND scope IS NULL AND validated_at_ms IS NULL
            AND profile_platform IS NULL AND profile_user_id IS NULL
            AND profile_display_name IS NULL AND profile_avatar IS NULL)
        OR (cookie IS NOT NULL AND scope IS NOT NULL
            AND (profile_platform IS NULL) = (profile_user_id IS NULL))
    )
) STRICT;
