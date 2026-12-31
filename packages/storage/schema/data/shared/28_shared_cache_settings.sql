-- Shared native App image cache capacity settings (Windows & iOS).
CREATE TABLE app_cache_settings (
    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
    image_cache_limit_mb INTEGER NOT NULL DEFAULT 0 CHECK (image_cache_limit_mb BETWEEN 0 AND 1048576),
    film_video_cache_limit_mb INTEGER NOT NULL DEFAULT 1024 CHECK (film_video_cache_limit_mb BETWEEN 0 AND 1048576),
    film_video_memory_buffer_mb INTEGER CHECK (film_video_memory_buffer_mb IS NULL OR film_video_memory_buffer_mb BETWEEN 32 AND 4096)
) STRICT;
