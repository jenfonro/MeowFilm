#ifndef MEOW_AUDIO_WASAPI_EXPORTS
#define MEOW_AUDIO_WASAPI_EXPORTS
#endif
#ifndef COBJMACROS
#define COBJMACROS
#endif

#include "meowfilm_audio_wasapi.h"

#include <audioclient.h>
#include <audiopolicy.h>
#include <avrt.h>
#include <malloc.h>
#include <math.h>
#include <mmdeviceapi.h>
#include <process.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <windows.h>

#ifndef MEOW_AUDIO_WASAPI_BUILD_IDENTITY
#define MEOW_AUDIO_WASAPI_BUILD_IDENTITY "dev"
#endif

#ifndef AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM
#define AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM 0x80000000
#endif

#ifndef AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY
#define AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY 0x08000000
#endif

static const GUID MEOW_IID_IUnknown = {
    0x00000000, 0x0000, 0x0000, { 0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46 }
};

static const GUID MEOW_CLSID_MMDeviceEnumerator = {
    0xBCDE0395, 0xE52F, 0x467C, { 0x8E, 0x3D, 0xC4, 0x57, 0x92, 0x91, 0x69, 0x2E }
};

static const GUID MEOW_IID_IMMDeviceEnumerator = {
    0xA95664D2, 0x9614, 0x4F35, { 0xA7, 0x46, 0xDE, 0x8D, 0xB6, 0x36, 0x17, 0xE6 }
};

static const GUID MEOW_IID_IMMNotificationClient = {
    0x7991EEC9, 0x7E89, 0x4D85, { 0x83, 0x90, 0x6C, 0x70, 0x3C, 0xEC, 0x60, 0xC0 }
};

static const GUID MEOW_IID_IAudioClient = {
    0x1CB9AD4C, 0xDBFA, 0x4C32, { 0xB1, 0x78, 0xC2, 0xF5, 0x68, 0xA7, 0x03, 0xB2 }
};

static const GUID MEOW_IID_IAudioClient2 = {
    0x726778CD, 0xF60A, 0x4EDA, { 0x82, 0xDE, 0xE4, 0x76, 0x10, 0xCD, 0x78, 0xAA }
};

static const GUID MEOW_IID_IAudioRenderClient = {
    0xF294ACFC, 0x3146, 0x4483, { 0xA7, 0xBF, 0xAD, 0xDC, 0xA7, 0xC2, 0x60, 0xE2 }
};

static const GUID MEOW_IID_IAudioClock = {
    0xCD63314F, 0x3FBA, 0x4A1B, { 0x81, 0x2C, 0xEF, 0x96, 0x35, 0x87, 0x28, 0xE7 }
};

static const GUID MEOW_IID_ISimpleAudioVolume = {
    0x87CE5498, 0x68D6, 0x44E5, { 0x92, 0x15, 0x6D, 0xA4, 0x7E, 0xF8, 0x83, 0xD8 }
};

static const GUID MEOW_IID_IAudioSessionControl = {
    0xF4B1A599, 0x7266, 0x4319, { 0xA8, 0xCA, 0xE7, 0x0A, 0xCB, 0x11, 0xE8, 0xCD }
};

static const GUID MEOW_KSDATAFORMAT_SUBTYPE_IEEE_FLOAT = {
    0x00000003, 0x0000, 0x0010, { 0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71 }
};

static int meow_guid_eq(const GUID* a, const GUID* b) {
    return memcmp(a, b, sizeof(GUID)) == 0;
}

static int64_t meow_unix_ms_now(void) {
    FILETIME ft;
    GetSystemTimeAsFileTime(&ft);
    ULARGE_INTEGER uli;
    uli.LowPart = ft.dwLowDateTime;
    uli.HighPart = ft.dwHighDateTime;
    return (int64_t)((uli.QuadPart - 116444736000000000ULL) / 10000ULL);
}

uint32_t meow_audio_wasapi_abi_version(void) {
    return MEOW_AUDIO_WASAPI_ABI_VERSION;
}

const char* meow_audio_wasapi_build_identity(void) {
    return MEOW_AUDIO_WASAPI_BUILD_IDENTITY;
}

/* ---------------- CoreAudio Endpoint Monitor ---------------- */

typedef struct meow_notification_client {
    IMMNotificationClient iface;
    atomic_long ref_count;
    SRWLOCK callback_lock;
    meow_audio_endpoint_callback callback;
    void* user_data;
} meow_notification_client;

struct meow_audio_endpoint_monitor {
    IMMDeviceEnumerator* enumerator;
    meow_notification_client* client;
    HANDLE thread, ready, stop;
    HRESULT init_hr;
};

static void meow_nc_notify(meow_notification_client* self, uint32_t kind, LPCWSTR id, uint32_t state) {
    AcquireSRWLockShared(&self->callback_lock);
    if (self->callback) self->callback(kind, id, state, self->user_data);
    ReleaseSRWLockShared(&self->callback_lock);
}

static HRESULT STDMETHODCALLTYPE meow_nc_query_interface(
    IMMNotificationClient* This,
    REFIID riid,
    void** ppvObject) {
    if (!ppvObject) return E_POINTER;
    if (meow_guid_eq(riid, &MEOW_IID_IUnknown) || meow_guid_eq(riid, &MEOW_IID_IMMNotificationClient)) {
        *ppvObject = This;
        This->lpVtbl->AddRef(This);
        return S_OK;
    }
    *ppvObject = NULL;
    return E_NOINTERFACE;
}

static ULONG STDMETHODCALLTYPE meow_nc_add_ref(IMMNotificationClient* This) {
    meow_notification_client* self = (meow_notification_client*)This;
    return (ULONG)atomic_fetch_add(&self->ref_count, 1) + 1u;
}

static ULONG STDMETHODCALLTYPE meow_nc_release(IMMNotificationClient* This) {
    meow_notification_client* self = (meow_notification_client*)This;
    ULONG next = (ULONG)atomic_fetch_sub(&self->ref_count, 1) - 1u;
    if (next == 0u) {
        free(self);
    }
    return next;
}

