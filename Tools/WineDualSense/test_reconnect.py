#!/usr/bin/env python3
"""Exercise WineBus bridge retirement with real Unix sockets and fake HID."""

import argparse
import os
from pathlib import Path
import subprocess
import tempfile


PREFIX = r"""
#include <CoreFoundation/CoreFoundation.h>
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

typedef uint8_t BYTE;
typedef unsigned int DWORD, UINT;
typedef uint32_t UINT32;
typedef int32_t IOReturn;
typedef int BOOL;
typedef CFTypeRef IOHIDDeviceRef;

#define TRUE 1
#define FALSE 0
#define DS_EDGE_PID 0x0df2
#define ARRAY_SIZE(array) (sizeof(array) / sizeof(*(array)))
#define TRACE_ON(channel) FALSE
#define WARN(...) fprintf(stderr, __VA_ARGS__)
#define kIOHIDReportTypeFeature 2
#define kIOHIDReportTypeOutput 1
#define kIOReturnSuccess 0
#define min(a, b) ((a) < (b) ? (a) : (b))

static pthread_mutex_t calibration_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t calibration_gate = PTHREAD_COND_INITIALIZER;
static BOOL delay_calibration, calibration_entered;
static unsigned int calibration_calls;
static BOOL exercise_pcm;
static pthread_mutex_t reports_lock = PTHREAD_MUTEX_INITIALIZER;
static struct { unsigned int formats, data; } reports[2];

static IOReturn IOHIDDeviceSetReport(IOHIDDeviceRef device, unsigned int type, int id,
                                    const BYTE *report, long size)
{
    int slot = CFEqual(device, CFSTR("reconnected PCM controller"));
    IOReturn status = kIOReturnSuccess;
    assert(exercise_pcm && type == kIOHIDReportTypeOutput && id == report[0]);
    assert(slot || CFEqual(device, CFSTR("first PCM controller")));
    pthread_mutex_lock(&reports_lock);
    if (id == 0x33)
    {
        assert(!reports[slot].data && size == 206 && report[10] == 0);
        assert(report[13] == (slot ? 52 : 51));
        reports[slot].formats++;
        if (slot && reports[slot].formats == 1) status = (IOReturn)0xe00002bc;
    }
    else if (id == 0x32)
    {
        assert(reports[slot].formats == (slot ? 2 : 1) && size == 142);
        reports[slot].data++;
    }
    else assert(id == 0x31);
    pthread_mutex_unlock(&reports_lock);
    return status;
}

static int IOHIDDeviceGetReport(IOHIDDeviceRef device, unsigned int type, unsigned int report,
                               BYTE *buffer, CFIndex *length)
{
    assert(device && type == kIOHIDReportTypeFeature && report == 0x05);
    assert(buffer[0] == 0x05 && *length == 41);
    pthread_mutex_lock(&calibration_lock);
    calibration_calls++;
    if (delay_calibration)
    {
        calibration_entered = TRUE;
        pthread_cond_broadcast(&calibration_gate);
        while (delay_calibration) pthread_cond_wait(&calibration_gate, &calibration_lock);
    }
    pthread_mutex_unlock(&calibration_lock);
    return 0;
}
"""


WRITER = r"""
static void *bt_writer(void *arg)
{
    struct bt_pad *pad = arg;
    if (exercise_pcm) return fixture_pcm_writer(arg);
    while (!pad->quit) semaphore_wait(pad->wake);
    return NULL;
}
"""


