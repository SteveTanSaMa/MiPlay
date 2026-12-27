/* Isolated WASAPI hotplug probe. Use an empty private MIPLAY_DUALSENSE_DIR.
 * The host binds pad-01234567-0ce6-0ce6.sock after probe_ready, then unbinds it
 * while the stream is active and rebinds it after endpoint_notpresent.
 * To test a cached endpoint in a new process, first run the normal probe in
 * the same private prefix and save the ID from endpoint_added. Remove the
 * socket and any old marker, then run:
 *   hotplug.exe --cached-lookup "<endpoint ID>" "Z:\path\to\ready-marker"
 * After cached_lookup_ready, bind the same socket and create the marker file.
 * The probe checks whether GetDevice sees ACTIVE before any enumeration or
 * subscription, then compares the same endpoint after enumeration.
 * To check GetState on one retained endpoint across three changes, start with
 * the same saved ID, no socket and no markers:
 *   hotplug.exe --held-state "<endpoint ID>" "<attach>" "<detach>" "<reattach>"
 * At each held_wait line, bind/unbind/rebind the socket and create that marker.
 * x86_64-w64-mingw32-gcc -O2 hotplug_probe.c -o hotplug_probe.exe -lole32 -luuid
 */
#define COBJMACROS
#define WIN32_LEAN_AND_MEAN
#define _WIN32_WINNT 0x0601
#include <windows.h>
#include <initguid.h>
#include <audioclient.h>
#include <mmdeviceapi.h>
#include <devpkey.h>
#include <mmreg.h>
#include <stdio.h>
#include <string.h>
#include <wchar.h>

#define EVENT_CAPACITY 32
#define ID_CAPACITY 128
#define PHASE_TIMEOUT_MS 20000

static const GUID probe_container =
    {0x01234567, 0x27f2, 0x4948, {0x96, 0x54, 0x15, 0x28, 0x04, 0xaf, 0x63, 0x78}};
static const PROPERTYKEY physical_path =
    {{0xb3f8fa53, 0x0004, 0x438e, {0x90, 0x03, 0x51, 0xa4, 0x6e, 0x13, 0x9b, 0xfc}}, 2};
static const ERole roles[] = {eConsole, eMultimedia, eCommunications};

enum event_type { DEVICE_ADDED, DEVICE_REMOVED, DEVICE_STATE_CHANGED, RENDER_DEFAULT_CHANGED };

struct device_event
{
    enum event_type type;
    DWORD value;
    HRESULT active_properties;
    WCHAR id[ID_CAPACITY];
};

struct notifications
{
    IMMNotificationClient iface;
    LONG refs;
    SRWLOCK lock;
    HANDLE wake;
    IMMDeviceEnumerator *enumerator;
    unsigned int read_index, count;
    BOOL overflow;
    struct device_event events[EVENT_CAPACITY];
};

struct render_stream
{
    IAudioClient *client;
    IAudioRenderClient *render;
    WAVEFORMATEX *format;
    UINT32 capacity;
    ULONGLONG frames_written;
    BOOL floating_point, started;
};

static HRESULT check_active_collection(IMMDeviceEnumerator *enumerator, LPCWSTR id);

static HRESULT notify_record(IMMNotificationClient *iface, enum event_type type, LPCWSTR id, DWORD value)
{
    struct notifications *client = (struct notifications *)iface;
    size_t length = id ? wcslen(id) : 0;
    HRESULT active_properties = S_OK;
    if (id && (type == DEVICE_ADDED || (type == DEVICE_STATE_CHANGED && value == DEVICE_STATE_ACTIVE)))
        active_properties = check_active_collection(client->enumerator, id);
    AcquireSRWLockExclusive(&client->lock);
    if (client->count == EVENT_CAPACITY || length >= ID_CAPACITY)
        client->overflow = TRUE;
    else
    {
        struct device_event *event = &client->events[(client->read_index + client->count) % EVENT_CAPACITY];
        event->type = type;
        event->value = value;
        event->active_properties = active_properties;
        if (id) memcpy(event->id, id, (length + 1) * sizeof(WCHAR));
        else event->id[0] = 0;
        ++client->count;
    }
    ReleaseSRWLockExclusive(&client->lock);
    SetEvent(client->wake);
    return S_OK;
}

