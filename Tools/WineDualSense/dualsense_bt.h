/*
 * MacGameFix: the haptics output of a DualSense on Bluetooth.
 *
 * On a cable, macOS shows a DualSense as a 4-channel USB audio output, and
 * games play the pad's haptics on its channels 3 and 4. On Bluetooth there is
 * no such output. winebus.so (patch 0004), which shows the Bluetooth pad to
 * games as the wired one, opens a socket for each such pad in
 * the private directory named by MIPLAY_DUALSENSE_DIR. For each live socket,
 * this file adds a synthetic output with the wired pad's UID. Pull Wine's
 * render callback at the device period, filter channels 3 and 4 to 3 kHz,
 * and send them to the Bluetooth HID writer.
 *
 * Adapted from MacGameFix's Wine 11.17 patch by MiPlay for Wine 11.0.
 *
 * coreaudio.c reaches CoreAudio through the mgf_ functions below (the
 * #defines at the end); a call about anything other than these outputs goes
 * to CoreAudio unchanged.
 *
 * This library is free software; you can redistribute it and/or
 * modify it under the terms of the GNU Lesser General Public
 * License as published by the Free Software Foundation; either
 * version 2.1 of the License, or (at your option) any later version.
 */

#define MGF_MAX_PADS     5 /* four controllers plus a persistent standby endpoint */
#define MGF_DEVICE_BASE  0x4d470100u
#define MGF_STREAM_BASE  0x4d470200u
#define MGF_PLACEHOLDER_LOCATION 0xffffffffu
#define MGF_TAPS         257
#define MGF_PAD_RATE     3000

struct mgf_pad
{
    unsigned int location, pid;
    char uid[160], name[64], model[80], socket[104];
    UInt32 period;
    Float32 volume[9];  /* element 0 is the master */
    BOOL live, connected, reserved;
};

struct mgf_unit
{
    struct mgf_unit *next;
    AudioComponentInstance unit;
    int pad;
    AURenderCallbackStruct callback;
    AudioStreamBasicDescription format;
    BOOL have_format, running;
    atomic_bool quit;
    pthread_t thread;
    int fd;
    struct sockaddr_un socket_address;
    UInt64 reconnect_after;
    unsigned int trace_id;
    /* A 257-tap windowed-sinc filter, cut at 1.2 kHz, for the pad's 3 kHz. */
    float taps[MGF_TAPS], history[MGF_TAPS][2];
    unsigned int at;
    double phase;
};

static pthread_mutex_t mgf_lock = PTHREAD_MUTEX_INITIALIZER;
static struct mgf_pad mgf_pads[MGF_MAX_PADS];
static struct mgf_unit *mgf_units;
static atomic_uint mgf_stream_sequence;

static void mgf_set_placeholder(struct mgf_pad *pad)
{
    if (!pad->location)
    {
        pad->period = 480;
        for (unsigned int i = 0; i < 9; i++) pad->volume[i] = 1.0f;
    }
    pad->location = MGF_PLACEHOLDER_LOCATION;
    pad->pid = 0x0ce6;
    snprintf(pad->uid, sizeof(pad->uid),
             "AppleUSBAudioEngine:Sony Interactive Entertainment:DualSense Wireless Controller:%x:1",
             MGF_PLACEHOLDER_LOCATION);
    snprintf(pad->name, sizeof(pad->name), "DualSense Wireless Controller");
    snprintf(pad->model, sizeof(pad->model), "DualSense Wireless Controller:054C:%04X", pad->pid);
    pad->socket[0] = '\0';
    pad->live = TRUE;
    pad->connected = FALSE;
}

static const char *mgf_dir(void)
{
    const char *dir = getenv("MIPLAY_DUALSENSE_DIR");
    struct stat st;

    if (!dir || dir[0] != '/' || strlen(dir) + sizeof("/pad-01234567-0123-0123.sock") > sizeof(((struct sockaddr_un *)0)->sun_path))
        return NULL;
    if (lstat(dir, &st) || !S_ISDIR(st.st_mode) || st.st_uid != getuid() || (st.st_mode & 0777) != 0700)
        return NULL;
    return dir;
}

/* A socket is live when winebus.so is bound to it: connecting to one left by a
 * process that is gone is refused. */