HARNESS = r"""
static const unsigned int dualsense = 0x0ce6;

static void wait_for_thread(void)
{
    struct timespec delay = {0, 1000000};
    nanosleep(&delay, NULL);
}

static int connect_to_pad(const struct bt_pad *pad)
{
    struct sockaddr_un addr = {.sun_family = AF_UNIX};
    int fd = socket(AF_UNIX, SOCK_DGRAM, 0), suppress_sigpipe = 1;
    assert(fd >= 0);
    assert(setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &suppress_sigpipe, sizeof(suppress_sigpipe)) == 0);
    snprintf(addr.sun_path, sizeof(addr.sun_path), "%s", pad->path);
    assert(connect(fd, (struct sockaddr *)&addr, sizeof(addr)) == 0);
    return fd;
}

static ssize_t send_sample(int fd, char value)
{
    char packet[] = {'M', 'G', 'F', 'H', value, value};
    return send(fd, packet, sizeof(packet), MSG_DONTWAIT);
}

static void expect_sample(struct bt_pad *pad, unsigned int index, char value)
{
    for (unsigned int attempt = 0; attempt < 2000; attempt++)
    {
        pthread_mutex_lock(&pad->lock);
        if (pad->fifo_count > index)
        {
            unsigned int position = (pad->fifo_head + index) % ARRAY_SIZE(pad->fifo);
            assert(pad->fifo[position][0] == value && pad->fifo[position][1] == value);
            pthread_mutex_unlock(&pad->lock);
            return;
        }
        pthread_mutex_unlock(&pad->lock);
        wait_for_thread();
    }
    assert(!"WineBus did not receive the expected datagram");
}

static void expect_disconnected(int fd)
{
    for (unsigned int attempt = 0; attempt < 2000; attempt++)
    {
        if (send_sample(fd, 99) < 0 && (errno == ECONNRESET || errno == ECONNREFUSED ||
                                       errno == ENOTCONN || errno == EPIPE))
            return;
        wait_for_thread();
    }
    assert(!"WineBus did not close the retired receiver");
}

static void rapid_reconnect_keeps_other_pad(void)
{
    struct bt_pad *old = bt_pad_create(CFSTR("primary controller"), dualsense, 1);
    struct bt_pad *other = bt_pad_create(CFSTR("other controller"), dualsense, 2);
    struct bt_pad *replacement;
    int old_client, other_client, fresh_client;

    assert(old && other && bt_pad_start(old) && bt_pad_start(other));
    assert(!bt_pad_create(CFSTR("duplicate primary"), dualsense, 1));
    old_client = connect_to_pad(old);
    other_client = connect_to_pad(other);
    assert(send_sample(old_client, 10) == 6);
    assert(send_sample(other_client, 20) == 6);
    expect_sample(old, 0, 10);
    expect_sample(other, 0, 20);

    bt_pad_detach(old);
    replacement = bt_pad_create(CFSTR("reconnected primary"), dualsense, 1);
    assert(replacement && bt_pad_start(replacement));
    assert(!strcmp(old->path, replacement->path));
    expect_disconnected(old_client);
    close(old_client);

    /* Delayed PnP cleanup of the old instance leaves the new path published. */
    bt_pad_destroy(old);
    fresh_client = connect_to_pad(replacement);
    assert(send_sample(fresh_client, 11) == 6);
    assert(send_sample(other_client, 21) == 6);
    expect_sample(replacement, 0, 11);
    expect_sample(other, 1, 21);
    close(fresh_client);
    close(other_client);
    bt_pad_destroy(replacement);
    bt_pad_destroy(other);
}

static void detach_before_start(void)
{
    struct bt_pad *old = bt_pad_create(CFSTR("unused controller"), dualsense, 3);
    struct bt_pad *replacement;
    unsigned int previous_calibrations = calibration_calls;
    int client;

    assert(old);
    client = connect_to_pad(old);
    bt_pad_detach(old);
    expect_disconnected(client);
    close(client);
    assert(!bt_pad_start(old));
    assert(calibration_calls == previous_calibrations);
    replacement = bt_pad_create(CFSTR("reconnected unused controller"), dualsense, 3);
    assert(replacement);
    bt_pad_destroy(old);
    close(connect_to_pad(replacement));
    bt_pad_destroy(replacement);
}

static void *start_during_calibration(void *arg)
{
    assert(!bt_pad_start(arg));
    return NULL;
}

static void detach_during_start(void)
{
    struct bt_pad *old = bt_pad_create(CFSTR("calibrating controller"), dualsense, 4);
    struct bt_pad *replacement;
    pthread_t start;

    assert(old);
    pthread_mutex_lock(&calibration_lock);
    delay_calibration = TRUE;
    assert(!pthread_create(&start, NULL, start_during_calibration, old));
    while (!calibration_entered) pthread_cond_wait(&calibration_gate, &calibration_lock);
    pthread_mutex_unlock(&calibration_lock);

    bt_pad_detach(old);
    replacement = bt_pad_create(CFSTR("reconnected calibrating controller"), dualsense, 4);
    assert(replacement);

    pthread_mutex_lock(&calibration_lock);
    delay_calibration = FALSE;
    pthread_cond_broadcast(&calibration_gate);
    pthread_mutex_unlock(&calibration_lock);
    assert(!pthread_join(start, NULL));
    bt_pad_destroy(old);
    close(connect_to_pad(replacement));
    bt_pad_destroy(replacement);
}

static void ordinary_stop_keeps_socket(void)
{
    struct bt_pad *pad = bt_pad_create(CFSTR("still connected controller"), dualsense, 5);
    int client;

    assert(pad && bt_pad_start(pad));
    client = connect_to_pad(pad);
    assert(send_sample(client, 30) == 6);
    expect_sample(pad, 0, 30);
    bt_pad_stop(pad);
    assert(bt_pad_start(pad));
    assert(send_sample(client, 31) == 6);
    expect_sample(pad, 1, 31);
    close(client);
    bt_pad_destroy(pad);
}

static void expect_pcm_data(unsigned int slot)
{
    for (unsigned int attempt = 0; attempt < 2000; attempt++)
    {
        pthread_mutex_lock(&reports_lock);
        BOOL received = reports[slot].data != 0;
        pthread_mutex_unlock(&reports_lock);
        if (received) return;
        wait_for_thread();
    }
    assert(!"WineBus did not establish PCM on this connection");
}

static void replacement_negotiates_its_own_format(void)
{
    struct bt_pad *original, *replacement;
    int client;

    exercise_pcm = TRUE;
    original = bt_pad_create(CFSTR("first PCM controller"), dualsense, 6);
    assert(original && bt_pad_start(original));
    client = connect_to_pad(original);
    assert(send_sample(client, 51) == 6);
    expect_pcm_data(0);
    close(client);
    bt_pad_detach(original);

    replacement = bt_pad_create(CFSTR("reconnected PCM controller"), dualsense, 6);
    assert(replacement && bt_pad_start(replacement));
    assert(!strcmp(original->path, replacement->path));
    client = connect_to_pad(replacement);
    assert(send_sample(client, 52) == 6);
    expect_pcm_data(1);
    close(client);
    bt_pad_destroy(original);
    bt_pad_destroy(replacement);
}

int main(void)
{
    rapid_reconnect_keeps_other_pad();
    puts("DualSense reconnect: replacement and independent second pad passed");
    detach_before_start();
    puts("DualSense reconnect: detach before receiver starts passed");
    detach_during_start();
    puts("DualSense reconnect: detach during calibration passed");
    ordinary_stop_keeps_socket();
    puts("DualSense reconnect: normal stop and restart passed");
    replacement_negotiates_its_own_format();
    puts("DualSense reconnect: fresh PCM format and transient failure after reattach passed");
    return 0;
}
"""


