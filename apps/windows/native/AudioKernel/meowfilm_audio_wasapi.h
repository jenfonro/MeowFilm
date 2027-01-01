#ifndef MEOWFILM_AUDIO_WASAPI_H
#define MEOWFILM_AUDIO_WASAPI_H

#include <stdint.h>
#include <wchar.h>

#ifdef __cplusplus
extern "C" {
#endif

#ifdef MEOW_AUDIO_WASAPI_EXPORTS
#define MEOW_AUDIO_API __declspec(dllexport)
#else
#define MEOW_AUDIO_API __declspec(dllimport)
#endif

#define MEOW_AUDIO_WASAPI_ABI_VERSION 1u

enum meow_audio_output_state {
    MEOW_AUDIO_STATE_PAUSED = 0,
    MEOW_AUDIO_STATE_PLAYING = 1,
    MEOW_AUDIO_STATE_DRAINED = 2,
    MEOW_AUDIO_STATE_DEVICE_INVALIDATED = 3,
    MEOW_AUDIO_STATE_FAILED = 4
};

enum meow_audio_endpoint_event_kind {
    MEOW_AUDIO_ENDPOINT_DEFAULT_CHANGED = 1,
    MEOW_AUDIO_ENDPOINT_STATE_CHANGED = 2,
    MEOW_AUDIO_ENDPOINT_ADDED = 3,
    MEOW_AUDIO_ENDPOINT_REMOVED = 4
};

typedef struct meow_audio_endpoint_monitor meow_audio_endpoint_monitor;
typedef struct meow_audio_output meow_audio_output;

typedef struct meow_audio_output_status {
    uint32_t state;
    uint32_t is_buffering;
    uint32_t first_frame_rendered;
    int32_t last_hresult;
    uint64_t underrun_count;
    int64_t last_underrun_unix_ms;
    uint64_t written_frames;
    uint64_t rendered_frames;
    uint64_t buffered_frames;
    double media_position_seconds;
    double buffered_seconds;
} meow_audio_output_status;

typedef void (*meow_audio_endpoint_callback)(
    uint32_t event_kind,
    const wchar_t* device_id,
    uint32_t state_flags,
    void* user_data);

MEOW_AUDIO_API uint32_t meow_audio_wasapi_abi_version(void);
MEOW_AUDIO_API const char* meow_audio_wasapi_build_identity(void);

MEOW_AUDIO_API int32_t meow_audio_endpoint_monitor_create(
    meow_audio_endpoint_callback callback,
    void* user_data,
    meow_audio_endpoint_monitor** out_monitor);

MEOW_AUDIO_API void meow_audio_endpoint_monitor_destroy(
    meow_audio_endpoint_monitor* monitor);

MEOW_AUDIO_API int32_t meow_audio_output_create(
    uint32_t sample_rate,
    uint32_t channels,
    uint32_t ring_capacity_frames,
    const wchar_t* display_name,
    const wchar_t* icon_path,
    void* state_event_handle,
    void* space_available_event,
    meow_audio_output** out_output);

MEOW_AUDIO_API const wchar_t* meow_audio_output_device_id(
    const meow_audio_output* output);

MEOW_AUDIO_API uint32_t meow_audio_output_write(
    meow_audio_output* output,
    const float* interleaved_frames,
    uint32_t frame_count);

MEOW_AUDIO_API void meow_audio_output_mark_eof(
    meow_audio_output* output);

MEOW_AUDIO_API int32_t meow_audio_output_start(
    meow_audio_output* output);

MEOW_AUDIO_API int32_t meow_audio_output_pause(
    meow_audio_output* output);

MEOW_AUDIO_API int32_t meow_audio_output_flush(
    meow_audio_output* output);

MEOW_AUDIO_API int32_t meow_audio_output_set_volume(
    meow_audio_output* output,
    float volume);

MEOW_AUDIO_API void meow_audio_output_get_status(
    const meow_audio_output* output,
    meow_audio_output_status* out_status);

MEOW_AUDIO_API void meow_audio_output_stop_immediate(
    meow_audio_output* output);

MEOW_AUDIO_API void meow_audio_output_destroy(
    meow_audio_output* output);

#ifdef __cplusplus
}
#endif

#endif