static ULONG WINAPI notify_addref(IMMNotificationClient *iface)
{
    return InterlockedIncrement(&((struct notifications *)iface)->refs);
}

static ULONG WINAPI notify_release(IMMNotificationClient *iface)
{
    struct notifications *client = (struct notifications *)iface;
    ULONG refs = InterlockedDecrement(&client->refs);
    if (!refs)
    {
        IMMDeviceEnumerator_Release(client->enumerator);
        CloseHandle(client->wake);
        HeapFree(GetProcessHeap(), 0, client);
    }
    return refs;
}

static HRESULT WINAPI notify_query(IMMNotificationClient *iface, REFIID iid, void **out)
{
    if (!out) return E_POINTER;
    *out = NULL;
    if (!IsEqualIID(iid, &IID_IUnknown) && !IsEqualIID(iid, &IID_IMMNotificationClient))
        return E_NOINTERFACE;
    *out = iface;
    notify_addref(iface);
    return S_OK;
}

static HRESULT WINAPI notify_state(IMMNotificationClient *iface, LPCWSTR id, DWORD state)
{
    return notify_record(iface, DEVICE_STATE_CHANGED, id, state);
}

static HRESULT WINAPI notify_added(IMMNotificationClient *iface, LPCWSTR id)
{
    return notify_record(iface, DEVICE_ADDED, id, 0);
}

static HRESULT WINAPI notify_removed(IMMNotificationClient *iface, LPCWSTR id)
{
    return notify_record(iface, DEVICE_REMOVED, id, 0);
}

static HRESULT WINAPI notify_default(IMMNotificationClient *iface, EDataFlow flow, ERole role, LPCWSTR id)
{
    return flow == eRender ? notify_record(iface, RENDER_DEFAULT_CHANGED, id, role) : S_OK;
}

static HRESULT WINAPI notify_property(IMMNotificationClient *iface, LPCWSTR id, const PROPERTYKEY key)
{
    (void)iface;
    (void)id;
    (void)key;
    return S_OK;
}

static IMMNotificationClientVtbl notification_vtable =
{
    notify_query, notify_addref, notify_release,
    notify_state, notify_added, notify_removed, notify_default, notify_property
};

static BOOL take_event(struct notifications *client, struct device_event *event, BOOL *overflow)
{
    BOOL have_event;
    AcquireSRWLockExclusive(&client->lock);
    *overflow = client->overflow;
    have_event = client->count != 0;
    if (have_event)
    {
        *event = client->events[client->read_index];
        client->read_index = (client->read_index + 1) % EVENT_CAPACITY;
        --client->count;
    }
    ReleaseSRWLockExclusive(&client->lock);
    return have_event;
}

static BOOL has_probe_container(IMMDevice *device)
{
    const PROPERTYKEY key = {DEVPKEY_Device_ContainerId.fmtid, DEVPKEY_Device_ContainerId.pid};
    IPropertyStore *store;
    PROPVARIANT value = {0};
    BOOL matches;
    if (FAILED(IMMDevice_OpenPropertyStore(device, STGM_READ, &store))) return FALSE;
    matches = SUCCEEDED(IPropertyStore_GetValue(store, &key, &value)) &&
              value.vt == VT_CLSID && value.puuid && IsEqualGUID(value.puuid, &probe_container);
    PropVariantClear(&value);
    IPropertyStore_Release(store);
    return matches;
}

