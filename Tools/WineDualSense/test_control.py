#!/usr/bin/env python3
"""Exercise the patched WineBus control writer with a virtual clock and fake HID writes."""

import argparse
from pathlib import Path
import subprocess
import tempfile


PREFIX = r"""
#include <assert.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

typedef uint8_t BYTE;
typedef uint32_t UINT, UINT32;
typedef uint64_t UInt64;
typedef int BOOL, semaphore_t;
typedef int32_t IOReturn;
typedef struct bt_pad *IOHIDDeviceRef;
typedef struct { uint32_t numer, denom; } mach_timebase_info_data_t;
typedef unsigned int clock_res_t;
typedef struct { unsigned int tv_sec, tv_nsec; } mach_timespec_t;
typedef struct { uint32_t period, computation, constraint; BOOL preemptible; } thread_time_constraint_policy_data_t;
typedef void *thread_policy_t;

#define TRUE 1
#define FALSE 0
#define ARRAY_SIZE(array) (sizeof(array) / sizeof(*(array)))
#define min(a, b) ((a) < (b) ? (a) : (b))
#define kIOHIDReportTypeOutput 1
#define kIOReturnSuccess ((IOReturn)0)
#define kIOReturnError ((IOReturn)0xe00002bc)
#define thread_policy_set(thread, flavor, policy, count) ((void)(policy))
#define semaphore_signal(wake) ((void)(wake))

static UInt64 clock_now = 10000000000ull;
static UInt64 mach_absolute_time(void) { return clock_now; }
static void mach_timebase_info(mach_timebase_info_data_t *info) { info->numer = info->denom = 1; }
static void mach_wait_until(UInt64 deadline);
static IOReturn IOHIDDeviceSetReport(IOHIDDeviceRef device, unsigned int type, int report_id,
                                    const BYTE *report, long size);

static void semaphore_timedwait(semaphore_t wake, mach_timespec_t timeout)
{
    (void)wake;
    mach_wait_until(clock_now + (UInt64)timeout.tv_sec * 1000000000ull + timeout.tv_nsec);
}
"""