static BOOL mgf_socket_live(const char *path)
{
    struct sockaddr_un addr = {.sun_family = AF_UNIX};
    int fd = socket(AF_UNIX, SOCK_DGRAM, 0);
    BOOL live;
    struct stat st;

    if (fd < 0) return FALSE;
    if (lstat(path, &st) || !S_ISSOCK(st.st_mode) || st.st_uid != getuid())
    {
        close(fd);
        return FALSE;
    }
    snprintf(addr.sun_path, sizeof(addr.sun_path), "%s", path);
    live = !connect(fd, (struct sockaddr *)&addr, sizeof(addr));
    close(fd);
    return live;
}

/* Genshin closes its motion stream permanently when the standby UID
 * disappears. Keep that endpoint and let mgf_refresh_socket_address route
 * it to a physical pad. The pad still needs its own UID for HID pairing. */
static BOOL mgf_keep_standby(void)
{
    const char *path = getenv("MIPLAY_GUI_GAME_EXECUTABLE");
    const char *name;
    if (!path) return FALSE;
    name = strrchr(path, '\\');
    name = name ? name + 1 : path;
    if ((path = strrchr(name, '/'))) name = path + 1;
    return !strcasecmp(name, "YuanShen.exe") || !strcasecmp(name, "GenshinImpact.exe");
}

/* Looks at the sockets again. A pad keeps its slot, and so its object ID, for
 * as long as this process lives. */
static void mgf_scan(void)
{
    const char *dir = mgf_dir();
    char path[sizeof(((struct sockaddr_un *)0)->sun_path)];
    struct dirent *entry;
    unsigned int location, pid, physical, i;
    DIR *d;

    pthread_mutex_lock(&mgf_lock);
    for (i = 0; i < MGF_MAX_PADS; i++)
    {
        mgf_pads[i].live = FALSE;
        mgf_pads[i].connected = FALSE;
    }
    if (dir && (d = opendir(dir)))
    {
        while ((entry = readdir(d)))
        {
            struct mgf_pad *pad = NULL;
            const char *product;

            int end = 0;
            if (sscanf(entry->d_name, "pad-%8x-%4x-%4x.sock%n", &location, &pid, &physical, &end) != 3 ||
                end != sizeof("pad-01234567-0123-0123.sock") - 1 || entry->d_name[end] || !location || pid != physical ||
                (pid != 0x0ce6 && pid != 0x0df2))
                continue;
            if (snprintf(path, sizeof(path), "%s/%s", dir, entry->d_name) >= sizeof(path))
                continue;
            if (!mgf_socket_live(path)) continue;
            for (i = 0; i < MGF_MAX_PADS && !pad; i++)
                if (mgf_pads[i].location == location && mgf_pads[i].pid == pid) pad = &mgf_pads[i];
            if (!pad && mgf_pads[0].reserved && !mgf_pads[0].connected &&
                !(mgf_pads[0].location == MGF_PLACEHOLDER_LOCATION && mgf_keep_standby()))
                pad = &mgf_pads[0];
            for (i = 0; i < MGF_MAX_PADS && !pad; i++)
                if (!mgf_pads[i].location) pad = &mgf_pads[i];
            if (!pad) continue;
            product = pid == 0x0df2 ? "DualSense Edge Wireless Controller" : "DualSense Wireless Controller";
            if (!pad->location)
            {
                pad->period = 480;
                for (i = 0; i < 9; i++) pad->volume[i] = 1.0f;
            }
            if (!pad->location || (pad->reserved && pad == &mgf_pads[0] && !pad->connected))
            {
                pad->location = location;
                pad->pid = pid;
            }
            snprintf(pad->uid, sizeof(pad->uid), "AppleUSBAudioEngine:Sony Interactive Entertainment:%s:%x:1",
                     product, location);
            snprintf(pad->name, sizeof(pad->name), "%s", product);
            snprintf(pad->model, sizeof(pad->model), "%s:054C:%04X", product, pid);
            snprintf(pad->socket, sizeof(pad->socket), "%s", path);
            pad->live = TRUE;
            pad->connected = TRUE;
        }
        closedir(d);
    }
    if (dir)
    {
        mgf_pads[0].reserved = TRUE;
        if (!mgf_pads[0].connected) mgf_set_placeholder(&mgf_pads[0]);
    }
    pthread_mutex_unlock(&mgf_lock);
}

static struct mgf_pad *mgf_pad_of(AudioObjectID id)
{
    if (id < MGF_DEVICE_BASE || id >= MGF_DEVICE_BASE + MGF_MAX_PADS) return NULL;
    return &mgf_pads[id - MGF_DEVICE_BASE];
}