static HRESULT check_active_properties(IMMDevice *device)
{
    const PROPERTYKEY names[] = {
        {DEVPKEY_Device_FriendlyName.fmtid, DEVPKEY_Device_FriendlyName.pid},
        {DEVPKEY_Device_DeviceDesc.fmtid, DEVPKEY_Device_DeviceDesc.pid},
    };
    IPropertyStore *store;
    PROPVARIANT value = {0};
    DWORD state;
    HRESULT hr;

    if (FAILED(hr = IMMDevice_GetState(device, &state))) return hr;
    if (state != DEVICE_STATE_ACTIVE || !has_probe_container(device)) return E_FAIL;
    if (FAILED(hr = IMMDevice_OpenPropertyStore(device, STGM_READ, &store))) return hr;
    if (SUCCEEDED(hr = IPropertyStore_GetValue(store, &PKEY_AudioEndpoint_PhysicalSpeakers, &value)) &&
        (value.vt != VT_UI4 || value.ulVal != 0x33)) hr = E_FAIL;
    PropVariantClear(&value);
    if (SUCCEEDED(hr) && SUCCEEDED(hr = IPropertyStore_GetValue(store, &physical_path, &value)) &&
        (value.vt != VT_LPWSTR || !value.pwszVal ||
         _wcsicmp(value.pwszVal, L"{1}.USB\\VID_054C&PID_0CE6\\01234567"))) hr = E_FAIL;
    PropVariantClear(&value);
    for (unsigned int i = 0; i < ARRAYSIZE(names) && SUCCEEDED(hr); ++i)
    {
        if (SUCCEEDED(hr = IPropertyStore_GetValue(store, &names[i], &value)) &&
            (value.vt != VT_LPWSTR || !value.pwszVal || wcscmp(value.pwszVal, L"DualSense Wireless Controller")))
            hr = E_FAIL;
        PropVariantClear(&value);
    }
    IPropertyStore_Release(store);
    return hr;
}

static HRESULT ensure_probe_absent(IMMDeviceEnumerator *enumerator)
{
    IMMDeviceCollection *devices;
    UINT count;
    HRESULT hr = IMMDeviceEnumerator_EnumAudioEndpoints(enumerator, eRender, DEVICE_STATE_ACTIVE, &devices);
    if (FAILED(hr)) return hr;
    if (SUCCEEDED(hr = IMMDeviceCollection_GetCount(devices, &count)))
        for (UINT i = 0; i < count; ++i)
        {
            IMMDevice *device;
            if (FAILED(hr = IMMDeviceCollection_Item(devices, i, &device))) break;
            if (has_probe_container(device)) hr = E_UNEXPECTED;
            IMMDevice_Release(device);
            if (FAILED(hr)) break;
        }
    IMMDeviceCollection_Release(devices);
    return hr;
}

/* Inspect the first active collection during the notification itself. */
static HRESULT check_active_collection(IMMDeviceEnumerator *enumerator, LPCWSTR id)
{
    IMMDeviceCollection *devices;
    UINT count;
    HRESULT hr = IMMDeviceEnumerator_EnumAudioEndpoints(enumerator, eRender, DEVICE_STATE_ACTIVE, &devices);
    if (FAILED(hr)) return hr;
    if (SUCCEEDED(hr = IMMDeviceCollection_GetCount(devices, &count)))
    {
        hr = HRESULT_FROM_WIN32(ERROR_NOT_FOUND);
        for (UINT i = 0; i < count; ++i)
        {
            IMMDevice *device;
            WCHAR *item_id = NULL;
            BOOL match;
            if (FAILED(hr = IMMDeviceCollection_Item(devices, i, &device))) break;
            hr = IMMDevice_GetId(device, &item_id);
            match = SUCCEEDED(hr) && !wcscmp(item_id, id);
            CoTaskMemFree(item_id);
            if (match) hr = check_active_properties(device);
            IMMDevice_Release(device);
            if (FAILED(hr) || match) break;
            hr = HRESULT_FROM_WIN32(ERROR_NOT_FOUND);
        }
    }
    IMMDeviceCollection_Release(devices);
    return hr;
}

static HRESULT default_id(IMMDeviceEnumerator *enumerator, ERole role, WCHAR **id)
{
    IMMDevice *device;
    HRESULT hr = IMMDeviceEnumerator_GetDefaultAudioEndpoint(enumerator, eRender, role, &device);
    if (FAILED(hr)) return hr;
    hr = has_probe_container(device) ? E_UNEXPECTED : IMMDevice_GetId(device, id);
    IMMDevice_Release(device);
    return hr;
}