HARNESS = r"""
#define MILLISECOND 1000000ull

static struct bt_pad *active_pad;
static UInt64 stop_at;
static unsigned int write_count, failures_left;
static BOOL queue_stop_on_first_write, feed_pcm;
static struct { UInt64 time; BYTE bytes[78]; } writes[16];
static unsigned int pcm_count, format_failures_left;
static struct { UInt64 time; BYTE id, index, sample; } pcm[48];

static void mach_wait_until(UInt64 deadline)
{
    if (deadline > clock_now) clock_now = deadline;
    if (feed_pcm)
    {
        active_pad->input_at = active_pad->audio_at = active_pad->nonzero_at = clock_now;
        active_pad->fifo_head = 0;
        active_pad->fifo_count = 64;
        memset(active_pad->fifo, 0x11 + pcm_count, sizeof(active_pad->fifo));
    }
    if (clock_now >= stop_at) active_pad->quit = TRUE;
}

static void send_game_report(struct bt_pad *pad, BYTE motor, BYTE lightbar, BOOL include_trigger)
{
    BYTE report[48] = {0x02};
    report[1] = include_trigger ? 0x05 : 0x01;
    report[2] = 0x04;
    report[3] = motor;
    report[4] = motor;
    if (include_trigger) report[11] = 0x02;
    report[45] = lightbar;
    bt_queue_output(pad, report);
}

static IOReturn IOHIDDeviceSetReport(IOHIDDeviceRef device, unsigned int type, int report_id,
                                    const BYTE *report, long size)
{
    assert(device == active_pad && type == kIOHIDReportTypeOutput && report_id == report[0]);
    if (report_id == 0x33 || report_id == 0x32)
    {
        unsigned int slot = pcm_count++;
        assert(slot < ARRAY_SIZE(pcm));
        assert(size == (report_id == 0x33 ? 206 : 142));
        pcm[slot].time = clock_now;
        pcm[slot].id = report_id;
        pcm[slot].index = report[report_id == 0x33 ? 10 : 6];
        pcm[slot].sample = report[report_id == 0x33 ? 13 : 9];
        if (report_id == 0x33 && format_failures_left)
        {
            format_failures_left--;
            return kIOReturnError;
        }
        return kIOReturnSuccess;
    }
    assert(report_id == 0x31);
    assert(size == sizeof(writes[0].bytes) && write_count < ARRAY_SIZE(writes));
    writes[write_count].time = clock_now;
    memcpy(writes[write_count].bytes, report, size);
    write_count++;

    /* The game producer can queue a new output while the native write is in flight. */
    if (queue_stop_on_first_write && write_count == 1) send_game_report(device, 0, 0xab, FALSE);
    if (!failures_left) return kIOReturnSuccess;
    failures_left--;
    return kIOReturnError;
}

static void assert_control(unsigned int write, BYTE motor, BYTE lightbar)
{
    const BYTE *report = writes[write].bytes;
    assert(write < write_count);
    assert(report[0] == 0x31 && (report[3] & 0x03) == 0x03);
    assert(report[5] == motor && report[6] == motor);
    assert((report[4] & 0x04) != 0 && report[47] == lightbar);
}

static void assert_pacing(void)
{
    for (unsigned int i = 1; i < write_count; i++)
    {
        assert(writes[i].time - writes[i - 1].time >= 16 * MILLISECOND);
        assert(writes[i].bytes[1] != writes[i - 1].bytes[1]);
    }
}

static void run_pcm(struct bt_pad *pad, const char *name)
{
    const BOOL persistent = !strcmp(name, "pcm-format-backoff");
    const BOOL silent = !strcmp(name, "pcm-format-silence");
    unsigned int failures = persistent ? 4 : silent ? 99 : !strcmp(name, "pcm-format-retry");
    unsigned int i;

    assert(persistent || silent || failures || !strcmp(name, "pcm-format-success"));
    format_failures_left = failures;
    feed_pcm = persistent;
    stop_at = clock_now + (persistent ? 380 : 240) * MILLISECOND;
    pad->audio_at = pad->nonzero_at = clock_now;
    pad->fifo_count = 1;
    memset(pad->fifo[0], 0x11, sizeof(pad->fifo[0]));
    bt_writer(pad);

    if (silent) assert(pcm_count == 3);
    else assert(pcm_count > failures + 1);
    for (i = 0; i < pcm_count; i++)
    {
        assert(pcm[i].id == (i <= failures ? 0x33 : 0x32));
        assert(pcm[i].index == (i <= failures ? 0 : 2 * (i - failures)));
        if (i) assert(pcm[i].time - pcm[i-1].time >= 21 * MILLISECOND);
        if (i <= failures && i <= 2) assert(pcm[i].sample == 0x11);
        if (persistent && i >= 3 && i <= failures)
        {
            assert(pcm[i].time - pcm[i-1].time >= 100 * MILLISECOND);
            assert(pcm[i].sample == 0x11 + i);
        }
    }
}

int main(int argc, char **argv)
{
    struct bt_pad pad = {.lock = PTHREAD_MUTEX_INITIALIZER, .input_at = clock_now};
    const BOOL active_pcm = argc == 2 && !strcmp(argv[1], "active-pcm");
    assert(argc == 2);
    active_pad = &pad;
    pad.device = &pad;
    if (!strncmp(argv[1], "pcm-format-", 11))
    {
        run_pcm(&pad, argv[1]);
        pthread_mutex_destroy(&pad.lock);
        return 0;
    }
    stop_at = clock_now + (active_pcm ? 10 : 200) * MILLISECOND;

    if (!strcmp(argv[1], "retry")) failures_left = 1;
    else if (!strcmp(argv[1], "new-stop"))
    {
        failures_left = 1;
        queue_stop_on_first_write = TRUE;
    }
    else if (!strcmp(argv[1], "retry-limit")) failures_left = 16;
    else if (active_pcm)
    {
        pad.audio_at = pad.nonzero_at = clock_now;
        pad.fifo_count = 1;
    }
    else assert(!strcmp(argv[1], "success"));

    send_game_report(&pad, 0x32, 0xcd, TRUE);
    bt_writer(&pad);

    if (active_pcm)
    {
        assert(write_count >= 1);
        assert((writes[0].bytes[3] & 0x03) == 0);
        assert(writes[0].bytes[5] == 0 && writes[0].bytes[6] == 0);
        assert((writes[0].bytes[3] & 0x04) != 0 && writes[0].bytes[13] == 0x02);
        assert((writes[0].bytes[4] & 0x04) != 0 && writes[0].bytes[47] == 0xcd);
    }
    else
    {
        assert_control(0, 0x32, 0xcd);
        if (!strcmp(argv[1], "success")) assert(write_count == 1);
        else if (!strcmp(argv[1], "retry"))
        {
            assert(write_count == 2);
            assert_control(1, 0x32, 0xcd);
        }
        else if (!strcmp(argv[1], "new-stop"))
        {
            assert(write_count == 2);
            assert_control(1, 0, 0xab);
            assert((writes[1].bytes[3] & 0x04) != 0 && writes[1].bytes[13] == 0x02);
        }
        else
        {
            assert(write_count == 3);
            assert_control(1, 0x32, 0xcd);
            assert_control(2, 0x32, 0xcd);
        }
        assert_pacing();
    }
    assert(!pad.dirty);
    pthread_mutex_destroy(&pad.lock);
    return 0;
}
"""


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source-root", required=True, type=Path, help="Patched Wine source directory")
    args = parser.parse_args()
    source = (args.source_root / "dlls/winebus.sys/bus_iohid.c").read_text()
    start = source.index("\nstruct bt_pad\n{")
    end = source.index("\nstatic BOOL bt_clear_stale_socket(", start)
    with tempfile.TemporaryDirectory(prefix="miplay-dualsense-control-") as directory:
        fixture = Path(directory) / "control.c"
        executable = fixture.with_suffix("")
        fixture.write_text(PREFIX + source[start:end] + HARNESS)
        subprocess.run(
            ["clang", "-std=c11", "-Wall", "-Wextra", "-Werror", "-Wno-unused-function",
             "-g", "-fsanitize=address,undefined", str(fixture), "-o", str(executable)],
            check=True,
        )
        for case in ("success", "retry", "new-stop", "retry-limit", "active-pcm", "pcm-format-success",
                     "pcm-format-retry", "pcm-format-backoff", "pcm-format-silence"):
            subprocess.run([executable, case], check=True, timeout=10)
            print(f"DualSense control: {case} passed", flush=True)


if __name__ == "__main__":
    main()