def extract_winebus(source):
    structure = source.index("\nstruct bt_pad\n{")
    helpers = source.index("\nstatic BOOL bt_clear_stale_socket(")
    end_helpers = source.index("\nstatic inline struct iohid_device *impl_from_unix_device(", helpers)
    driver = source[structure:helpers].replace("static void *bt_writer(", "static void *fixture_pcm_writer(")
    return driver + WRITER + source[helpers:end_helpers]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source-root", required=True, type=Path, help="Patched Wine source directory")
    args = parser.parse_args()
    source = (args.source_root / "dlls/winebus.sys/bus_iohid.c").read_text()
    # Keep the Unix-domain socket path under Darwin's sun_path limit.
    with tempfile.TemporaryDirectory(prefix="miplay-ds-reconnect-", dir="/private/tmp") as directory:
        fixture = Path(directory) / "reconnect.c"
        executable = fixture.with_suffix("")
        fixture.write_text(PREFIX + extract_winebus(source) + HARNESS)
        subprocess.run(
            ["clang", "-std=c11", "-D_DARWIN_C_SOURCE", "-Wall", "-Wextra", "-Werror",
             "-Wno-sign-compare", "-Wno-unused-function", "-fsanitize=address,undefined", "-g", str(fixture),
             "-framework", "CoreFoundation", "-o", str(executable)],
            check=True,
        )
        subprocess.run([executable], check=True, timeout=15,
                       env={**os.environ, "MIPLAY_DUALSENSE_DIR": directory})


if __name__ == "__main__":
    main()