static HRESULT check_defaults(IMMDeviceEnumerator *enumerator, WCHAR **expected)
{
    for (unsigned int i = 0; i < ARRAYSIZE(roles); ++i)
    {
        WCHAR *id = NULL;
        HRESULT hr = default_id(enumerator, roles[i], &id);
        if (SUCCEEDED(hr) && wcscmp(id, expected[i])) hr = E_UNEXPECTED;
        CoTaskMemFree(id);
        if (FAILED(hr)) return hr;
    }
    return S_OK;
}

static HRESULT submit_frames(struct render_stream *stream)
{
    UINT32 padding, frames;
    BYTE *buffer;
    HRESULT hr = IAudioClient_GetCurrentPadding(stream->client, &padding);
    const WAVEFORMATEX *format = stream->format;
    if (FAILED(hr)) return hr;
    if (padding > stream->capacity) return E_FAIL;
    frames = stream->capacity - padding;
    if (!frames) return S_OK;
    if (FAILED(hr = IAudioRenderClient_GetBuffer(stream->render, frames, &buffer))) return hr;
    memset(buffer, 0, frames * format->nBlockAlign);
    for (UINT32 i = 0; i < frames; ++i)
    {
        /* A continuous 120 Hz signal on the rear pair only. */
        ULONGLONG phase = (stream->frames_written + i) * 120 % format->nSamplesPerSec;
        BYTE *frame = buffer + i * format->nBlockAlign;
        if (stream->floating_point)
            ((float *)frame)[2] = ((float *)frame)[3] = phase < format->nSamplesPerSec / 2 ? 0.35f : -0.35f;
        else
            ((short *)frame)[2] = ((short *)frame)[3] = phase < format->nSamplesPerSec / 2 ? 11468 : -11468;
    }
    hr = IAudioRenderClient_ReleaseBuffer(stream->render, frames, 0);
    if (SUCCEEDED(hr)) stream->frames_written += frames;
    return hr;
}

static HRESULT start_stream(IMMDevice *device, struct render_stream *stream)
{
    WAVEFORMATEX *format;
    DWORD tag;
    HRESULT hr;

    if (FAILED(hr = IMMDevice_Activate(device, &IID_IAudioClient, CLSCTX_INPROC_SERVER,
                                       NULL, (void **)&stream->client)) ||
        FAILED(hr = IAudioClient_GetMixFormat(stream->client, &stream->format))) return hr;
    format = stream->format;
    tag = format->wFormatTag;
    if (tag == WAVE_FORMAT_EXTENSIBLE && format->cbSize >= 22)
        tag = ((WAVEFORMATEXTENSIBLE *)format)->SubFormat.Data1;
    stream->floating_point = tag == WAVE_FORMAT_IEEE_FLOAT && format->wBitsPerSample == 32;
    if (format->nChannels != 4 || !format->nSamplesPerSec ||
        !((stream->floating_point && format->nBlockAlign == 4 * sizeof(float)) ||
          (tag == WAVE_FORMAT_PCM && format->wBitsPerSample == 16 && format->nBlockAlign == 4 * sizeof(short))))
        return E_UNEXPECTED;

    if (FAILED(hr = IAudioClient_Initialize(stream->client, AUDCLNT_SHAREMODE_SHARED, 0,
                                            500000, 0, format, NULL)) ||
        FAILED(hr = IAudioClient_GetBufferSize(stream->client, &stream->capacity)) ||
        FAILED(hr = IAudioClient_GetService(stream->client, &IID_IAudioRenderClient, (void **)&stream->render)) ||
        FAILED(hr = submit_frames(stream)) ||
        FAILED(hr = IAudioClient_Start(stream->client))) return hr;
    stream->started = TRUE;
    return S_OK;
}