static BOOL mgf_is_stream(AudioObjectID id)
{
    return id >= MGF_STREAM_BASE && id < MGF_STREAM_BASE + MGF_MAX_PADS;
}

static OSStatus mgf_device_property(struct mgf_pad *pad, const AudioObjectPropertyAddress *addr,
                                    UInt32 *size, void *data)
{
    BOOL output = addr->mScope != kAudioDevicePropertyScopeInput;
    unsigned int index = pad - mgf_pads;

    switch (addr->mSelector)
    {
    case kAudioDevicePropertyStreamConfiguration:
        if (!data) { *size = sizeof(AudioBufferList); return noErr; }
        if (*size < sizeof(AudioBufferList)) return kAudioHardwareBadPropertySizeError;
        {
            AudioBufferList *list = data;
            list->mNumberBuffers = output ? 1 : 0;
            list->mBuffers[0].mNumberChannels = 4;
            list->mBuffers[0].mDataByteSize = 0;
            list->mBuffers[0].mData = NULL;
        }
        *size = sizeof(AudioBufferList);
        return noErr;
    case kAudioObjectPropertyName:
    case kAudioDevicePropertyDeviceUID:
    case kAudioDevicePropertyModelUID:
        if (!data) { *size = sizeof(CFStringRef); return noErr; }
        if (*size < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
        *(CFStringRef *)data = CFStringCreateWithCString(NULL,
            addr->mSelector == kAudioObjectPropertyName ? pad->name :
            addr->mSelector == kAudioDevicePropertyDeviceUID ? pad->uid : pad->model, kCFStringEncodingUTF8);
        *size = sizeof(CFStringRef);
        return noErr;
    case kAudioDevicePropertyTransportType:
        if (!data) { *size = sizeof(UInt32); return noErr; }
        *(UInt32 *)data = kAudioDeviceTransportTypeUSB;
        *size = sizeof(UInt32);
        return noErr;
    case kAudioDevicePropertyBufferFrameSizeRange:
        if (!data) { *size = sizeof(AudioValueRange); return noErr; }
        ((AudioValueRange *)data)->mMinimum = 32;
        ((AudioValueRange *)data)->mMaximum = 4096;
        *size = sizeof(AudioValueRange);
        return noErr;
    case kAudioDevicePropertyBufferFrameSize:
        if (!data) { *size = sizeof(UInt32); return noErr; }
        *(UInt32 *)data = pad->period;
        *size = sizeof(UInt32);
        return noErr;
    case kAudioDevicePropertyNominalSampleRate:
        if (!data) { *size = sizeof(Float64); return noErr; }
        *(Float64 *)data = 48000;
        *size = sizeof(Float64);
        return noErr;
    case kAudioDevicePropertyStreams:
        if (!data) { *size = output ? sizeof(AudioStreamID) : 0; return noErr; }
        if (output) *(AudioStreamID *)data = MGF_STREAM_BASE + index;
        *size = output ? sizeof(AudioStreamID) : 0;
        return noErr;
    case kAudioDevicePropertyLatency:
        if (!data) { *size = sizeof(UInt32); return noErr; }
        *(UInt32 *)data = 0;
        *size = sizeof(UInt32);
        return noErr;
    }
    /* No preferred layout, so Wine counts the four channels and calls them quad,
     * as Windows has the wired pad. */
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus mgf_AudioObjectGetPropertyDataSize(AudioObjectID id, const AudioObjectPropertyAddress *addr,
                                                   UInt32 qsize, const void *q, UInt32 *size)
{
    struct mgf_pad *pad;
    OSStatus sc;

    if (id == kAudioObjectSystemObject && addr->mSelector == kAudioHardwarePropertyDevices &&
        getenv("MIPLAY_DUALSENSE_DIR"))
    {
        if ((sc = AudioObjectGetPropertyDataSize(id, addr, qsize, q, size))) return sc;
        /* The HAL device list can change between the size query and the read.
         * Reserve room for the bridge separately from the physical devices. */
        *size += MGF_MAX_PADS * sizeof(AudioObjectID);
        return noErr;
    }
    if ((pad = mgf_pad_of(id))) return mgf_device_property(pad, addr, size, NULL);
    if (mgf_is_stream(id)) { *size = sizeof(UInt32); return noErr; }
    return AudioObjectGetPropertyDataSize(id, addr, qsize, q, size);
}

static OSStatus mgf_AudioObjectGetPropertyData(AudioObjectID id, const AudioObjectPropertyAddress *addr,
                                               UInt32 qsize, const void *q, UInt32 *size, void *data)
{
    struct mgf_pad *pad;
    unsigned int i;
    OSStatus sc;

    if (id == kAudioObjectSystemObject && addr->mSelector == kAudioHardwarePropertyDevices &&
        getenv("MIPLAY_DUALSENSE_DIR"))
    {
        const UInt32 reserve = MGF_MAX_PADS * sizeof(AudioObjectID);
        UInt32 physical_capacity;

        if (*size < reserve) return kAudioHardwareBadPropertySizeError;
        physical_capacity = *size - reserve;
        *size = physical_capacity;
        /* Propagate HAL errors so MMDevice keeps the previous snapshot. */
        if ((sc = AudioObjectGetPropertyData(id, addr, qsize, q, size, data))) return sc;
        if (*size > physical_capacity || *size % sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;

        mgf_scan();
        pthread_mutex_lock(&mgf_lock);
        for (i = 0; i < MGF_MAX_PADS; i++)
        {
            if (!mgf_pads[i].live) continue;
            ((AudioObjectID *)data)[*size / sizeof(AudioObjectID)] = MGF_DEVICE_BASE + i;
            *size += sizeof(AudioObjectID);
        }
        pthread_mutex_unlock(&mgf_lock);
        return noErr;
    }
    if (id == kAudioObjectSystemObject && addr->mSelector == kAudioHardwarePropertyTranslateUIDToDevice &&
        q && qsize == sizeof(CFStringRef) && *size >= sizeof(AudioObjectID))
    {
        char uid[160];

        if (CFStringGetCString(*(CFStringRef *)q, uid, sizeof(uid), kCFStringEncodingUTF8))
        {
            mgf_scan();
            pthread_mutex_lock(&mgf_lock);
            for (i = 0; i < MGF_MAX_PADS; i++)
            {
                if (!mgf_pads[i].live || strcmp(uid, mgf_pads[i].uid)) continue;
                *(AudioObjectID *)data = MGF_DEVICE_BASE + i;
                *size = sizeof(AudioObjectID);
                pthread_mutex_unlock(&mgf_lock);
                return noErr;
            }
            pthread_mutex_unlock(&mgf_lock);
        }
    }
    if ((pad = mgf_pad_of(id)))
    {
        pthread_mutex_lock(&mgf_lock);
        sc = mgf_device_property(pad, addr, size, data);
        pthread_mutex_unlock(&mgf_lock);
        return sc;
    }
    if (mgf_is_stream(id))
    {
        *(UInt32 *)data = 0;  /* kAudioStreamPropertyLatency, the only one asked */
        *size = sizeof(UInt32);
        return noErr;
    }
    return AudioObjectGetPropertyData(id, addr, qsize, q, size, data);
}

static OSStatus mgf_AudioObjectSetPropertyData(AudioObjectID id, const AudioObjectPropertyAddress *addr,
                                               UInt32 qsize, const void *q, UInt32 size, const void *data)
{
    struct mgf_pad *pad;

    if (!(pad = mgf_pad_of(id))) return AudioObjectSetPropertyData(id, addr, qsize, q, size, data);
    if (addr->mSelector == kAudioDevicePropertyBufferFrameSize && size == sizeof(UInt32))
    {
        UInt32 frames = *(const UInt32 *)data;
        if (frames < 32 || frames > 4096) return kAudioHardwareIllegalOperationError;
        pthread_mutex_lock(&mgf_lock);
        pad->period = frames;
        pthread_mutex_unlock(&mgf_lock);
        return noErr;
    }
    if (addr->mSelector == kAudioDevicePropertyVolumeScalar && size == sizeof(Float32) && addr->mElement < 9)
    {
        pthread_mutex_lock(&mgf_lock);
        pad->volume[addr->mElement] = *(const Float32 *)data;
        pthread_mutex_unlock(&mgf_lock);
        return noErr;
    }
    return kAudioHardwareUnknownPropertyError;
}

static struct mgf_unit *mgf_unit_of(AudioComponentInstance unit)
{
    struct mgf_unit *u;

    pthread_mutex_lock(&mgf_lock);
    for (u = mgf_units; u && u->unit != unit; u = u->next);
    pthread_mutex_unlock(&mgf_lock);
    return u;
}

static float mgf_sample(const struct mgf_unit *u, const BYTE *frame, unsigned int channel)
{
    const AudioStreamBasicDescription *f = &u->format;
    unsigned int bytes = f->mBitsPerChannel / 8;
    const BYTE *p = frame + channel * bytes;

    if (f->mFormatFlags & kAudioFormatFlagIsFloat) return bytes == 8 ? *(const double *)p : *(const float *)p;
    switch (bytes)
    {
    case 2: return *(const INT16 *)p / 32768.0f;
    case 3: return (INT32)((UINT32)p[0] << 8 | (UINT32)p[1] << 16 | (UINT32)p[2] << 24) / 2147483648.0f;
    case 4: return *(const INT32 *)p / 2147483648.0f;
    }
    return 0;
}

/* One input frame of channels 3 and 4 into the filter; a 3 kHz frame out when
 * one is due. */
static BOOL mgf_resample(struct mgf_unit *u, float left, float right, signed char out[2])
{
    double a = 0, b = 0;
    unsigned int k, at;

    u->history[u->at][0] = isfinite(left) ? left : 0;
    u->history[u->at][1] = isfinite(right) ? right : 0;
    u->at = (u->at + 1) % MGF_TAPS;
    u->phase += MGF_PAD_RATE;
    if (u->phase + 1e-6 < u->format.mSampleRate) return FALSE;
    u->phase -= u->format.mSampleRate;
    for (k = 0, at = u->at; k < MGF_TAPS; k++)
    {
        at = (at + MGF_TAPS - 1) % MGF_TAPS;
        a += u->taps[k] * u->history[at][0];
        b += u->taps[k] * u->history[at][1];
    }
    out[0] = (signed char)lrint(fmax(-128, fmin(127, a * 127)));
    out[1] = (signed char)lrint(fmax(-128, fmin(127, b * 127)));
    return TRUE;
}

static void mgf_filter_init(struct mgf_unit *u)
{
    double sum = 0, cut = 1200 / u->format.mSampleRate;
    unsigned int i;

    for (i = 0; i < MGF_TAPS; i++)
    {
        double x = (double)i - (MGF_TAPS - 1) / 2;
        u->taps[i] = (x ? sin(2 * M_PI * cut * x) / (M_PI * x) : 2 * cut) *
                     (0.5 - 0.5 * cos(2 * M_PI * i / (MGF_TAPS - 1)));
        sum += u->taps[i];
    }
    for (i = 0; i < MGF_TAPS; i++) u->taps[i] /= sum;
    memset(u->history, 0, sizeof(u->history));
    u->at = 0;
    u->phase = 0;
}

static UInt64 mgf_ticks(double seconds)
{
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    return (UInt64)(seconds * 1e9 * timebase.denom / timebase.numer);
}

static int mgf_connect_stream(const struct sockaddr_un *addr)
{
    int fd, error, suppress_sigpipe = 1;

    if ((fd = socket(AF_UNIX, SOCK_DGRAM, 0)) < 0) return -1;
    if (fcntl(fd, F_SETFD, FD_CLOEXEC) || fcntl(fd, F_SETFL, O_NONBLOCK) ||
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &suppress_sigpipe, sizeof(suppress_sigpipe)) ||
        connect(fd, (const struct sockaddr *)addr, sizeof(*addr)))
    {
        error = errno;
        close(fd);
        errno = error;
        return -1;
    }
    return fd;
}

/* The reserved endpoint may be opened before a pad has a Bluetooth writer.
 * Refresh its peer when sending so a later attachment can start haptics on the
 * already-running render unit. */
static BOOL mgf_refresh_socket_address(struct mgf_unit *u)
{
    char path[sizeof(((struct sockaddr_un *)0)->sun_path)] = {0};
    struct mgf_pad *pad;
    unsigned int i;

    mgf_scan();
    pthread_mutex_lock(&mgf_lock);
    pad = &mgf_pads[u->pad];
    if (pad->connected && pad->socket[0])
        snprintf(path, sizeof(path), "%s", pad->socket);
    else if (pad->reserved)
    {
        for (i = 0; i < MGF_MAX_PADS; i++)
        {
            if (!mgf_pads[i].connected || !mgf_pads[i].socket[0]) continue;
            snprintf(path, sizeof(path), "%s", mgf_pads[i].socket);
            break;
        }
    }
    pthread_mutex_unlock(&mgf_lock);

    if (!path[0])
    {
        u->socket_address.sun_path[0] = '\0';
        errno = ENOTCONN;
        return FALSE;
    }
    u->socket_address = (struct sockaddr_un){.sun_family = AF_UNIX};
    snprintf(u->socket_address.sun_path, sizeof(u->socket_address.sun_path), "%s", path);
    return TRUE;
}

/* The render thread owns the connected descriptor until it joins on stop.
 * A reconnected pad binds the same path, but the old datagram peer is gone.
 * Discard packets while disconnected instead of replaying stale vibration. */
static ssize_t mgf_send_haptics(struct mgf_unit *u, const void *packet, size_t bytes)
{
    ssize_t sent;
    int error;
    UInt64 now;

    if (u->fd < 0)
    {
        now = mach_absolute_time();
        if (now < u->reconnect_after)
        {
            errno = ENOTCONN;
            return -1;
        }
        u->reconnect_after = now + mgf_ticks(0.25);
        if (!mgf_refresh_socket_address(u)) return -1;
        if ((u->fd = mgf_connect_stream(&u->socket_address)) < 0) return -1;
        fprintf(stderr, "MiPlay: DualSense host_pid=%d stream=%u event=bridge_reconnected\n",
                getpid(), u->trace_id);
    }

    if ((sent = send(u->fd, packet, bytes, MSG_DONTWAIT)) >= 0) return sent;
    error = errno;
    switch (error)
    {
    case EPIPE:
    case ENOTCONN:
    case ECONNREFUSED:
    case ECONNRESET:
    case ENOENT:
        close(u->fd);
        u->fd = -1;
        u->reconnect_after = mach_absolute_time() + mgf_ticks(0.25);
        fprintf(stderr, "MiPlay: DualSense host_pid=%d stream=%u event=bridge_disconnected errno=%d\n",
                getpid(), u->trace_id, error);
        break;
    }
    errno = error;
    return -1;
}

/* The output's clock: Wine's render callback at the device period, on a
 * thread with an audio deadline (a plain sleep is coalesced by up to 100 ms
 * while another app holds Game Mode). */
static void *mgf_render(void *arg)
{
    struct mgf_unit *u = arg;
    struct mgf_pad *pad = &mgf_pads[u->pad];
    UInt32 frames;
    UInt32 channels = u->format.mChannelsPerFrame, stride = u->format.mBytesPerFrame;
    double seconds;
    struct { char magic[4]; signed char samples[2 * 256]; } packet = {{'M', 'G', 'F', 'H'}};
    thread_time_constraint_policy_data_t policy;
    AudioBufferList list;
    AudioTimeStamp stamp = {0};
    UInt64 deadline, period_ticks;
    BYTE *buffer;
    UInt32 i;
    BOOL has_rear_signal = FALSE;
    unsigned long long sent_signals = 0, failed_signals = 0;

    pthread_mutex_lock(&mgf_lock);
    frames = pad->period ? pad->period : 480;
    pthread_mutex_unlock(&mgf_lock);
    seconds = (double)frames / u->format.mSampleRate;
    period_ticks = mgf_ticks(seconds);
    if (!(buffer = calloc(frames, stride)))
    {
        fprintf(stderr, "MiPlay: DualSense host_pid=%d stream=%u event=render_allocation_failed\n",
                getpid(), u->trace_id);
        return NULL;
    }
    policy.period = (uint32_t)period_ticks;
    policy.computation = (uint32_t)mgf_ticks(0.001);
    policy.constraint = (uint32_t)mgf_ticks(seconds / 2);
    policy.preemptible = TRUE;
    thread_policy_set(pthread_mach_thread_np(pthread_self()), THREAD_TIME_CONSTRAINT_POLICY,
                      (thread_policy_t)&policy, THREAD_TIME_CONSTRAINT_POLICY_COUNT);
    stamp.mFlags = kAudioTimeStampSampleTimeValid | kAudioTimeStampHostTimeValid;
    deadline = mach_absolute_time();
    while (!atomic_load_explicit(&u->quit, memory_order_relaxed))
    {
        AudioUnitRenderActionFlags flags = 0;
        unsigned int count = 0;

        list.mNumberBuffers = 1;
        list.mBuffers[0].mNumberChannels = channels;
        list.mBuffers[0].mDataByteSize = frames * stride;
        list.mBuffers[0].mData = buffer;
        stamp.mHostTime = deadline;
        if (u->callback.inputProc(u->callback.inputProcRefCon, &flags, &stamp, 0, frames, &list))
            memset(buffer, 0, frames * stride);
        stamp.mSampleTime += frames;

        if (channels >= 4)
        {
            float gain3, gain4;

            pthread_mutex_lock(&mgf_lock);
            gain3 = pad->volume[0] * pad->volume[3];
            gain4 = pad->volume[0] * pad->volume[4];
            pthread_mutex_unlock(&mgf_lock);

            for (i = 0; i < frames && count < 256; i++)
            {
                const BYTE *frame = buffer + i * stride;
                float left = mgf_sample(u, frame, 2), right = mgf_sample(u, frame, 3);

                if (!has_rear_signal && ((isfinite(left) && left != 0) || (isfinite(right) && right != 0)))
                {
                    /* Host pthreads have no Wine TEB for the Wine logger. */
                    fprintf(stderr, "MiPlay: DualSense host_pid=%d stream=%u event=nonzero_rear_channels\n",
                            getpid(), u->trace_id);
                    has_rear_signal = TRUE;
                }
                if (mgf_resample(u, left * gain3, right * gain4, packet.samples + 2 * count)) count++;
            }
            if (count)
            {
                size_t bytes = 4 + 2 * count;
                ssize_t sent = mgf_send_haptics(u, &packet, bytes);
                int send_error = sent < 0 ? errno : 0;

                for (i = 0; i < 2 * count && !packet.samples[i]; ++i);
                if (i < 2 * count)
                {
                    if (sent == (ssize_t)bytes)
                    {
                        ++sent_signals;
                        if (sent_signals == 1)
                            fprintf(stderr, "MiPlay: DualSense host_pid=%d stream=%u event=nonzero_forwarded\n",
                                    getpid(), u->trace_id);
                    }
                    else if (send_error != ENOTCONN)
                    {
                        ++failed_signals;
                        if (failed_signals == 1)
                            fprintf(stderr, "MiPlay: DualSense host_pid=%d stream=%u event=nonzero_forward_failed errno=%d\n",
                                    getpid(), u->trace_id, send_error);
                    }
                }
            }
        }

        deadline += period_ticks;
        /* After a stall longer than a few periods, start the clock again rather
         * than pull a burst. */
        if (mach_absolute_time() > deadline + 4 * period_ticks) deadline = mach_absolute_time();
        mach_wait_until(deadline);
    }
    free(buffer);
    fprintf(stderr, "MiPlay: DualSense host_pid=%d stream=%u event=stream_closed nonzero_rear_channels=%u forwarded_packets=%llu failed_packets=%llu\n",
            getpid(), u->trace_id, (unsigned int)has_rear_signal, sent_signals, failed_signals);
    return NULL;
}

static OSStatus mgf_AudioUnitSetProperty(AudioUnit unit, AudioUnitPropertyID prop, AudioUnitScope scope,
                                         AudioUnitElement element, const void *data, UInt32 size)
{
    struct mgf_unit *u;

    if (prop == kAudioOutputUnitProperty_CurrentDevice && size == sizeof(AudioDeviceID) &&
        mgf_pad_of(*(const AudioDeviceID *)data))
    {
        if (!(u = mgf_unit_of(unit)) && (u = calloc(1, sizeof(*u))))
        {
            u->unit = unit;
            u->fd = -1;
            atomic_init(&u->quit, false);
            pthread_mutex_lock(&mgf_lock);
            u->next = mgf_units;
            mgf_units = u;
            pthread_mutex_unlock(&mgf_lock);
        }
        if (!u) return kAudio_MemFullError;
        u->pad = *(const AudioDeviceID *)data - MGF_DEVICE_BASE;
        return noErr;
    }
    if (!(u = mgf_unit_of(unit))) return AudioUnitSetProperty(unit, prop, scope, element, data, size);

    switch (prop)
    {
    case kAudioUnitProperty_StreamFormat:
    {
        const AudioStreamBasicDescription *f = data;
        UInt32 bits;

        if (size < sizeof(*f)) return kAudioUnitErr_InvalidPropertyValue;
        bits = f->mBitsPerChannel;
        if (f->mFormatID != kAudioFormatLinearPCM ||
            (f->mFormatFlags & kAudioFormatFlagIsNonInterleaved) ||
            !f->mChannelsPerFrame || f->mChannelsPerFrame > 8 ||
            f->mSampleRate < 8000 || f->mSampleRate > 192000 ||
            f->mBytesPerFrame != f->mChannelsPerFrame * bits / 8 ||
            ((f->mFormatFlags & kAudioFormatFlagIsFloat) ? bits != 32 && bits != 64
                                                         : bits != 16 && bits != 24 && bits != 32))
            return kAudioUnitErr_FormatNotSupported;
        u->format = *f;
        u->have_format = TRUE;
        return noErr;
    }
    case kAudioUnitProperty_SetRenderCallback:
        if (size < sizeof(AURenderCallbackStruct)) return kAudioUnitErr_InvalidPropertyValue;
        u->callback = *(const AURenderCallbackStruct *)data;
        return noErr;
    }
    return noErr;
}

static OSStatus mgf_AudioUnitGetProperty(AudioUnit unit, AudioUnitPropertyID prop, AudioUnitScope scope,
                                         AudioUnitElement element, void *data, UInt32 *size)
{
    struct mgf_unit *u = mgf_unit_of(unit);

    if (!u) return AudioUnitGetProperty(unit, prop, scope, element, data, size);
    if (prop == kAudioUnitProperty_StreamFormat && u->have_format && *size >= sizeof(u->format))
    {
        *(AudioStreamBasicDescription *)data = u->format;
        *size = sizeof(u->format);
        return noErr;
    }
    return kAudioUnitErr_InvalidProperty;
}

static OSStatus mgf_AudioUnitInitialize(AudioUnit unit)
{
    struct mgf_unit *u = mgf_unit_of(unit);

    if (!u) return AudioUnitInitialize(unit);
    return u->have_format && u->callback.inputProc ? noErr : kAudioUnitErr_Uninitialized;
}

static OSStatus mgf_AudioOutputUnitStart(AudioUnit unit)
{
    struct mgf_unit *u = mgf_unit_of(unit);
    BOOL connected;

    if (!u) return AudioOutputUnitStart(unit);
    if (u->running) return noErr;
    mgf_filter_init(u);
    u->fd = -1;
    u->reconnect_after = 0;
    connected = mgf_refresh_socket_address(u);
    if (connected && (u->fd = mgf_connect_stream(&u->socket_address)) < 0) connected = FALSE;

    atomic_store_explicit(&u->quit, false, memory_order_relaxed);
    if (pthread_create(&u->thread, NULL, mgf_render, u))
    {
        if (u->fd >= 0) close(u->fd);
        u->fd = -1;
        return kAudioHardwareUnspecifiedError;
    }
    u->running = TRUE;
    fprintf(stderr, "MiPlay: DualSense host_pid=%d stream=%u event=bridge_opened controller_connected=%u channels=%u rate=%.0f bits=%u\n",
            getpid(), u->trace_id, (unsigned int)connected,
            (unsigned int)u->format.mChannelsPerFrame, u->format.mSampleRate,
            (unsigned int)u->format.mBitsPerChannel);
    return noErr;
}

static OSStatus mgf_AudioOutputUnitStop(AudioUnit unit)
{
    struct mgf_unit *u = mgf_unit_of(unit);

    if (!u) return AudioOutputUnitStop(unit);
    if (!u->running) return noErr;
    atomic_store_explicit(&u->quit, true, memory_order_relaxed);
    pthread_join(u->thread, NULL);
    if (u->fd >= 0) close(u->fd);
    u->fd = -1;
    u->running = FALSE;
    return noErr;
}

static OSStatus mgf_AudioComponentInstanceDispose(AudioComponentInstance unit)
{
    struct mgf_unit *u = mgf_unit_of(unit), **p;

    if (u)
    {
        mgf_AudioOutputUnitStop(unit);
        pthread_mutex_lock(&mgf_lock);
        for (p = &mgf_units; *p; p = &(*p)->next)
            if (*p == u) { *p = u->next; break; }
        pthread_mutex_unlock(&mgf_lock);
        free(u);
    }
    return AudioComponentInstanceDispose(unit);
}

#define AudioObjectGetPropertyDataSize mgf_AudioObjectGetPropertyDataSize
#define AudioObjectGetPropertyData mgf_AudioObjectGetPropertyData
#define AudioObjectSetPropertyData mgf_AudioObjectSetPropertyData
#define AudioUnitSetProperty mgf_AudioUnitSetProperty
#define AudioUnitGetProperty mgf_AudioUnitGetProperty
#define AudioUnitInitialize mgf_AudioUnitInitialize
#define AudioOutputUnitStart mgf_AudioOutputUnitStart
#define AudioOutputUnitStop mgf_AudioOutputUnitStop
#define AudioComponentInstanceDispose mgf_AudioComponentInstanceDispose