static HRESULT STDMETHODCALLTYPE meow_nc_on_device_state_changed(
    IMMNotificationClient* This,
    LPCWSTR pwstrDeviceId,
    DWORD dwNewState) {
    meow_notification_client* self = (meow_notification_client*)This;
    meow_nc_notify(self, MEOW_AUDIO_ENDPOINT_STATE_CHANGED, pwstrDeviceId, dwNewState);
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE meow_nc_on_device_added(
    IMMNotificationClient* This,
    LPCWSTR pwstrDeviceId) {
    meow_notification_client* self = (meow_notification_client*)This;
    meow_nc_notify(self, MEOW_AUDIO_ENDPOINT_ADDED, pwstrDeviceId, 0);
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE meow_nc_on_device_removed(
    IMMNotificationClient* This,
    LPCWSTR pwstrDeviceId) {
    meow_notification_client* self = (meow_notification_client*)This;
    meow_nc_notify(self, MEOW_AUDIO_ENDPOINT_REMOVED, pwstrDeviceId, DEVICE_STATE_NOTPRESENT);
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE meow_nc_on_default_device_changed(
    IMMNotificationClient* This,
    EDataFlow flow,
    ERole role,
    LPCWSTR pwstrDefaultDeviceId) {
    if (flow == eRender && role == eMultimedia) {
        meow_notification_client* self = (meow_notification_client*)This;
        meow_nc_notify(self, MEOW_AUDIO_ENDPOINT_DEFAULT_CHANGED, pwstrDefaultDeviceId, 0);
    }
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE meow_nc_on_property_value_changed(
    IMMNotificationClient* This,
    LPCWSTR pwstrDeviceId,
    const PROPERTYKEY key) {
    (void)This;
    (void)pwstrDeviceId;
    (void)key;
    return S_OK;
}

static IMMNotificationClientVtbl MEOW_NC_VTBL = {
    meow_nc_query_interface,
    meow_nc_add_ref,
    meow_nc_release,
    meow_nc_on_device_state_changed,
    meow_nc_on_device_added,
    meow_nc_on_device_removed,
    meow_nc_on_default_device_changed,
    meow_nc_on_property_value_changed
};

static unsigned __stdcall meow_endpoint_thread(void* arg) {
    meow_audio_endpoint_monitor* monitor = (meow_audio_endpoint_monitor*)arg;
    HRESULT com_hr = CoInitializeEx(NULL, COINIT_MULTITHREADED);
    HRESULT hr = com_hr;
    bool registered = false;
    if (SUCCEEDED(hr)) hr = CoCreateInstance(&MEOW_CLSID_MMDeviceEnumerator, NULL, CLSCTX_ALL,
        &MEOW_IID_IMMDeviceEnumerator, (void**)&monitor->enumerator);
    if (SUCCEEDED(hr)) {
        hr = IMMDeviceEnumerator_RegisterEndpointNotificationCallback(monitor->enumerator, &monitor->client->iface);
        registered = SUCCEEDED(hr);
    }
    monitor->init_hr = hr;
    SetEvent(monitor->ready);
    if (SUCCEEDED(hr)) WaitForSingleObject(monitor->stop, INFINITE);
    if (registered) IMMDeviceEnumerator_UnregisterEndpointNotificationCallback(monitor->enumerator, &monitor->client->iface);
    AcquireSRWLockExclusive(&monitor->client->callback_lock);
    monitor->client->callback = NULL;
    ReleaseSRWLockExclusive(&monitor->client->callback_lock);
    if (monitor->enumerator) IMMDeviceEnumerator_Release(monitor->enumerator);
    if (SUCCEEDED(com_hr)) CoUninitialize();
    return 0;
}

int32_t meow_audio_endpoint_monitor_create(
    meow_audio_endpoint_callback callback, void* user_data, meow_audio_endpoint_monitor** out_monitor) {
    if (!out_monitor) return E_POINTER;
    *out_monitor = NULL;
    meow_audio_endpoint_monitor* monitor = (meow_audio_endpoint_monitor*)calloc(1, sizeof(*monitor));
    if (!monitor) return E_OUTOFMEMORY;
    monitor->client = (meow_notification_client*)calloc(1, sizeof(*monitor->client));
    if (!monitor->client) { free(monitor); return E_OUTOFMEMORY; }
    monitor->client->iface.lpVtbl = &MEOW_NC_VTBL;
    atomic_init(&monitor->client->ref_count, 1L);
    InitializeSRWLock(&monitor->client->callback_lock);
    monitor->client->callback = callback;
    monitor->client->user_data = user_data;
    monitor->ready = CreateEventW(NULL, TRUE, FALSE, NULL);
    monitor->stop = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (!monitor->ready || !monitor->stop) {
        HRESULT hr = HRESULT_FROM_WIN32(GetLastError());
        meow_audio_endpoint_monitor_destroy(monitor);
        return hr;
    }
    monitor->thread = (HANDLE)_beginthreadex(NULL, 0, meow_endpoint_thread, monitor, 0, NULL);
    if (!monitor->thread) { meow_audio_endpoint_monitor_destroy(monitor); return E_FAIL; }
    WaitForSingleObject(monitor->ready, INFINITE);
    HRESULT hr = monitor->init_hr;
    if (FAILED(hr)) { meow_audio_endpoint_monitor_destroy(monitor); return hr; }
    *out_monitor = monitor;
    return S_OK;
}

void meow_audio_endpoint_monitor_destroy(meow_audio_endpoint_monitor* monitor) {
    if (!monitor) return;
    if (monitor->stop) SetEvent(monitor->stop);
    if (monitor->thread) { WaitForSingleObject(monitor->thread, INFINITE); CloseHandle(monitor->thread); }
    if (monitor->client) monitor->client->iface.lpVtbl->Release(&monitor->client->iface);
    if (monitor->ready) CloseHandle(monitor->ready);
    if (monitor->stop) CloseHandle(monitor->stop);
    free(monitor);
}

/* ---------------- Lock-Free SPSC + WASAPI Event Pump ---------------- */

struct meow_audio_output {
    uint32_t sample_rate;
    uint32_t channels;
    uint32_t ring_capacity_frames;
    float* ring_buffer;

    _Alignas(64) atomic_uint_fast64_t write_frames;
    _Alignas(64) atomic_uint_fast64_t read_frames;

    atomic_bool eof_marked;
    atomic_bool playing_requested;
    atomic_bool stop_requested;
    atomic_bool volume_dirty;
    atomic_uint_fast32_t requested_volume_bits;

    _Alignas(64) atomic_uint_fast32_t state;
    atomic_uint_fast32_t is_buffering;
    atomic_uint_fast32_t first_frame_rendered;
    atomic_int_fast32_t last_hresult;
    atomic_uint_fast64_t underrun_count;
    atomic_int_fast64_t last_underrun_unix_ms;
    atomic_uint_fast64_t rendered_frames;
    atomic_uint_fast64_t buffered_frames;
    atomic_uint_fast64_t media_position_bits;
    atomic_uint_fast64_t buffered_seconds_bits;

    HANDLE state_event_handle;
    HANDLE space_available_event;
    unsigned char* queued_media;
    CRITICAL_SECTION stop_lock;
    HANDLE stop_event;
    HANDLE sample_ready_event;
    HANDLE render_thread;
    HANDLE control_event;
    HANDLE control_done_event;
    HANDLE init_done_event;
    CRITICAL_SECTION control_lock;
    int control_cmd;
    HRESULT control_hr;
    HRESULT init_hr;
    const wchar_t* display_name;
    const wchar_t* icon_path;

    wchar_t* device_id;
    IAudioClient* audio_client;
    IAudioRenderClient* render_client;
    IAudioClock* audio_clock;
    ISimpleAudioVolume* session_volume;
    uint32_t buffer_frame_count;
    uint32_t fade_frames_remaining;
    uint32_t fade_frames_total;
    uint64_t clock_frequency;
};

enum { CMD_NONE, CMD_START, CMD_PAUSE, CMD_VOLUME, CMD_FLUSH };

static uint64_t meow_double_to_bits(double v) {
    uint64_t bits = 0;
    memcpy(&bits, &v, sizeof(bits));
    return bits;
}

static double meow_bits_to_double(uint64_t bits) {
    double v = 0.0;
    memcpy(&v, &bits, sizeof(v));
    return v;
}

static uint32_t meow_float_to_bits(float v) {
    uint32_t bits = 0;
    memcpy(&bits, &v, sizeof(bits));
    return bits;
}

static float meow_bits_to_float(uint32_t bits) {
    float v = 0.0f;
    memcpy(&v, &bits, sizeof(v));
    return v;
}

static void meow_signal_state_if_needed(
    meow_audio_output* output,
    uint32_t prev_state,
    uint32_t prev_buffering,
    uint32_t prev_first_frame) {
    uint32_t cur_state = (uint32_t)atomic_load_explicit(&output->state, memory_order_acquire);
    uint32_t cur_buffering = (uint32_t)atomic_load_explicit(&output->is_buffering, memory_order_acquire);
    uint32_t cur_first = (uint32_t)atomic_load_explicit(&output->first_frame_rendered, memory_order_acquire);
    if (output->state_event_handle &&
        (cur_state != prev_state || cur_buffering != prev_buffering || cur_first != prev_first_frame)) {
        SetEvent(output->state_event_handle);
    }
}

static void meow_ring_read(meow_audio_output* output, float* dst, uint32_t frames) {
    uint64_t r = atomic_load_explicit(&output->read_frames, memory_order_relaxed);
    uint32_t cap = output->ring_capacity_frames;
    uint32_t ch = output->channels;
    uint32_t idx = (uint32_t)(r % cap);
    uint32_t first = cap - idx;
    if (first > frames) first = frames;
    memcpy(dst, output->ring_buffer + (size_t)idx * ch, (size_t)first * ch * sizeof(float));
    if (frames > first) {
        memcpy(dst + (size_t)first * ch, output->ring_buffer, (size_t)(frames - first) * ch * sizeof(float));
    }
    atomic_store_explicit(&output->read_frames, r + frames, memory_order_release);
    if (output->space_available_event) SetEvent(output->space_available_event);
}

static unsigned __stdcall meow_render_thread_proc(void* arg) {
    meow_audio_output* output = (meow_audio_output*)arg;
    HRESULT thread_com = CoInitializeEx(NULL, COINIT_MULTITHREADED);
    HRESULT hr = SUCCEEDED(thread_com) ? S_OK : thread_com;
    IMMDeviceEnumerator* enumerator = NULL;
    IMMDevice* device = NULL;
    IAudioClient2* audio_client2 = NULL;
    IAudioSessionControl* session_control = NULL;
    LPWSTR raw_device_id = NULL;
    if (SUCCEEDED(hr)) {
        hr = CoCreateInstance(&MEOW_CLSID_MMDeviceEnumerator, NULL, CLSCTX_ALL,
            &MEOW_IID_IMMDeviceEnumerator, (void**)&enumerator);
    }
    if (SUCCEEDED(hr)) hr = IMMDeviceEnumerator_GetDefaultAudioEndpoint(enumerator, eRender, eMultimedia, &device);
    if (SUCCEEDED(hr) && SUCCEEDED(IMMDevice_GetId(device, &raw_device_id)) && raw_device_id) {
        size_t len = wcslen(raw_device_id);
        output->device_id = (wchar_t*)calloc(len + 1, sizeof(wchar_t));
        if (output->device_id) memcpy(output->device_id, raw_device_id, (len + 1) * sizeof(wchar_t));
        CoTaskMemFree(raw_device_id);
    }
    if (SUCCEEDED(hr)) hr = IMMDevice_Activate(device, &MEOW_IID_IAudioClient, CLSCTX_ALL, NULL, (void**)&output->audio_client);
    if (SUCCEEDED(hr) && SUCCEEDED(IAudioClient_QueryInterface(output->audio_client, &MEOW_IID_IAudioClient2, (void**)&audio_client2)) && audio_client2) {
        AudioClientProperties props; memset(&props, 0, sizeof(props)); props.cbSize = sizeof(props); props.eCategory = AudioCategory_Media;
        IAudioClient2_SetClientProperties(audio_client2, &props); IAudioClient2_Release(audio_client2); audio_client2 = NULL;
    }
    WAVEFORMATEXTENSIBLE fmt; memset(&fmt, 0, sizeof(fmt));
    fmt.Format.wFormatTag = WAVE_FORMAT_EXTENSIBLE; fmt.Format.nChannels = (WORD)output->channels;
    fmt.Format.nSamplesPerSec = output->sample_rate; fmt.Format.wBitsPerSample = 32;
    fmt.Format.nBlockAlign = (WORD)(output->channels * sizeof(float)); fmt.Format.nAvgBytesPerSec = output->sample_rate * fmt.Format.nBlockAlign;
    fmt.Format.cbSize = sizeof(WAVEFORMATEXTENSIBLE) - sizeof(WAVEFORMATEX); fmt.Samples.wValidBitsPerSample = 32;
    fmt.dwChannelMask = 0x3u; fmt.SubFormat = MEOW_KSDATAFORMAT_SUBTYPE_IEEE_FLOAT;
    DWORD flags = AUDCLNT_STREAMFLAGS_EVENTCALLBACK | AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY;
    REFERENCE_TIME duration = 160 * 10000;
    if (SUCCEEDED(hr)) hr = IAudioClient_Initialize(output->audio_client, AUDCLNT_SHAREMODE_SHARED, flags, duration, 0, &fmt.Format, NULL);
    if (SUCCEEDED(hr)) hr = IAudioClient_GetBufferSize(output->audio_client, &output->buffer_frame_count);
    if (SUCCEEDED(hr)) hr = IAudioClient_GetService(output->audio_client, &MEOW_IID_IAudioRenderClient, (void**)&output->render_client);
    if (SUCCEEDED(hr) && SUCCEEDED(IAudioClient_GetService(output->audio_client, &MEOW_IID_IAudioClock, (void**)&output->audio_clock)) && output->audio_clock) {
        UINT64 freq = 0; if (SUCCEEDED(IAudioClock_GetFrequency(output->audio_clock, &freq))) output->clock_frequency = freq;
    }
    if (SUCCEEDED(hr)) IAudioClient_GetService(output->audio_client, &MEOW_IID_ISimpleAudioVolume, (void**)&output->session_volume);
    if (SUCCEEDED(hr) && SUCCEEDED(IAudioClient_GetService(output->audio_client, &MEOW_IID_IAudioSessionControl, (void**)&session_control)) && session_control) {
        if (output->display_name && output->display_name[0]) IAudioSessionControl_SetDisplayName(session_control, output->display_name, NULL);
        if (output->icon_path && output->icon_path[0]) IAudioSessionControl_SetIconPath(session_control, output->icon_path, NULL);
        IAudioSessionControl_Release(session_control); session_control = NULL;
    }
    if (device) IMMDevice_Release(device);
    if (enumerator) IMMDeviceEnumerator_Release(enumerator);
    if (SUCCEEDED(hr)) hr = IAudioClient_SetEventHandle(output->audio_client, output->sample_ready_event);
    if (SUCCEEDED(hr)) {
        output->queued_media = (unsigned char*)calloc(output->buffer_frame_count, 1);
        if (!output->queued_media) hr = E_OUTOFMEMORY;
    }
    output->init_hr = hr;
    SetEvent(output->init_done_event);
    if (FAILED(hr)) {
        if (output->session_volume) { ISimpleAudioVolume_Release(output->session_volume); output->session_volume = NULL; }
        if (output->audio_clock) { IAudioClock_Release(output->audio_clock); output->audio_clock = NULL; }
        if (output->render_client) { IAudioRenderClient_Release(output->render_client); output->render_client = NULL; }
        if (output->audio_client) { IAudioClient_Release(output->audio_client); output->audio_client = NULL; }
        if (SUCCEEDED(thread_com)) CoUninitialize();
        return 0;
    }
    DWORD task_index = 0;
    HANDLE mmcss = AvSetMmThreadCharacteristicsW(L"Audio", &task_index);

    uint64_t submitted_frames = 0, consumed_frames = 0, consumed_media = 0;
    uint32_t prev_state = (uint32_t)atomic_load_explicit(&output->state, memory_order_acquire);
    uint32_t prev_buffering = (uint32_t)atomic_load_explicit(&output->is_buffering, memory_order_acquire);
    uint32_t prev_first = (uint32_t)atomic_load_explicit(&output->first_frame_rendered, memory_order_acquire);

    HANDLE waits[3] = { output->stop_event, output->control_event, output->sample_ready_event };

    for (;;) {
        DWORD wait_res = WaitForMultipleObjects(3, waits, FALSE, INFINITE);
        if (wait_res == WAIT_OBJECT_0 || atomic_load_explicit(&output->stop_requested, memory_order_acquire)) {
            break;
        }
        if (atomic_exchange_explicit(&output->volume_dirty, false, memory_order_acq_rel) && output->session_volume) {
            float vol = meow_bits_to_float((uint32_t)atomic_load_explicit(&output->requested_volume_bits, memory_order_acquire));
            HRESULT volume_hr = ISimpleAudioVolume_SetMasterVolume(output->session_volume, vol, NULL);
            if (FAILED(volume_hr)) {
                atomic_store(&output->last_hresult, volume_hr);
                atomic_store(&output->state, volume_hr == AUDCLNT_E_DEVICE_INVALIDATED ? MEOW_AUDIO_STATE_DEVICE_INVALIDATED : MEOW_AUDIO_STATE_FAILED);
                if (output->state_event_handle) SetEvent(output->state_event_handle);
            }
        }

        if (wait_res == WAIT_OBJECT_0 + 1) {
            int command = output->control_cmd;
            HRESULT command_hr = S_OK;
            if (command == CMD_START) {
                command_hr = IAudioClient_Start(output->audio_client);
                if (SUCCEEDED(command_hr) || command_hr == AUDCLNT_E_NOT_STOPPED) {
                    output->fade_frames_remaining = output->sample_rate * 3u / 1000u;
                    output->fade_frames_total = output->fade_frames_remaining;
                }
            } else if (command == CMD_PAUSE) {
                command_hr = IAudioClient_Stop(output->audio_client);
            } else if (command == CMD_FLUSH) {
                uint32_t cur_state = (uint32_t)atomic_load_explicit(&output->state, memory_order_acquire);
                if (cur_state == MEOW_AUDIO_STATE_DRAINED ||
                    cur_state == MEOW_AUDIO_STATE_DEVICE_INVALIDATED ||
                    cur_state == MEOW_AUDIO_STATE_FAILED) {
                    command_hr = cur_state == MEOW_AUDIO_STATE_DEVICE_INVALIDATED
                        ? AUDCLNT_E_DEVICE_INVALIDATED
                        : E_FAIL;
                } else {
                    command_hr = IAudioClient_Stop(output->audio_client);
                    if (SUCCEEDED(command_hr)) {
                        command_hr = IAudioClient_Reset(output->audio_client);
                    }
                    if (SUCCEEDED(command_hr)) {
                        atomic_store_explicit(&output->write_frames, 0u, memory_order_release);
                        atomic_store_explicit(&output->read_frames, 0u, memory_order_release);
                        if (output->queued_media && output->buffer_frame_count > 0) {
                            memset(output->queued_media, 0, output->buffer_frame_count);
                        }
                        submitted_frames = 0;
                        consumed_frames = 0;
                        consumed_media = 0;
                        output->fade_frames_remaining = 0;
                        output->fade_frames_total = 0;
                        atomic_store_explicit(&output->eof_marked, false, memory_order_release);
                        atomic_store_explicit(&output->playing_requested, false, memory_order_release);
                        atomic_store_explicit(&output->first_frame_rendered, 0u, memory_order_release);
                        atomic_store_explicit(&output->is_buffering, 0u, memory_order_release);
                        atomic_store_explicit(&output->rendered_frames, 0u, memory_order_release);
                        atomic_store_explicit(&output->buffered_frames, 0u, memory_order_release);
                        atomic_store_explicit(&output->media_position_bits, meow_double_to_bits(0.0), memory_order_release);
                        atomic_store_explicit(&output->buffered_seconds_bits, meow_double_to_bits(0.0), memory_order_release);
                        atomic_store_explicit(&output->state, MEOW_AUDIO_STATE_PAUSED, memory_order_release);
                        prev_state = MEOW_AUDIO_STATE_PAUSED;
                        prev_buffering = 0u;
                        prev_first = 0u;
                        ResetEvent(output->sample_ready_event);
                        if (output->space_available_event) SetEvent(output->space_available_event);
                    } else {
                        atomic_store_explicit(&output->last_hresult, (int32_t)command_hr, memory_order_release);
                        atomic_store_explicit(&output->state,
                            command_hr == AUDCLNT_E_DEVICE_INVALIDATED ? MEOW_AUDIO_STATE_DEVICE_INVALIDATED : MEOW_AUDIO_STATE_FAILED,
                            memory_order_release);
                        if (output->state_event_handle) SetEvent(output->state_event_handle);
                    }
                }
            }
            if (command == CMD_START || command == CMD_PAUSE) {
                bool ok = SUCCEEDED(command_hr) || (command == CMD_START && command_hr == AUDCLNT_E_NOT_STOPPED);
                if (ok) {
                    atomic_store(&output->playing_requested, command == CMD_START);
                    atomic_store(&output->state, command == CMD_START ? MEOW_AUDIO_STATE_PLAYING : MEOW_AUDIO_STATE_PAUSED);
                    prev_state = command == CMD_START ? MEOW_AUDIO_STATE_PLAYING : MEOW_AUDIO_STATE_PAUSED;
                } else {
                    atomic_store(&output->last_hresult, command_hr);
                    atomic_store(&output->state, command_hr == AUDCLNT_E_DEVICE_INVALIDATED ? MEOW_AUDIO_STATE_DEVICE_INVALIDATED : MEOW_AUDIO_STATE_FAILED);
                }
                if (output->state_event_handle) SetEvent(output->state_event_handle);
            }
            output->control_hr = command_hr;
            output->control_cmd = CMD_NONE;
            SetEvent(output->control_done_event);
            continue;
        }
        if (wait_res != WAIT_OBJECT_0 + 2) {
            atomic_store_explicit(&output->last_hresult, (int32_t)HRESULT_FROM_WIN32(GetLastError()), memory_order_release);
            atomic_store_explicit(&output->state, MEOW_AUDIO_STATE_FAILED, memory_order_release);
            meow_signal_state_if_needed(output, prev_state, prev_buffering, prev_first);
            break;
        }

        UINT32 padding = 0;
        HRESULT hr = IAudioClient_GetCurrentPadding(output->audio_client, &padding);
        if (FAILED(hr)) {
            atomic_store_explicit(&output->last_hresult, (int32_t)hr, memory_order_release);
            atomic_store_explicit(&output->state,
                hr == AUDCLNT_E_DEVICE_INVALIDATED ? MEOW_AUDIO_STATE_DEVICE_INVALIDATED : MEOW_AUDIO_STATE_FAILED,
                memory_order_release);
            meow_signal_state_if_needed(output, prev_state, prev_buffering, prev_first);
            break;
        }

        // Padding describes frames not yet consumed, including submitted silence.
        uint64_t played = submitted_frames >= padding ? submitted_frames - padding : 0;
        while (consumed_frames < played) {
            consumed_media += output->queued_media[consumed_frames % output->buffer_frame_count];
            ++consumed_frames;
        }
        atomic_store_explicit(&output->rendered_frames, consumed_media, memory_order_release);
        atomic_store_explicit(&output->media_position_bits, meow_double_to_bits((double)consumed_media / output->sample_rate), memory_order_release);
        UINT32 available = output->buffer_frame_count > padding ? (output->buffer_frame_count - padding) : 0;
        bool eof = atomic_load_explicit(&output->eof_marked, memory_order_acquire);
        uint64_t w = atomic_load_explicit(&output->write_frames, memory_order_acquire);
        uint64_t r = atomic_load_explicit(&output->read_frames, memory_order_relaxed);
        uint64_t ring_avail = w > r ? (w - r) : 0;
        bool playing = atomic_load_explicit(&output->playing_requested, memory_order_acquire);
        if (playing && eof && ring_avail == 0) {
            if (padding == 0) {
                IAudioClient_Stop(output->audio_client);
                atomic_store_explicit(&output->is_buffering, 0u, memory_order_release);
                atomic_store_explicit(&output->buffered_frames, 0u, memory_order_release);
                atomic_store_explicit(&output->buffered_seconds_bits, meow_double_to_bits(0.0), memory_order_release);
                atomic_store_explicit(&output->state, MEOW_AUDIO_STATE_DRAINED, memory_order_release);
                meow_signal_state_if_needed(output, prev_state, prev_buffering, prev_first);
                prev_state = MEOW_AUDIO_STATE_DRAINED;
                prev_buffering = 0u;
                prev_first = (uint32_t)atomic_load_explicit(&output->first_frame_rendered, memory_order_acquire);
                continue;
            }
            atomic_store_explicit(&output->is_buffering, 0u, memory_order_release);
            atomic_store_explicit(&output->buffered_frames, padding, memory_order_release);
            atomic_store_explicit(&output->buffered_seconds_bits, meow_double_to_bits((double)padding / (double)output->sample_rate), memory_order_release);
            available = 0;
        }
        if (available > 0) {
            UINT32 req_frames = (playing && eof && ring_avail > 0 && ring_avail < available) ? (uint32_t)ring_avail : available;
            BYTE* raw_dst = NULL;
            hr = IAudioRenderClient_GetBuffer(output->render_client, req_frames, &raw_dst);
            if (FAILED(hr)) {
                atomic_store_explicit(&output->last_hresult, (int32_t)hr, memory_order_release);
                atomic_store_explicit(&output->state,
                    hr == AUDCLNT_E_DEVICE_INVALIDATED ? MEOW_AUDIO_STATE_DEVICE_INVALIDATED : MEOW_AUDIO_STATE_FAILED,
                    memory_order_release);
                meow_signal_state_if_needed(output, prev_state, prev_buffering, prev_first);
                break;
            }

            uint32_t media_count = playing ? (uint32_t)(ring_avail < req_frames ? ring_avail : req_frames) : 0;
            float* dst = (float*)raw_dst;
            if (!playing) {
                memset(dst, 0, (size_t)req_frames * output->channels * sizeof(float));
            } else if (ring_avail >= req_frames) {
                meow_ring_read(output, dst, req_frames);
                if (output->fade_frames_remaining) {
                    uint32_t ramp = req_frames < output->fade_frames_remaining ? req_frames : output->fade_frames_remaining;
                    for (uint32_t f = 0; f < ramp; ++f) {
                        float gain = (float)(output->fade_frames_total - output->fade_frames_remaining + f + 1u) /
                                     (float)output->fade_frames_total;
                        for (uint32_t c = 0; c < output->channels; ++c) dst[(size_t)f * output->channels + c] *= gain;
                    }
                    output->fade_frames_remaining -= ramp;
                }
                atomic_store_explicit(&output->is_buffering, 0u, memory_order_release);
                atomic_store_explicit(&output->first_frame_rendered, 1u, memory_order_release);
            } else {
                uint32_t copy_frames = (uint32_t)ring_avail;
                if (copy_frames > 0) {
                    meow_ring_read(output, dst, copy_frames);
                    atomic_store_explicit(&output->first_frame_rendered, 1u, memory_order_release);
                }
                uint32_t zero_frames = req_frames - copy_frames;
                memset(dst + (size_t)copy_frames * output->channels, 0, (size_t)zero_frames * output->channels * sizeof(float));

                atomic_store_explicit(&output->is_buffering, 1u, memory_order_release);
                atomic_fetch_add_explicit(&output->underrun_count, 1u, memory_order_relaxed);
                atomic_store_explicit(&output->last_underrun_unix_ms, meow_unix_ms_now(), memory_order_release);
            }

            hr = IAudioRenderClient_ReleaseBuffer(output->render_client, req_frames, 0);
            if (FAILED(hr)) {
                atomic_store_explicit(&output->last_hresult, (int32_t)hr, memory_order_release);
                atomic_store_explicit(&output->state,
                    hr == AUDCLNT_E_DEVICE_INVALIDATED ? MEOW_AUDIO_STATE_DEVICE_INVALIDATED : MEOW_AUDIO_STATE_FAILED,
                    memory_order_release);
                meow_signal_state_if_needed(output, prev_state, prev_buffering, prev_first);
                break;
            }
            for (uint32_t f = 0; f < req_frames; ++f)
                output->queued_media[(submitted_frames + f) % output->buffer_frame_count] = f < media_count;
            submitted_frames += req_frames;
            padding += req_frames;
        }

        uint64_t w_now = atomic_load_explicit(&output->write_frames, memory_order_acquire);
        uint64_t r_now = atomic_load_explicit(&output->read_frames, memory_order_relaxed);
        uint64_t ring_now = w_now > r_now ? (w_now - r_now) : 0;
        uint64_t total_buffered = ring_now + padding;
        atomic_store_explicit(&output->buffered_frames, total_buffered, memory_order_release);
        atomic_store_explicit(
            &output->buffered_seconds_bits,
            meow_double_to_bits((double)total_buffered / (double)output->sample_rate),
            memory_order_release);

        uint32_t cur_state = (uint32_t)atomic_load_explicit(&output->state, memory_order_acquire);
        uint32_t cur_buffering = (uint32_t)atomic_load_explicit(&output->is_buffering, memory_order_acquire);
        uint32_t cur_first = (uint32_t)atomic_load_explicit(&output->first_frame_rendered, memory_order_acquire);
        if (cur_state != prev_state || cur_buffering != prev_buffering || cur_first != prev_first) {
            if (output->state_event_handle) {
                SetEvent(output->state_event_handle);
            }
            prev_state = cur_state;
            prev_buffering = cur_buffering;
            prev_first = cur_first;
        }
    }

    if (mmcss) AvRevertMmThreadCharacteristics(mmcss);
    if (output->audio_client) IAudioClient_Stop(output->audio_client);
    if (output->audio_client) IAudioClient_Reset(output->audio_client);
    if (output->render_client && output->buffer_frame_count) {
        BYTE* silence = NULL;
        if (SUCCEEDED(IAudioRenderClient_GetBuffer(output->render_client, output->buffer_frame_count, &silence)))
            IAudioRenderClient_ReleaseBuffer(output->render_client, output->buffer_frame_count, AUDCLNT_BUFFERFLAGS_SILENT);
    }
    if (output->audio_client) IAudioClient_Reset(output->audio_client);
    if (output->session_volume) { ISimpleAudioVolume_Release(output->session_volume); output->session_volume = NULL; }
    if (output->audio_clock) { IAudioClock_Release(output->audio_clock); output->audio_clock = NULL; }
    if (output->render_client) { IAudioRenderClient_Release(output->render_client); output->render_client = NULL; }
    if (output->audio_client) { IAudioClient_Release(output->audio_client); output->audio_client = NULL; }
    if (SUCCEEDED(thread_com)) CoUninitialize();
    return 0;
}

int32_t meow_audio_output_create(
    uint32_t sample_rate,
    uint32_t channels,
    uint32_t ring_capacity_frames,
    const wchar_t* display_name,
    const wchar_t* icon_path,
    void* state_event_handle,
    void* space_available_event,
    meow_audio_output** out_output) {
    if (!out_output) return E_POINTER;
    *out_output = NULL;
    if (sample_rate != 48000u || channels != 2u || ring_capacity_frames < 48000u) {
        return E_INVALIDARG;
    }

    meow_audio_output* output = (meow_audio_output*)calloc(1, sizeof(meow_audio_output));
    if (!output) return E_OUTOFMEMORY;
    InitializeCriticalSection(&output->control_lock);
    InitializeCriticalSection(&output->stop_lock);

    output->sample_rate = sample_rate;
    output->channels = channels;
    output->ring_capacity_frames = ring_capacity_frames;
    output->state_event_handle = (HANDLE)state_event_handle;
    output->space_available_event = (HANDLE)space_available_event;

    size_t ring_bytes = (size_t)ring_capacity_frames * channels * sizeof(float);
    output->ring_buffer = (float*)_aligned_malloc(ring_bytes, 64);
    if (!output->ring_buffer) {
        meow_audio_output_destroy(output);
        return E_OUTOFMEMORY;
    }
    memset(output->ring_buffer, 0, ring_bytes);

    atomic_init(&output->write_frames, 0u);
    atomic_init(&output->read_frames, 0u);
    atomic_init(&output->eof_marked, false);
    atomic_init(&output->playing_requested, false);
    atomic_init(&output->stop_requested, false);
    atomic_init(&output->volume_dirty, false);
    atomic_init(&output->requested_volume_bits, meow_float_to_bits(1.0f));
    atomic_init(&output->state, MEOW_AUDIO_STATE_PAUSED);
    atomic_init(&output->is_buffering, 0u);
    atomic_init(&output->first_frame_rendered, 0u);
    atomic_init(&output->last_hresult, S_OK);
    atomic_init(&output->underrun_count, 0u);
    atomic_init(&output->last_underrun_unix_ms, 0);
    atomic_init(&output->rendered_frames, 0u);
    atomic_init(&output->buffered_frames, 0u);
    atomic_init(&output->media_position_bits, meow_double_to_bits(0.0));
    atomic_init(&output->buffered_seconds_bits, meow_double_to_bits(0.0));

    output->display_name = display_name;
    output->icon_path = icon_path;
    output->stop_event = CreateEventW(NULL, TRUE, FALSE, NULL);
    output->sample_ready_event = CreateEventW(NULL, FALSE, FALSE, NULL);
    output->control_event = CreateEventW(NULL, FALSE, FALSE, NULL);
    output->control_done_event = CreateEventW(NULL, TRUE, FALSE, NULL);
    output->init_done_event = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (!output->stop_event || !output->sample_ready_event || !output->control_event || !output->control_done_event || !output->init_done_event) {
        HRESULT event_hr = HRESULT_FROM_WIN32(GetLastError()); meow_audio_output_destroy(output); return (int32_t)event_hr;
    }
    uintptr_t thread_handle = _beginthreadex(NULL, 0, meow_render_thread_proc, output, 0, NULL);
    if (!thread_handle) { meow_audio_output_destroy(output); return E_FAIL; }
    output->render_thread = (HANDLE)thread_handle;
    HANDLE init_waits[2] = { output->init_done_event, output->render_thread };
    DWORD wait_result = WaitForMultipleObjects(2, init_waits, FALSE, INFINITE);
    if (wait_result != WAIT_OBJECT_0 || FAILED(output->init_hr)) {
        HRESULT init_hr = wait_result == WAIT_OBJECT_0 ? output->init_hr : E_FAIL;
        meow_audio_output_destroy(output);
        return (int32_t)init_hr;
    }
    *out_output = output;
    return S_OK;
}

const wchar_t* meow_audio_output_device_id(const meow_audio_output* output) {
    return output ? output->device_id : NULL;
}

uint32_t meow_audio_output_write(
    meow_audio_output* output,
    const float* interleaved_frames,
    uint32_t frame_count) {
    if (!output || !interleaved_frames || frame_count == 0u) return 0u;
    uint64_t w = atomic_load_explicit(&output->write_frames, memory_order_relaxed);
    uint64_t r = atomic_load_explicit(&output->read_frames, memory_order_acquire);
    uint64_t used = w > r ? (w - r) : 0u;
    uint64_t free_frames = output->ring_capacity_frames > used ? (output->ring_capacity_frames - used) : 0u;
    uint32_t to_write = frame_count < free_frames ? frame_count : (uint32_t)free_frames;
    if (to_write == 0u) return 0u;

    uint32_t cap = output->ring_capacity_frames;
    uint32_t ch = output->channels;
    uint32_t idx = (uint32_t)(w % cap);
    uint32_t first = cap - idx;
    if (first > to_write) first = to_write;
    memcpy(output->ring_buffer + (size_t)idx * ch, interleaved_frames, (size_t)first * ch * sizeof(float));
    if (to_write > first) {
        memcpy(output->ring_buffer, interleaved_frames + (size_t)first * ch, (size_t)(to_write - first) * ch * sizeof(float));
    }
    atomic_store_explicit(&output->write_frames, w + to_write, memory_order_release);
    return to_write;
}

void meow_audio_output_mark_eof(meow_audio_output* output) {
    if (!output) return;
    atomic_store_explicit(&output->eof_marked, true, memory_order_release);
}

int32_t meow_audio_output_start(meow_audio_output* output) {
    if (!output || !output->audio_client) return E_INVALIDARG;
    EnterCriticalSection(&output->control_lock);
    if (atomic_load(&output->stop_requested) || !output->render_thread) { LeaveCriticalSection(&output->control_lock); return E_FAIL; }
    ResetEvent(output->control_done_event); output->control_cmd = CMD_START; SetEvent(output->control_event);
    HANDLE wh[2] = { output->control_done_event, output->render_thread };
    DWORD wr = WaitForMultipleObjects(2, wh, FALSE, INFINITE);
    HRESULT hr = wr == WAIT_OBJECT_0 ? output->control_hr : E_FAIL;
    LeaveCriticalSection(&output->control_lock);
    if (FAILED(hr) && hr != AUDCLNT_E_NOT_STOPPED) {
        atomic_store_explicit(&output->last_hresult, (int32_t)hr, memory_order_release);
        atomic_store_explicit(&output->state, MEOW_AUDIO_STATE_FAILED, memory_order_release);
        return (int32_t)hr;
    }
    if (output->state_event_handle) {
        SetEvent(output->state_event_handle);
    }
    return S_OK;
}

int32_t meow_audio_output_pause(meow_audio_output* output) {
    if (!output || !output->audio_client) return E_INVALIDARG;
    EnterCriticalSection(&output->control_lock);
    if (atomic_load(&output->stop_requested) || !output->render_thread) { LeaveCriticalSection(&output->control_lock); return E_FAIL; }
    ResetEvent(output->control_done_event); output->control_cmd = CMD_PAUSE; SetEvent(output->control_event);
    HANDLE wh[2] = { output->control_done_event, output->render_thread };
    DWORD wr = WaitForMultipleObjects(2, wh, FALSE, INFINITE);
    HRESULT hr = wr == WAIT_OBJECT_0 ? output->control_hr : E_FAIL;
    LeaveCriticalSection(&output->control_lock);
    if (FAILED(hr) && hr != AUDCLNT_E_NOT_STOPPED) {
        atomic_store_explicit(&output->last_hresult, (int32_t)hr, memory_order_release);
        return (int32_t)hr;
    }
    if (output->state_event_handle) {
        SetEvent(output->state_event_handle);
    }
    return S_OK;
}

int32_t meow_audio_output_flush(meow_audio_output* output) {
    if (!output) return E_INVALIDARG;
    EnterCriticalSection(&output->control_lock);
    if (atomic_load_explicit(&output->stop_requested, memory_order_acquire) || !output->render_thread) {
        LeaveCriticalSection(&output->control_lock);
        return E_FAIL;
    }
    uint32_t st = (uint32_t)atomic_load_explicit(&output->state, memory_order_acquire);
    if (st == MEOW_AUDIO_STATE_DRAINED ||
        st == MEOW_AUDIO_STATE_DEVICE_INVALIDATED ||
        st == MEOW_AUDIO_STATE_FAILED) {
        HRESULT existing_hr = (HRESULT)atomic_load_explicit(&output->last_hresult, memory_order_acquire);
        LeaveCriticalSection(&output->control_lock);
        if (st == MEOW_AUDIO_STATE_DEVICE_INVALIDATED) {
            return FAILED(existing_hr) ? (int32_t)existing_hr : (int32_t)AUDCLNT_E_DEVICE_INVALIDATED;
        }
        return FAILED(existing_hr) ? (int32_t)existing_hr : (int32_t)E_FAIL;
    }
    ResetEvent(output->control_done_event);
    output->control_cmd = CMD_FLUSH;
    SetEvent(output->control_event);
    HANDLE wh[2] = { output->control_done_event, output->render_thread };
    DWORD wr = WaitForMultipleObjects(2, wh, FALSE, INFINITE);
    HRESULT hr = wr == WAIT_OBJECT_0 ? output->control_hr : E_FAIL;
    if (wr == WAIT_OBJECT_0 + 1) {
        HRESULT last_hr = (HRESULT)atomic_load_explicit(&output->last_hresult, memory_order_acquire);
        if (FAILED(last_hr)) hr = last_hr;
    }
    LeaveCriticalSection(&output->control_lock);
    return (int32_t)hr;
}

int32_t meow_audio_output_set_volume(meow_audio_output* output, float volume) {
    if (!output || !isfinite(volume)) return E_INVALIDARG;
    if (volume < 0.0f) volume = 0.0f;
    if (volume > 1.0f) volume = 1.0f;
    atomic_store_explicit(&output->requested_volume_bits, meow_float_to_bits(volume), memory_order_release);
    atomic_store_explicit(&output->volume_dirty, true, memory_order_release);
    SetEvent(output->control_event);
    return S_OK;
}

void meow_audio_output_get_status(const meow_audio_output* output, meow_audio_output_status* out_status) {
    if (!out_status) return;
    memset(out_status, 0, sizeof(*out_status));
    if (!output) return;
    out_status->state = (uint32_t)atomic_load_explicit(&output->state, memory_order_acquire);
    out_status->is_buffering = (uint32_t)atomic_load_explicit(&output->is_buffering, memory_order_acquire);
    out_status->first_frame_rendered = (uint32_t)atomic_load_explicit(&output->first_frame_rendered, memory_order_acquire);
    out_status->last_hresult = (int32_t)atomic_load_explicit(&output->last_hresult, memory_order_acquire);
    out_status->underrun_count = (uint64_t)atomic_load_explicit(&output->underrun_count, memory_order_acquire);
    out_status->last_underrun_unix_ms = (int64_t)atomic_load_explicit(&output->last_underrun_unix_ms, memory_order_acquire);
    out_status->written_frames = (uint64_t)atomic_load_explicit(&output->write_frames, memory_order_acquire);
    out_status->rendered_frames = (uint64_t)atomic_load_explicit(&output->rendered_frames, memory_order_acquire);
    out_status->buffered_frames = (uint64_t)atomic_load_explicit(&output->buffered_frames, memory_order_acquire);
    out_status->media_position_seconds = meow_bits_to_double(
        (uint64_t)atomic_load_explicit(&output->media_position_bits, memory_order_acquire));
    out_status->buffered_seconds = meow_bits_to_double(
        (uint64_t)atomic_load_explicit(&output->buffered_seconds_bits, memory_order_acquire));
}

void meow_audio_output_stop_immediate(meow_audio_output* output) {
    if (!output) return;
    atomic_store_explicit(&output->playing_requested, false, memory_order_release);
    atomic_store_explicit(&output->stop_requested, true, memory_order_release);
    if (output->stop_event) {
        SetEvent(output->stop_event);
    }
    if (output->space_available_event) SetEvent(output->space_available_event);
    EnterCriticalSection(&output->stop_lock);
    EnterCriticalSection(&output->control_lock);
    HANDLE thread = output->render_thread;
    LeaveCriticalSection(&output->control_lock);
    if (thread) WaitForSingleObject(thread, INFINITE);
    EnterCriticalSection(&output->control_lock);
    if (thread && output->render_thread == thread) {
        CloseHandle(output->render_thread);
        output->render_thread = NULL;
    }
    LeaveCriticalSection(&output->control_lock);
    LeaveCriticalSection(&output->stop_lock);
}

void meow_audio_output_destroy(meow_audio_output* output) {
    if (!output) return;
    meow_audio_output_stop_immediate(output);
    if (output->sample_ready_event) {
        CloseHandle(output->sample_ready_event);
        output->sample_ready_event = NULL;
    }
    if (output->stop_event) {
        CloseHandle(output->stop_event);
        output->stop_event = NULL;
    }
    if (output->device_id) {
        free(output->device_id);
        output->device_id = NULL;
    }
    if (output->ring_buffer) {
        _aligned_free(output->ring_buffer);
        output->ring_buffer = NULL;
    }
    if (output->control_event) CloseHandle(output->control_event);
    if (output->control_done_event) CloseHandle(output->control_done_event);
    if (output->init_done_event) CloseHandle(output->init_done_event);
    free(output->queued_media);
    DeleteCriticalSection(&output->stop_lock);
    DeleteCriticalSection(&output->control_lock);
    free(output);
}