/* The waiting thread never polls for devices before receiving a notification. */
static HRESULT wait_for_transition(struct notifications *notifications, IMMDeviceEnumerator *enumerator,
                                   WCHAR **defaults, struct render_stream *stream, IMMDevice **device,
                                   const WCHAR *id, DWORD expected_state, DWORD timeout)
{
    ULONGLONG deadline = GetTickCount64() + timeout;

    for (;;)
    {
        struct device_event event;
        BOOL overflow;
        BOOL have_event = take_event(notifications, &event, &overflow);
        if (overflow) return E_UNEXPECTED;
        if (have_event)
        {
            if (event.type == RENDER_DEFAULT_CHANGED && event.value < ARRAYSIZE(roles) &&
                wcscmp(event.id, defaults[event.value])) return E_UNEXPECTED;
            if (!id && event.type == DEVICE_ADDED)
            {
                IMMDevice *candidate;
                if (SUCCEEDED(IMMDeviceEnumerator_GetDevice(enumerator, event.id, &candidate)))
                {
                    if (has_probe_container(candidate))
                    {
                        *device = candidate;
                        return event.active_properties;
                    }
                    IMMDevice_Release(candidate);
                }
            }
            if (id && !wcscmp(id, event.id))
            {
                if (event.type == DEVICE_REMOVED) return E_UNEXPECTED;
                if (event.type == DEVICE_STATE_CHANGED && event.value == expected_state)
                    return event.active_properties;
            }
        }

        ULONGLONG now = GetTickCount64();
        if (now >= deadline) return HRESULT_FROM_WIN32(ERROR_TIMEOUT);
        DWORD wait = (DWORD)(deadline - now);
        if (stream)
        {
            HRESULT hr = submit_frames(stream);
            if (FAILED(hr)) return hr;
            if (wait > 5) wait = 5;
        }
        if (!have_event && WaitForSingleObject(notifications->wake, wait) == WAIT_FAILED)
            return HRESULT_FROM_WIN32(GetLastError());
    }
}

static HRESULT cached_endpoint_state(IMMDeviceEnumerator *enumerator, const WCHAR *id,
                                     const char *stage, DWORD *state)
{
    IMMDevice *device = NULL;
    HRESULT hr = IMMDeviceEnumerator_GetDevice(enumerator, id, &device);

    *state = 0;
    if (SUCCEEDED(hr)) hr = IMMDevice_GetState(device, state);
    if (device) IMMDevice_Release(device);
    printf("cached_lookup stage=%s state=0x%08lx hresult=%08lx\n",
           stage, (unsigned long)*state, (unsigned long)hr);
    return hr;
}

static HRESULT wait_for_marker(const char *marker)
{
    ULONGLONG deadline = GetTickCount64() + PHASE_TIMEOUT_MS;
    while (GetFileAttributesA(marker) == INVALID_FILE_ATTRIBUTES)
    {
        if (GetTickCount64() >= deadline) return HRESULT_FROM_WIN32(ERROR_TIMEOUT);
        Sleep(10);
    }
    return S_OK;
}

static HRESULT check_held_state(IMMDeviceEnumerator *enumerator, const char *endpoint_id, char **markers)
{
    static const char *phases[] = {"attach", "detach", "reattach"};
    static const DWORD expected[] = {DEVICE_STATE_ACTIVE, DEVICE_STATE_NOTPRESENT, DEVICE_STATE_ACTIVE};
    WCHAR id[ID_CAPACITY];
    IMMDevice *device;
    DWORD state = 0;
    HRESULT hr;

    if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, endpoint_id, -1, id, ARRAYSIZE(id)))
        return E_INVALIDARG;
    for (UINT i = 0; i < ARRAYSIZE(phases); ++i)
        if (GetFileAttributesA(markers[i]) != INVALID_FILE_ATTRIBUTES) return E_INVALIDARG;
    if (FAILED(hr = IMMDeviceEnumerator_GetDevice(enumerator, id, &device))) return hr;
    hr = IMMDevice_GetState(device, &state);
    if (SUCCEEDED(hr) && state != DEVICE_STATE_NOTPRESENT) hr = E_UNEXPECTED;
    for (UINT i = 0; i < ARRAYSIZE(phases) && SUCCEEDED(hr); ++i)
    {
        printf("held_wait phase=%s\n", phases[i]);
        if (FAILED(hr = wait_for_marker(markers[i]))) break;
        hr = IMMDevice_GetState(device, &state);
        printf("held_state phase=%s state=0x%08lx hresult=%08lx\n",
               phases[i], (unsigned long)state, (unsigned long)hr);
        if (SUCCEEDED(hr) && state != expected[i]) hr = E_UNEXPECTED;
        if (SUCCEEDED(hr) && state == DEVICE_STATE_ACTIVE) hr = check_active_properties(device);
    }
    IMMDevice_Release(device);
    if (SUCCEEDED(hr)) puts("held_state_success");
    return hr;
}

