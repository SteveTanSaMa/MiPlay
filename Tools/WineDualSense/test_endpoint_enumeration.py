#!/usr/bin/env python3
"""Exercise the shared DualSense endpoint wrappers with a changing CoreAudio device list."""

import argparse
from pathlib import Path
import subprocess
import tempfile


PREFIX = r"""
#define _POSIX_C_SOURCE 200809L
#include <assert.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef uint32_t AudioObjectID, UInt32;
typedef int OSStatus;
typedef const void *CFStringRef;
typedef struct { int mSelector; } AudioObjectPropertyAddress;

#define kAudioObjectSystemObject 1
#define kAudioHardwarePropertyDevices 2
#define kAudioHardwarePropertyTranslateUIDToDevice 3
#define kCFStringEncodingUTF8 4
#define noErr 0
#define kAudioHardwareBadPropertySizeError (-1)
#define MGF_MAX_PADS 4
#define MGF_DEVICE_BASE 1000u

struct mgf_pad { int live; char uid[160]; };
static struct mgf_pad mgf_pads[MGF_MAX_PADS];
static pthread_mutex_t mgf_lock = PTHREAD_MUTEX_INITIALIZER;
static unsigned int published_pads, native_count;
static UInt32 native_capacity;
static int native_requires_room;
static int native_misreports_size;

static void mgf_scan(void)
{
    for (unsigned int i = 0; i < MGF_MAX_PADS; i++)
        mgf_pads[i].live = !!(published_pads & (1u << i));
}

static unsigned int mgf_live_count(void)
{
    unsigned int count = 0;
    for (unsigned int i = 0; i < MGF_MAX_PADS; i++) count += mgf_pads[i].live;
    return count;
}

static struct mgf_pad *mgf_pad_of(AudioObjectID id) { return NULL; }
static int mgf_is_stream(AudioObjectID id) { return 0; }
static OSStatus mgf_device_property(struct mgf_pad *pad, const AudioObjectPropertyAddress *addr,
                                    UInt32 *size, void *data)
{
    assert(!"unexpected synthetic property lookup");
    return -1;
}
static int CFStringGetCString(CFStringRef input, char *output, size_t capacity, int encoding)
{
    assert(!"unexpected UID translation");
    return 0;
}

static OSStatus AudioObjectGetPropertyDataSize(AudioObjectID id, const AudioObjectPropertyAddress *addr,
                                               UInt32 qsize, const void *q, UInt32 *size)
{
    assert(id == kAudioObjectSystemObject && addr->mSelector == kAudioHardwarePropertyDevices);
    *size = native_count * sizeof(AudioObjectID);
    return noErr;
}

static OSStatus AudioObjectGetPropertyData(AudioObjectID id, const AudioObjectPropertyAddress *addr,
                                          UInt32 qsize, const void *q, UInt32 *size, void *data)
{
    assert(id == kAudioObjectSystemObject && addr->mSelector == kAudioHardwarePropertyDevices);
    native_capacity = *size;
    UInt32 slots = *size / sizeof(AudioObjectID);
    if (native_count > slots && native_requires_room) return kAudioHardwareBadPropertySizeError;
    UInt32 written = native_count < slots ? native_count : slots;
    for (UInt32 i = 0; i < written; i++) ((AudioObjectID *)data)[i] = 17 + i;
    *size = written * sizeof(AudioObjectID);
    if (native_misreports_size) ++*size;
    return noErr;
}
"""


HARNESS = r"""
static const AudioObjectPropertyAddress devices = {kAudioHardwarePropertyDevices};

static UInt32 read_capacity(void)
{
    UInt32 room;
    assert(mgf_AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &devices, 0, NULL, &room) == noErr);
    return room;
}

static OSStatus read_devices(UInt32 *room, AudioObjectID *ids)
{
    return mgf_AudioObjectGetPropertyData(kAudioObjectSystemObject, &devices, 0, NULL, room, ids);
}

static void assert_devices(const AudioObjectID *actual, UInt32 bytes,
                           const AudioObjectID *expected, size_t expected_count)
{
    assert(bytes == expected_count * sizeof(AudioObjectID));
    assert(!memcmp(actual, expected, bytes));
}

int main(void)
{
    AudioObjectID ids[16] = {0};
    assert(!setenv("MIPLAY_DUALSENSE_DIR", "/test", 1));
    published_pads = 1u;
    native_count = 1;
    UInt32 room = read_capacity();
    /* HAL can fill every byte it receives with physical devices. Even if a
       headset appears here, it cannot consume the active pad's reserved slot. */
    native_count = 2;
    assert(read_devices(&room, ids) == noErr);
    assert_devices(ids, room, (const AudioObjectID[]){17, MGF_DEVICE_BASE}, 2);
    assert(native_capacity == sizeof(AudioObjectID));
    puts("physical growth preserves active pad");

    native_count = 1;
    room = read_capacity();
    native_count = 2;
    native_requires_room = 1;
    assert(read_devices(&room, ids) == kAudioHardwareBadPropertySizeError);
    room = read_capacity();
    assert(read_devices(&room, ids) == noErr);
    assert_devices(ids, room, (const AudioObjectID[]){17, 18, MGF_DEVICE_BASE}, 3);
    puts("physical growth error is retryable");

    room = read_capacity();
    native_count = 1;
    assert(read_devices(&room, ids) == noErr);
    assert_devices(ids, room, (const AudioObjectID[]){17, MGF_DEVICE_BASE}, 2);
    puts("physical shrink returns actual populated bytes");

    room = read_capacity();
    published_pads = 3u;
    assert(read_devices(&room, ids) == noErr);
    assert_devices(ids, room, (const AudioObjectID[]){17, MGF_DEVICE_BASE, MGF_DEVICE_BASE + 1}, 3);
    room = read_capacity();
    published_pads = 1u;
    assert(read_devices(&room, ids) == noErr);
    assert_devices(ids, room, (const AudioObjectID[]){17, MGF_DEVICE_BASE}, 2);
    puts("removing a second pad preserves the first");

    native_count = 2;
    room = read_capacity();
    native_count = 1;
    native_misreports_size = 1;
    assert(read_devices(&room, ids) == kAudioHardwareBadPropertySizeError);
    native_misreports_size = 0;
    puts("malformed HAL byte count is rejected");

    assert(!unsetenv("MIPLAY_DUALSENSE_DIR"));
    room = read_capacity();
    assert(room == sizeof(AudioObjectID));
    assert(read_devices(&room, ids) == noErr);
    assert_devices(ids, room, (const AudioObjectID[]){17}, 1);
    puts("disabled bridge follows native enumeration");
    return 0;
}
"""


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--header", type=Path, default=Path(__file__).with_name("dualsense_bt.h"))
    args = parser.parse_args()
    source = args.header.read_text()
    start = source.index("static OSStatus mgf_AudioObjectGetPropertyDataSize(")
    end = source.index("static OSStatus mgf_AudioObjectSetPropertyData(", start)
    with tempfile.TemporaryDirectory(prefix="miplay-dualsense-endpoints-") as directory:
        fixture = Path(directory) / "endpoints.c"
        executable = fixture.with_suffix("")
        fixture.write_text(PREFIX + source[start:end] + HARNESS)
        subprocess.run(
            ["clang", "-std=c11", "-Wall", "-Wextra", "-Werror", "-Wno-unused-function",
             "-Wno-unused-parameter", "-fsanitize=address,undefined", str(fixture), "-o", str(executable)],
            check=True,
        )
        subprocess.run([executable], check=True, timeout=10)


if __name__ == "__main__":
    main()