static HRESULT check_cached_lookup(IMMDeviceEnumerator *enumerator, const char *endpoint_id,
                                   const char *marker)
{
    IMMDeviceCollection *devices;
    WCHAR id[ID_CAPACITY];
    DWORD disconnected, direct, enumerated;
    HRESULT hr, direct_hr;

    if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, endpoint_id, -1, id, ARRAYSIZE(id)) ||
        GetFileAttributesA(marker) != INVALID_FILE_ATTRIBUTES) return E_INVALIDARG;
    if (FAILED(hr = cached_endpoint_state(enumerator, id, "before_socket", &disconnected))) return hr;
    if (disconnected != DEVICE_STATE_NOTPRESENT) return E_UNEXPECTED;

    puts("cached_lookup_ready");
    if (FAILED(hr = wait_for_marker(marker))) return hr;

    direct_hr = cached_endpoint_state(enumerator, id, "after_socket_before_enum", &direct);
    if (FAILED(hr = IMMDeviceEnumerator_EnumAudioEndpoints(enumerator, eRender, DEVICE_STATE_ACTIVE, &devices)))
        return hr;
    IMMDeviceCollection_Release(devices);
    if (FAILED(hr = cached_endpoint_state(enumerator, id, "after_enum", &enumerated))) return hr;
    if (FAILED(direct_hr)) return direct_hr;
    if (direct != DEVICE_STATE_ACTIVE || enumerated != DEVICE_STATE_ACTIVE) return E_UNEXPECTED;

    puts("cached_lookup_success");
    return S_OK;
}

int main(int argc, char **argv)
{
    IMMDeviceEnumerator *enumerator = NULL;
    IMMDevice *device = NULL;
    struct notifications *notifications = NULL;
    struct render_stream stream = {0};
    WCHAR *defaults[ARRAYSIZE(roles)] = {0}, *id = NULL, *after_id = NULL;
    BOOL registered = FALSE, initialized = FALSE;
    BOOL cached_lookup = argc == 4 && !strcmp(argv[1], "--cached-lookup");
    BOOL held_state = argc == 6 && !strcmp(argv[1], "--held-state");
    DWORD state;
    HRESULT hr;
    const char *phase = "startup";
    int status = 1;

    setvbuf(stdout, NULL, _IONBF, 0);
    if (argc != 1 && !cached_lookup && !held_state)
    {
        fputs("usage: hotplug.exe [--cached-lookup <endpoint ID> <ready marker> | "
              "--held-state <endpoint ID> <attach> <detach> <reattach>]\n", stderr);
        return 2;
    }
    if (GetEnvironmentVariableA("MIPLAY_DUALSENSE_DIR", NULL, 0) <= 1)
    {
        puts("probe_failure phase=missing_synthetic_bridge_directory");
        return status;
    }
    if (FAILED(hr = CoInitializeEx(NULL, COINIT_MULTITHREADED))) goto done;
    initialized = TRUE;
    if (FAILED(hr = CoCreateInstance(&CLSID_MMDeviceEnumerator, NULL, CLSCTX_INPROC_SERVER,
                                     &IID_IMMDeviceEnumerator, (void **)&enumerator))) goto done;
    if (cached_lookup)
    {
        phase = "cached_lookup";
        hr = check_cached_lookup(enumerator, argv[2], argv[3]);
        if (SUCCEEDED(hr)) status = 0;
        goto done;
    }
    if (held_state)
    {
        phase = "held_state";
        hr = check_held_state(enumerator, argv[2], &argv[3]);
        if (SUCCEEDED(hr)) status = 0;
        goto done;
    }
    if (FAILED(hr = ensure_probe_absent(enumerator))) goto done;
    for (unsigned int i = 0; i < ARRAYSIZE(roles); ++i)
        if (FAILED(hr = default_id(enumerator, roles[i], &defaults[i]))) goto done;

    phase = "register_notifications";
    if (!(notifications = HeapAlloc(GetProcessHeap(), HEAP_ZERO_MEMORY, sizeof(*notifications))))
    { hr = E_OUTOFMEMORY; goto done; }
    notifications->iface.lpVtbl = &notification_vtable;
    notifications->refs = 1;
    notifications->enumerator = enumerator;
    IMMDeviceEnumerator_AddRef(enumerator);
    InitializeSRWLock(&notifications->lock);
    if (!(notifications->wake = CreateEventW(NULL, FALSE, FALSE, NULL)))
    { hr = HRESULT_FROM_WIN32(GetLastError()); goto done; }
    if (FAILED(hr = IMMDeviceEnumerator_RegisterEndpointNotificationCallback(enumerator, &notifications->iface)))
        goto done;
    registered = TRUE;

    puts("probe_ready");
    phase = "first_attach";
    if (FAILED(hr = wait_for_transition(notifications, enumerator, defaults, NULL, &device,
                                        NULL, 0, PHASE_TIMEOUT_MS)) ||
        FAILED(hr = IMMDevice_GetId(device, &id)) ||
        FAILED(hr = check_active_properties(device)) ||
        FAILED(hr = check_defaults(enumerator, defaults))) goto done;
    printf("endpoint_added id=%ls\n", id);

    phase = "start_stream";
    if (FAILED(hr = start_stream(device, &stream))) goto done;
    puts("stream_started");

    phase = "detach";
    if (FAILED(hr = wait_for_transition(notifications, enumerator, defaults, &stream, &device,
                                        id, DEVICE_STATE_NOTPRESENT, PHASE_TIMEOUT_MS)) ||
        FAILED(hr = IMMDevice_GetState(device, &state)) ||
        FAILED(hr = check_defaults(enumerator, defaults))) goto done;
    if (state != DEVICE_STATE_NOTPRESENT) { hr = E_UNEXPECTED; goto done; }
    puts("endpoint_notpresent");

    phase = "reattach";
    if (FAILED(hr = wait_for_transition(notifications, enumerator, defaults, &stream, &device,
                                        id, DEVICE_STATE_ACTIVE, PHASE_TIMEOUT_MS)) ||
        FAILED(hr = IMMDevice_GetId(device, &after_id)) ||
        FAILED(hr = check_active_properties(device)) ||
        FAILED(hr = check_defaults(enumerator, defaults))) goto done;
    if (wcscmp(id, after_id)) { hr = E_UNEXPECTED; goto done; }
    puts("endpoint_reactivated");

    phase = "write_after_reattach";
    ULONGLONG before = stream.frames_written;
    hr = wait_for_transition(notifications, enumerator, defaults, &stream, &device, id, 0, 1000);
    if (hr != HRESULT_FROM_WIN32(ERROR_TIMEOUT)) goto done;
    if (stream.frames_written <= before) { hr = E_FAIL; goto done; }
    printf("probe_success retained_stream=1 active_notpresent_active=1 rear_frames_after_reconnect=%llu\n",
           (unsigned long long)(stream.frames_written - before));
    status = 0;

done:
    if (status) printf("probe_failure phase=%s hresult=%08lx\n", phase, (unsigned long)hr);
    if (registered) IMMDeviceEnumerator_UnregisterEndpointNotificationCallback(enumerator, &notifications->iface);
    if (stream.started) IAudioClient_Stop(stream.client);
    if (stream.render) IAudioRenderClient_Release(stream.render);
    if (stream.client) IAudioClient_Release(stream.client);
    CoTaskMemFree(stream.format);
    CoTaskMemFree(after_id);
    CoTaskMemFree(id);
    for (unsigned int i = 0; i < ARRAYSIZE(roles); ++i) CoTaskMemFree(defaults[i]);
    if (device) IMMDevice_Release(device);
    if (enumerator) IMMDeviceEnumerator_Release(enumerator);
    if (initialized) CoUninitialize();
    if (notifications) IMMNotificationClient_Release(&notifications->iface);
    return status;
}
