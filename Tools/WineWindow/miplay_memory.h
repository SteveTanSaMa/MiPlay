/* Optional, process-local diagnostics. MRC Objective-C; no Wine dependencies.
 * phys_footprint is TASK_VM_INFO, not a claim of equivalence to HUD App Memory.
 * MIPLAY_MEMORY_AUTOMATIC=1 authorizes guarded automatic allocator relief;
 * otherwise only a validated relief.request authorizes an experiment. */
#ifndef MIPLAY_MEMORY_H
#define MIPLAY_MEMORY_H
#ifdef __clang__
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeclaration-after-statement"
#endif
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <objc/runtime.h>
#include <dispatch/dispatch.h>
#include <mach/mach.h>
#include <malloc/malloc.h>
#include <sys/stat.h>
#include <sys/file.h>
#include <sys/sysctl.h>
#include <fcntl.h>
#include <unistd.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdbool.h>
#include <math.h>
#include <time.h>
#include <errno.h>
#include <string.h>
#include <stdlib.h>
#include <stdio.h>
#include <limits.h>

#define MM_LOG_LIMIT (512u * 1024u)
#define MM_BUCKETS 24
#define MM_WINDOW 30
static const double mm_bounds[MM_BUCKETS] = {1,2,4,6,8,10,12,14,16.667,20,25,33.333,40,50,66.667,75,100,150,200,300,500,1000,2000,0};
typedef struct { uint64_t count, sum, maximum, invalid, dropped, nonmonotonic, over33, over50, over100, hist[MM_BUCKETS]; } mm_frames;
typedef struct { _Atomic uint64_t count, sum, maximum, invalid, dropped, nonmonotonic, over33, over50, over100, hist[MM_BUCKETS], last; } mm_atomic_frames;
typedef struct { uint64_t footprint, resident, compressed; bool valid; } mm_memory;
typedef struct {
    pid_t pid;
    int directory, lock, log;
    dispatch_queue_t queue;
    dispatch_source_t timer, pressure_source;
    id<MTLDevice> device;
    char session[37], game[24], backend[8];
    bool dx12;
    uint64_t started, process_start, last_tick, last_sample, retry_at, last_relief;
    uint64_t relief_at, relief_duration, relief_returned, relief_immediate, relief_goal;
    unsigned pressure, ring_index, ring_count;
    mm_frames previous, interval, ring[MM_WINDOW];
    uint64_t ring_time[MM_WINDOW];
    unsigned char nonces[512]; /* Bloom filter: bounded; may safely reject a new nonce. */
    NSDictionary *before;
    NSString *nonce;
    bool relief_pending, has_relieved, relief_immediate_valid;
    bool automatic_enabled, automatic_suspended, automatic_baseline_valid, relief_automatic;
    unsigned automatic_growth_samples, automatic_failures, automatic_backoff_seconds;
    uint64_t automatic_baseline, automatic_next_retry, automatic_sequence;
    const char *automatic_suspension, *automatic_reason, *relief_trigger;
    ino_t request_inode;
    struct timespec request_mtime;
    struct timespec request_ctime;
} mm_state;
static mm_state mm = {.directory = -1, .lock = -1, .log = -1};
static mm_atomic_frames mm_counters;
static _Atomic int mm_state_flag; /* 0 new, 1 starting, 2 enabled, -1 inert */
static _Atomic int mm_owner_pid;
static _Atomic uintptr_t mm_layer_token;
static _Atomic bool mm_layer_dead;
static char mm_layer_lifetime_key;
/* The layer owns this tiny marker. The monitor never retains the layer or any
 * drawables/surfaces; destruction prevents an address-reused layer being mixed. */
__attribute__((visibility("hidden")))
@interface MiPlayMemoryLayerLifetime : NSObject
@end
@implementation MiPlayMemoryLayerLifetime
- (void)dealloc { atomic_store_explicit(&mm_layer_dead, true, memory_order_release); [super dealloc]; }
@end
#ifdef MIPLAY_MEMORY_TESTING
static uint64_t mm_test_now;
static size_t (*mm_test_relief)(size_t);
static bool (*mm_test_memory)(mm_memory *);
#endif

static uint64_t mm_now(void)
{
#ifdef MIPLAY_MEMORY_TESTING
    return mm_test_now;
#else
    struct timespec time;
    clock_gettime(CLOCK_MONOTONIC, &time);
    return (uint64_t)time.tv_sec * 1000000000ull + time.tv_nsec;
#endif
}
static uint64_t mm_unix(void)
{
    struct timespec time;
    clock_gettime(CLOCK_REALTIME, &time);
    return (uint64_t)time.tv_sec * 1000000000ull + time.tv_nsec;
}
static bool mm_uuid(const char *s)
{
    if (!s || strlen(s) != 36) return false;
    for (unsigned i = 0; i < 36; ++i) {
        if (i == 8 || i == 13 || i == 18 || i == 23) { if (s[i] != '-') return false; }
        else if (!((s[i] >= '0' && s[i] <= '9') || (s[i] >= 'a' && s[i] <= 'f') || (s[i] >= 'A' && s[i] <= 'F'))) return false;
    }
    return true;
}
static bool mm_secure_stat(const struct stat *s, mode_t mode, bool directory)
{
    return s->st_uid == getuid() && (s->st_mode & 07777) == mode &&
        (directory ? S_ISDIR(s->st_mode) : (S_ISREG(s->st_mode) && s->st_nlink == 1));
}
static int mm_open_file(const char *name, int flags)
{
    int fd = openat(mm.directory, name, flags | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0600);
    struct stat s;
    if (fd < 0) return -1;
    if (fstat(fd, &s) || !mm_secure_stat(&s, 0600, false)) { close(fd); return -1; }
    return fd;
}
static bool mm_read_memory(mm_memory *value)
{
    memset(value, 0, sizeof(*value));
#ifdef MIPLAY_MEMORY_TESTING
    if (mm_test_memory) return mm_test_memory(value);
#endif
    task_vm_info_data_t info;
    memset(&info, 0, sizeof(info));
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS || count < TASK_VM_INFO_REV1_COUNT) return false;
    value->footprint = info.phys_footprint;
    value->resident = info.resident_size;
    value->compressed = info.compressed; /* Exact TASK_VM_INFO field, bytes. */
    value->valid = true;
    return true;
}
static NSDictionary *mm_memory_json(mm_memory memory)
{
    return @{ @"phys_footprint_bytes": memory.valid ? @(memory.footprint) : (id)[NSNull null],
              @"resident_bytes": memory.valid ? @(memory.resident) : (id)[NSNull null],
              @"compressed_bytes": memory.valid ? @(memory.compressed) : (id)[NSNull null] };
}
static mm_frames mm_read_frames(void)
{
    mm_frames f = {0};
#define MM_READ(field) f.field = atomic_load_explicit(&mm_counters.field, memory_order_relaxed)
    MM_READ(count); MM_READ(sum); MM_READ(maximum); MM_READ(invalid); MM_READ(dropped);
    MM_READ(nonmonotonic); MM_READ(over33); MM_READ(over50); MM_READ(over100);
    for (unsigned i = 0; i < MM_BUCKETS; ++i) f.hist[i] = atomic_load_explicit(&mm_counters.hist[i], memory_order_relaxed);
#undef MM_READ
    return f;
}
static void mm_add_frames(mm_frames *a, const mm_frames *b)
{
#define MM_ADD(field) a->field += b->field
    MM_ADD(count); MM_ADD(sum); MM_ADD(invalid); MM_ADD(dropped); MM_ADD(nonmonotonic);
    MM_ADD(over33); MM_ADD(over50); MM_ADD(over100);
    if (b->maximum > a->maximum) a->maximum = b->maximum;
    for (unsigned i = 0; i < MM_BUCKETS; ++i) a->hist[i] += b->hist[i];
#undef MM_ADD
}
static mm_frames mm_take_frames(void)
{
    mm_frames f = mm_read_frames(), result = {0};
#define MM_DELTA(field) result.field = f.field - mm.previous.field
    MM_DELTA(count); MM_DELTA(sum); MM_DELTA(invalid); MM_DELTA(dropped); MM_DELTA(nonmonotonic);
    MM_DELTA(over33); MM_DELTA(over50); MM_DELTA(over100);
    for (unsigned i = 0; i < MM_BUCKETS; ++i) result.hist[i] = f.hist[i] - mm.previous.hist[i];
    /* Resetting only max avoids a lock on the presentation callback. Snapshots
     * are approximate at the atomic boundary; the histogram is always bounded. */
    result.maximum = atomic_exchange_explicit(&mm_counters.maximum, 0, memory_order_relaxed);
    mm.previous = f;
#undef MM_DELTA
    return result;
}
static NSDictionary *mm_frames_json(mm_frames f, double seconds)
{
    id null = [NSNull null];
    double p95 = 0;
    uint64_t target = f.count - f.count / 20, cumulative = 0;
    for (unsigned i = 0; i < MM_BUCKETS; ++i) {
        cumulative += f.hist[i];
        if (cumulative >= target && target) { p95 = mm_bounds[i] ? mm_bounds[i] : f.maximum / 1e6; break; }
    }
    return @{ @"count": @(f.count), @"avg_ms": f.count ? @(f.sum / 1e6 / f.count) : null,
        @"max_ms": f.count ? @(f.maximum / 1e6) : null, @"p95_approx_ms": f.count ? @(p95) : null,
        @"fps": f.count && seconds > 0 ? @(f.count / seconds) : null,
        @"over_33ms": @(f.over33), @"over_50ms": @(f.over50), @"over_100ms": @(f.over100),
        @"invalid": @(f.invalid), @"dropped": @(f.dropped), @"nonmonotonic": @(f.nonmonotonic),
        @"window_seconds": @(seconds), @"approximate": @YES,
        @"scope": @"first_observed_metal_layer", @"generation": @1,
        @"selected_layer_alive": @((BOOL)!atomic_load_explicit(&mm_layer_dead, memory_order_acquire)) };
}
/* Only called by the presentation handler. Bounded atomic work, no allocation,
 * filesystem, dispatch, locks, memory sampling, or allocator relief. */
static void mm_presented(double time)
{
    if (atomic_load_explicit(&mm_owner_pid, memory_order_relaxed) != getpid()) return;
    if (!isfinite(time) || time <= 0 || time >= (double)UINT64_MAX / 1e9) {
        atomic_fetch_add_explicit(&mm_counters.invalid, 1, memory_order_relaxed);
        atomic_fetch_add_explicit(&mm_counters.dropped, 1, memory_order_relaxed);
        return;
    }
    uint64_t now = (uint64_t)(time * 1e9);
    uint64_t previous = atomic_load_explicit(&mm_counters.last, memory_order_relaxed);
    /* One CAS: concurrent or reordered completions are explicitly dropped. */
    if (now <= previous || !atomic_compare_exchange_strong_explicit(&mm_counters.last, &previous, now, memory_order_relaxed, memory_order_relaxed)) {
        atomic_fetch_add_explicit(&mm_counters.nonmonotonic, 1, memory_order_relaxed);
        atomic_fetch_add_explicit(&mm_counters.dropped, 1, memory_order_relaxed);
        return;
    }
    if (!previous) return;
    uint64_t delta = now - previous;
    double ms = delta / 1e6;
    unsigned bucket = 0;
    while (bucket + 1 < MM_BUCKETS && ms > mm_bounds[bucket]) ++bucket;
    atomic_fetch_add_explicit(&mm_counters.sum, delta, memory_order_relaxed);
    atomic_fetch_add_explicit(&mm_counters.hist[bucket], 1, memory_order_relaxed);
    if (ms > 33) atomic_fetch_add_explicit(&mm_counters.over33, 1, memory_order_relaxed);
    if (ms > 50) atomic_fetch_add_explicit(&mm_counters.over50, 1, memory_order_relaxed);
    if (ms > 100) atomic_fetch_add_explicit(&mm_counters.over100, 1, memory_order_relaxed);
    uint64_t max = atomic_load_explicit(&mm_counters.maximum, memory_order_relaxed);
    for (unsigned i = 0; i < 4 && max < delta; ++i)
        if (atomic_compare_exchange_weak_explicit(&mm_counters.maximum, &max, delta, memory_order_relaxed, memory_order_relaxed)) break;
    atomic_fetch_add_explicit(&mm_counters.count, 1, memory_order_relaxed);
}
static const char *mm_pressure_name(void)
{
    if (mm.pressure & DISPATCH_MEMORYPRESSURE_CRITICAL) return "critical";
    if (mm.pressure & DISPATCH_MEMORYPRESSURE_WARN) return "warning";
    if (mm.pressure & DISPATCH_MEMORYPRESSURE_NORMAL) return "normal";
    return "unknown";
}
static NSDictionary *mm_snapshot(mm_frames frames, double seconds)
{
    mm_memory memory;
    mm_read_memory(&memory);
    id null = [NSNull null], allocated = null, recommended = null;
    if (mm.device) {
        if ([mm.device respondsToSelector:@selector(currentAllocatedSize)]) allocated = @([mm.device currentAllocatedSize]);
        if ([mm.device respondsToSelector:@selector(recommendedMaxWorkingSetSize)]) recommended = @([mm.device recommendedMaxWorkingSetSize]);
    }
    return @{ @"memory": mm_memory_json(memory), @"metal": @{ @"allocated_bytes": allocated, @"recommended_working_set_bytes": recommended },
              @"pressure": [NSString stringWithUTF8String:mm_pressure_name()], @"frames": mm_frames_json(frames, seconds) };
}
static bool mm_write_all(int fd, const void *bytes, size_t count)
{
    const char *p = bytes;
    while (count) {
        ssize_t n = write(fd, p, count);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return false;
        p += n; count -= (size_t)n;
    }
    return true;
}
static void mm_log(NSString *type, NSDictionary *payload)
{
    uint64_t now = mm_now();
    if (now < mm.retry_at) return;
    NSMutableDictionary *record = [NSMutableDictionary dictionaryWithDictionary:payload ?: @{}];
    [record addEntriesFromDictionary:@{ @"version": @1, @"type": type, @"pid": @(mm.pid),
        @"session": [NSString stringWithUTF8String:mm.session], @"game_id": [NSString stringWithUTF8String:mm.game],
        @"backend": [NSString stringWithUTF8String:mm.backend], @"dx12": @(mm.dx12),
        @"process_start_unix_ns": @(mm.process_start), @"uptime_ns": @(now - mm.started), @"unix_ns": @(mm_unix()) }];
    NSData *data = [NSJSONSerialization dataWithJSONObject:record options:0 error:NULL];
    if (!data || [data length] + 1 > MM_LOG_LIMIT) return;
    if (mm.log < 0) mm.log = mm_open_file("events.jsonl", O_WRONLY | O_APPEND | O_CREAT);
    struct stat s;
    if (mm.log < 0 || fstat(mm.log, &s) || !mm_secure_stat(&s, 0600, false) || s.st_size < 0 || (uint64_t)s.st_size > MM_LOG_LIMIT) goto failure;
    if ((uint64_t)s.st_size + [data length] + 1 > MM_LOG_LIMIT) {
        close(mm.log); mm.log = -1;
        if (renameat(mm.directory, "events.jsonl", mm.directory, "events.1.jsonl")) goto failure;
        mm.log = mm_open_file("events.jsonl", O_WRONLY | O_APPEND | O_CREAT | O_EXCL);
        if (mm.log < 0) goto failure;
    }
    if (!mm_write_all(mm.log, [data bytes], [data length]) || !mm_write_all(mm.log, "\n", 1)) goto failure;
    return;
failure:
    if (mm.log >= 0) { close(mm.log); mm.log = -1; }
    mm.retry_at = now + 30ull * 1000000000ull;
}
static mm_frames mm_window(uint64_t after)
{
    mm_frames result = {0};
    for (unsigned i = 0; i < mm.ring_count; ++i)
        if (mm.ring_time[i] > after) mm_add_frames(&result, &mm.ring[i]);
    return result;
}
static bool mm_recent_frame(uint64_t now)
{
    /* Keep recency in the worker's clock domain, independent of CA timestamps. */
    mm_frames recent = mm_window(now >= 2ull * 1000000000ull ? now - 2ull * 1000000000ull : 0);
    return recent.count > 0;
}
static NSDictionary *mm_automatic_json(void)
{
    uint64_t retry = mm.automatic_next_retry;
    if (mm.has_relieved && mm.last_relief + 300ull * 1000000000ull > retry) retry = mm.last_relief + 300ull * 1000000000ull;
    return @{ @"enabled": @((BOOL)mm.automatic_enabled), @"suspended": @((BOOL)mm.automatic_suspended),
        @"suspension_reason": mm.automatic_suspension ? [NSString stringWithUTF8String:mm.automatic_suspension] : (id)[NSNull null],
        @"reason": [NSString stringWithUTF8String:mm.automatic_reason ?: (mm.automatic_enabled ? "warmup" : "disabled")],
        @"baseline_phys_footprint_bytes": mm.automatic_baseline_valid ? @(mm.automatic_baseline) : (id)[NSNull null],
        @"growth_samples": @(mm.automatic_growth_samples), @"backoff_seconds": @(mm.automatic_backoff_seconds),
        @"next_retry_uptime_ns": retry > mm.started ? @(retry - mm.started) : (id)[NSNull null] };
}
static void mm_suspend_automatic(const char *reason)
{
    if (!mm.automatic_suspended) { mm.automatic_suspended = true; mm.automatic_suspension = reason; }
    mm.automatic_reason = "suspended";
}
/* Every caller uses the same flight/cooldown and frame-lifetime protection.
 * Only this serial worker function may ask malloc to return idle allocator pages;
 * it does not evict Metal/game resources or clear any system-wide cache. */
static bool mm_begin_relief(uint64_t now, uint64_t goal, NSString *nonce, bool automatic,
                            const char *trigger, mm_frames before_frames)
{
    if (mm.relief_pending || (mm.has_relieved && now - mm.last_relief < 300ull * 1000000000ull) ||
        atomic_load_explicit(&mm_layer_dead, memory_order_acquire) || now - mm.started < 30ull * 1000000000ull || !before_frames.count) return false;
    mm.before = [mm_snapshot(before_frames, 30) retain];
    mm.nonce = [nonce copy]; mm.relief_goal = goal; mm.relief_automatic = automatic; mm.relief_trigger = trigger;
    mm.relief_pending = true; mm.has_relieved = true; mm.last_relief = now;
    mm.automatic_growth_samples = 0;
    mm_log(@"relief_started", @{ @"nonce": mm.nonce, @"goal_bytes": @(goal), @"before": mm.before, @"window_seconds": @30,
        @"source": automatic ? @"automatic" : @"manual", @"trigger": [NSString stringWithUTF8String:trigger] });
    uint64_t begin = mm_now();
#ifdef MIPLAY_MEMORY_TESTING
    mm.relief_returned = mm_test_relief ? mm_test_relief((size_t)goal) : 0;
#else
    mm.relief_returned = malloc_zone_pressure_relief(NULL, (size_t)goal);
#endif
    mm.relief_duration = mm_now() - begin;
    if (mm.relief_duration > 8ull * 1000000ull) {
        mm_suspend_automatic("allocator_duration");
        mm_log(@"auto_policy", @{ @"auto_policy": mm_automatic_json() });
    }
    mm_memory immediate; mm_read_memory(&immediate);
    mm.relief_immediate_valid = immediate.valid; mm.relief_immediate = immediate.footprint;
    mm.relief_at = mm_now();
    return true;
}
static void mm_automatic_decide(uint64_t now, NSDictionary *sample)
{
    if (!mm.automatic_enabled) { mm.automatic_reason = "disabled"; return; }
    if (mm.automatic_suspended) { mm.automatic_reason = "suspended"; return; }
    if (now - mm.started < 60ull * 1000000000ull) { mm.automatic_reason = "warmup"; return; }
    mm_frames history = mm_window(now - 30ull * 1000000000ull);
    if (atomic_load_explicit(&mm_layer_dead, memory_order_acquire) || history.count < 30 || !mm_recent_frame(now)) {
        mm.automatic_growth_samples = 0; mm.automatic_reason = "insufficient_frame_history"; return;
    }
    id footprint = sample[@"memory"][@"phys_footprint_bytes"];
    if (![footprint isKindOfClass:[NSNumber class]]) { mm.automatic_growth_samples = 0; mm.automatic_reason = "no_memory"; return; }
    uint64_t bytes = [footprint unsignedLongLongValue];
    if (!mm.automatic_baseline_valid) { mm.automatic_baseline = bytes; mm.automatic_baseline_valid = true; }
    if (bytes >= mm.automatic_baseline && bytes - mm.automatic_baseline >= 1024ull * 1024ull * 1024ull) {
        if (mm.automatic_growth_samples < 3) ++mm.automatic_growth_samples;
    } else mm.automatic_growth_samples = 0;
    if (mm.relief_pending) { mm.automatic_reason = "inflight"; return; }
    if (mm.has_relieved && now - mm.last_relief < 300ull * 1000000000ull) { mm.automatic_reason = "cooldown"; return; }
    if (now < mm.automatic_next_retry) { mm.automatic_reason = "backoff"; return; }
    const char *trigger = NULL;
    if (mm.pressure & (DISPATCH_MEMORYPRESSURE_WARN | DISPATCH_MEMORYPRESSURE_CRITICAL)) trigger = "memory_pressure";
    else if (mm.automatic_growth_samples >= 3) trigger = "sustained_growth";
    if (!trigger) { mm.automatic_reason = "no_trigger"; return; }
    mm.automatic_reason = trigger;
    NSString *nonce = [NSString stringWithFormat:@"auto-%llu", (unsigned long long)++mm.automatic_sequence];
    mm_begin_relief(now, 64ull * 1024ull * 1024ull, nonce, true, trigger, history);
}
static bool mm_nonce_seen(const char *nonce)
{
    uint64_t hash = 1469598103934665603ull;
    for (unsigned i = 0; i < 36; ++i) {
        unsigned char c = nonce[i];
        if (c >= 'A' && c <= 'F') c += 'a' - 'A';
        hash = (hash ^ c) * 1099511628211ull;
    }
    unsigned a = (unsigned)(hash & 4095), b = (unsigned)((hash >> 32) & 4095);
    bool seen = (mm.nonces[a / 8] & (1u << (a % 8))) && (mm.nonces[b / 8] & (1u << (b % 8)));
    mm.nonces[a / 8] |= 1u << (a % 8); mm.nonces[b / 8] |= 1u << (b % 8);
    return seen;
}
static void mm_reject(NSString *reason) { mm_log(@"request_rejected", @{ @"reason": reason }); }
static void mm_request(uint64_t now)
{
    if (mm.relief_pending) return;
    struct stat path_stat, s;
    if (fstatat(mm.directory, "relief.request", &path_stat, AT_SYMLINK_NOFOLLOW)) return;
    if (path_stat.st_ino == mm.request_inode && path_stat.st_mtimespec.tv_sec == mm.request_mtime.tv_sec && path_stat.st_mtimespec.tv_nsec == mm.request_mtime.tv_nsec &&
        path_stat.st_ctimespec.tv_sec == mm.request_ctime.tv_sec && path_stat.st_ctimespec.tv_nsec == mm.request_ctime.tv_nsec) return;
    mm.request_inode = path_stat.st_ino; mm.request_mtime = path_stat.st_mtimespec; mm.request_ctime = path_stat.st_ctimespec;
    if (!mm_secure_stat(&path_stat, 0600, false) || path_stat.st_size <= 0 || path_stat.st_size > 256) { mm_reject(@"unsafe_request"); return; }
    int fd = mm_open_file("relief.request", O_RDONLY);
    if (fd < 0) { mm_reject(@"unsafe_request"); return; }
    char request[257];
    ssize_t n = read(fd, request, sizeof(request));
    bool valid = !fstat(fd, &s) && mm_secure_stat(&s, 0600, false) && s.st_ino == path_stat.st_ino && s.st_dev == path_stat.st_dev && n == s.st_size && n > 0 && n <= 256;
    close(fd);
    if (!valid) { mm_reject(@"changed_request"); return; }
    request[n] = 0;
    if (memchr(request, 0, (size_t)n)) { mm_reject(@"invalid_request"); return; }
    if (request[n - 1] == '\n') request[--n] = 0;
    if (n < 78 || strncmp(request, "v1:", 3) || request[39] != ':' || request[76] != ':') { mm_reject(@"invalid_request"); return; }
    request[39] = 0; request[76] = 0;
    const char *session = request + 3, *nonce = request + 40, *goal_text = request + 77;
    if (!mm_uuid(session) || strcasecmp(session, mm.session) || !mm_uuid(nonce) || !*goal_text) { mm_reject(@"invalid_session_or_nonce"); return; }
    uint64_t goal = 0;
    for (const char *p = goal_text; *p; ++p) {
        if (*p < '0' || *p > '9' || goal > 64u * 1024u * 1024u) { mm_reject(@"invalid_goal"); return; }
        goal = goal * 10 + (*p - '0');
    }
    if (!goal || goal > 64u * 1024u * 1024u) { mm_reject(@"invalid_goal"); return; }
    /* Claim without overwriting any existing processing file. linkat is atomic,
     * never follows a symlink, and links the verified inode. Unlink only after
     * comparing identities; the private directory is writable only by this uid. */
    if (linkat(mm.directory, "relief.request", mm.directory, "relief.processing", 0)) { mm_reject(@"processing_exists"); return; }
    struct stat claimed, current;
    if (fstatat(mm.directory, "relief.processing", &claimed, AT_SYMLINK_NOFOLLOW) || claimed.st_ino != s.st_ino || claimed.st_dev != s.st_dev ||
        fstatat(mm.directory, "relief.request", &current, AT_SYMLINK_NOFOLLOW) || current.st_ino != s.st_ino || current.st_dev != s.st_dev) {
        unlinkat(mm.directory, "relief.processing", 0); mm_reject(@"changed_request"); return;
    }
    unlinkat(mm.directory, "relief.request", 0);
    NSString *rejection = nil;
    mm_frames before_frames = mm_window(now >= 30ull * 1000000000ull ? now - 30ull * 1000000000ull : 0);
    if (mm_nonce_seen(nonce)) rejection = @"replayed_nonce";
    else if (mm.has_relieved && now - mm.last_relief < 300ull * 1000000000ull) rejection = @"cooldown";
    else if (atomic_load_explicit(&mm_layer_dead, memory_order_acquire) || now - mm.started < 30ull * 1000000000ull || !before_frames.count) rejection = @"insufficient_frame_history";
    if (rejection) { mm_reject(rejection); unlinkat(mm.directory, "relief.processing", 0); return; }
    if (!mm_begin_relief(now, goal, [NSString stringWithUTF8String:nonce], false, "explicit_request", before_frames)) {
        mm_reject(@"protected_by_policy"); unlinkat(mm.directory, "relief.processing", 0);
    }
}
static void mm_finish_relief(uint64_t now)
{
    if (!mm.relief_pending || now - mm.relief_at < 30ull * 1000000000ull) return;
    mm_frames frames = mm_window(mm.relief_at);
    NSDictionary *after = mm_snapshot(frames, 30);
    NSNumber *before_memory = mm.before[@"memory"][@"phys_footprint_bytes"], *after_memory = after[@"memory"][@"phys_footprint_bytes"];
    id before95 = mm.before[@"frames"][@"p95_approx_ms"], after95 = after[@"frames"][@"p95_approx_ms"];
    NSString *outcome = @"inconclusive";
    if (!atomic_load_explicit(&mm_layer_dead, memory_order_acquire) && frames.count && [before_memory isKindOfClass:[NSNumber class]] && [after_memory isKindOfClass:[NSNumber class]] &&
        [before95 isKindOfClass:[NSNumber class]] && [after95 isKindOfClass:[NSNumber class]]) {
        double limit = fmax([before95 doubleValue] * 1.2, [before95 doubleValue] + 2);
        NSDictionary *before_frames = mm.before[@"frames"], *after_frames = after[@"frames"];
        double before_count = [before_frames[@"count"] doubleValue], after_count = frames.count;
        double before_max = [before_frames[@"max_ms"] doubleValue], after_max = [after_frames[@"max_ms"] doubleValue];
        double before50 = [before_frames[@"over_50ms"] doubleValue] / fmax(1, before_count);
        double after50 = [after_frames[@"over_50ms"] doubleValue] / fmax(1, after_count);
        double before100 = [before_frames[@"over_100ms"] doubleValue], after100 = [after_frames[@"over_100ms"] doubleValue];
        bool regression = [after95 doubleValue] > limit ||
            (after100 > 0 && before100 == 0) ||
            after_max > fmax(before_max * 1.5, before_max + 10) ||
            after50 > before50 + 0.01 || after100 / fmax(1, after_count) > before100 / fmax(1, before_count) + 0.001;
        if (regression) outcome = @"frame_regression";
        else if (before_count < 30 || after_count < 30 || now - mm.relief_at > 32ull * 1000000000ull) outcome = @"inconclusive";
        else if ([before_memory unsignedLongLongValue] > [after_memory unsignedLongLongValue] &&
            [before_memory unsignedLongLongValue] - [after_memory unsignedLongLongValue] >= 1024u * 1024u) outcome = @"observed_improvement";
        else outcome = @"no_benefit";
    }
    mm_log(@"relief_result", @{ @"nonce": mm.nonce, @"goal_bytes": @(mm.relief_goal), @"relief_returned_bytes": @(mm.relief_returned),
        @"duration_ms": @(mm.relief_duration / 1e6), @"footprint_immediate_after_bytes": mm.relief_immediate_valid ? @(mm.relief_immediate) : (id)[NSNull null],
        @"before": mm.before, @"after": after, @"window_seconds": @30, @"outcome": outcome,
        @"source": mm.relief_automatic ? @"automatic" : @"manual", @"trigger": [NSString stringWithUTF8String:mm.relief_trigger] });
    if ([after_memory isKindOfClass:[NSNumber class]]) { mm.automatic_baseline = [after_memory unsignedLongLongValue]; mm.automatic_baseline_valid = true; }
    else mm.automatic_baseline_valid = false;
    mm.automatic_growth_samples = 0;
    if ([outcome isEqualToString:@"frame_regression"]) mm_suspend_automatic("frame_regression");
    if ([outcome isEqualToString:@"observed_improvement"]) { mm.automatic_failures = 0; mm.automatic_backoff_seconds = 300; }
    else {
        if (mm.automatic_failures < 4) ++mm.automatic_failures;
        static const unsigned delays[] = {600, 1200, 2400, 3600};
        mm.automatic_backoff_seconds = delays[mm.automatic_failures - 1];
    }
    mm.automatic_next_retry = now + (uint64_t)mm.automatic_backoff_seconds * 1000000000ull;
    mm.automatic_reason = !mm.automatic_enabled ? "disabled" : mm.automatic_suspended ? "suspended" : "backoff";
    mm_log(@"auto_policy", @{ @"auto_policy": mm_automatic_json() });
    [mm.before release]; mm.before = nil; [mm.nonce release]; mm.nonce = nil;
    mm.relief_pending = false;
    if (!mm.relief_automatic) unlinkat(mm.directory, "relief.processing", 0);
}
static void mm_tick(void)
{
    if (mm.pid != getpid() || atomic_load_explicit(&mm_state_flag, memory_order_relaxed) != 2) return;
    @autoreleasepool {
        uint64_t now = mm_now();
        mm_frames frames = mm_take_frames();
        mm_add_frames(&mm.interval, &frames);
        mm.ring[mm.ring_index] = frames; mm.ring_time[mm.ring_index] = now;
        mm.ring_index = (mm.ring_index + 1) % MM_WINDOW;
        if (mm.ring_count < MM_WINDOW) ++mm.ring_count;
        mm.last_tick = now;
        mm_finish_relief(now);
        mm_request(now); /* An explicit request wins the shared slot at this tick. */
        if (!mm.last_sample || now - mm.last_sample >= 10ull * 1000000000ull) {
            NSMutableDictionary *sample = [NSMutableDictionary dictionaryWithDictionary:mm_snapshot(mm.interval, mm.last_sample ? (now - mm.last_sample) / 1e9 : 0)];
            mm_automatic_decide(now, sample);
            sample[@"auto_policy"] = mm_automatic_json();
            mm_log(@"sample", sample);
            memset(&mm.interval, 0, sizeof(mm.interval)); mm.last_sample = now;
        }
    }
}
static bool mm_initialize(id<MTLDevice> device)
{
    mm.pid = getpid();
    const char *directory = getenv("MIPLAY_MEMORY_DIRECTORY"), *session = getenv("MIPLAY_MEMORY_SESSION");
    const char *game = getenv("MIPLAY_MEMORY_GAME_ID"), *backend = getenv("MIPLAY_MEMORY_BACKEND"), *dx12 = getenv("MIPLAY_MEMORY_DX12");
    if (!directory || directory[0] != '/' || directory[strlen(directory) - 1] == '/' || !mm_uuid(session) || !game ||
        (strcmp(game, "GenshinImpact") && strcmp(game, "HonkaiStarRail") && strcmp(game, "ZenlessZoneZero")) ||
        !backend || (strcmp(backend, "dxmt") && strcmp(backend, "gptk")) || !dx12 || (strcmp(dx12, "0") && strcmp(dx12, "1"))) goto disabled;
    struct stat s;
    if (lstat(directory, &s) || !mm_secure_stat(&s, 0700, true)) goto disabled;
    mm.directory = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (mm.directory < 0) goto disabled;
    struct stat opened;
    if (fstat(mm.directory, &opened) || s.st_dev != opened.st_dev || s.st_ino != opened.st_ino || !mm_secure_stat(&opened, 0700, true)) goto disabled;
    mm.lock = mm_open_file("session.lock", O_RDWR | O_CREAT);
    if (mm.lock < 0 || flock(mm.lock, LOCK_EX | LOCK_NB)) goto disabled;
    char pid[32]; int pid_length = snprintf(pid, sizeof(pid), "%d\n", mm.pid);
    if (ftruncate(mm.lock, 0) || !mm_write_all(mm.lock, pid, (size_t)pid_length)) goto disabled;
    memcpy(mm.session, session, 37); strcpy(mm.game, game); strcpy(mm.backend, backend); mm.dx12 = !strcmp(dx12, "1");
    const char *automatic = getenv("MIPLAY_MEMORY_AUTOMATIC");
    mm.automatic_enabled = automatic && !strcmp(automatic, "1");
    mm.automatic_reason = mm.automatic_enabled ? "warmup" : "disabled";
    mm.started = mm_now(); mm.last_tick = mm.started;
    struct kinfo_proc proc;
    size_t proc_size = sizeof(proc);
    int mib[] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, mm.pid };
    if (!sysctl(mib, 4, &proc, &proc_size, NULL, 0) && proc_size == sizeof(proc))
        mm.process_start = (uint64_t)proc.kp_proc.p_starttime.tv_sec * 1000000000ull + (uint64_t)proc.kp_proc.p_starttime.tv_usec * 1000ull;
    mm.device = [device retain];
    int pressure = 0; size_t pressure_size = sizeof(pressure);
    if (!sysctlbyname("kern.memorystatus_vm_pressure_level", &pressure, &pressure_size, NULL, 0)) mm.pressure = (unsigned)pressure;
    NSDictionary *status = @{ @"version": @1, @"pid": @(mm.pid), @"session": [NSString stringWithUTF8String:mm.session], @"process_start_unix_ns": @(mm.process_start), @"active": @YES,
        @"page_size": @(getpagesize()), @"automatic_relief": @((BOOL)mm.automatic_enabled) };
    NSData *data = [NSJSONSerialization dataWithJSONObject:status options:0 error:NULL];
    int status_fd = mm_open_file("status.json", O_WRONLY | O_CREAT | O_EXCL);
    if (status_fd < 0) goto disabled;
    bool wrote_status = mm_write_all(status_fd, [data bytes], [data length]);
    close(status_fd);
    if (!wrote_status) goto disabled;
    atomic_store_explicit(&mm_state_flag, 2, memory_order_release);
    mm_log(@"start", @{ @"memory_source": @"TASK_VM_INFO.phys_footprint", @"frame_source": @"CAMetalDrawable.presentedTime",
                        @"page_size": @(getpagesize()), @"automatic_relief": @((BOOL)mm.automatic_enabled) });
    mm_tick();
    return true;
disabled:
    if (mm.lock >= 0) { close(mm.lock); mm.lock = -1; }
    if (mm.directory >= 0) { close(mm.directory); mm.directory = -1; }
    [mm.device release]; mm.device = nil;
    atomic_store_explicit(&mm_state_flag, -1, memory_order_release);
    return false;
}
static void miplay_memory_observe_drawable(id<CAMetalDrawable> drawable)
{
    if (!drawable) return;
    int owner = atomic_load_explicit(&mm_owner_pid, memory_order_relaxed);
    if (owner && owner != getpid()) return; /* Never touch inherited dispatch state after fork. */
    int state = atomic_load_explicit(&mm_state_flag, memory_order_acquire);
    if (state < 0) return;
    if (state == 0) {
        const char *directory = getenv("MIPLAY_MEMORY_DIRECTORY");
        if (!directory || directory[0] != '/') {
            atomic_store_explicit(&mm_state_flag, -1, memory_order_release);
            return;
        }
    }
    if (atomic_load_explicit(&mm_layer_dead, memory_order_acquire)) return;
    id layer = drawable.layer;
    uintptr_t token = atomic_load_explicit(&mm_layer_token, memory_order_acquire);
    if (!token && layer) {
        uintptr_t expected = 0;
        if (atomic_compare_exchange_strong_explicit(&mm_layer_token, &expected, (uintptr_t)layer, memory_order_release, memory_order_relaxed)) {
            MiPlayMemoryLayerLifetime *marker = [[MiPlayMemoryLayerLifetime alloc] init];
            objc_setAssociatedObject(layer, &mm_layer_lifetime_key, marker, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [marker release];
            token = (uintptr_t)layer;
        } else token = expected;
    }
    if (!layer || token != (uintptr_t)layer) return;
    if (state == 0) {
        int expected = 0;
        if (atomic_compare_exchange_strong_explicit(&mm_state_flag, &expected, 1, memory_order_acq_rel, memory_order_acquire)) {
            atomic_store_explicit(&mm_owner_pid, getpid(), memory_order_relaxed);
            id<MTLDevice> device = [[drawable.texture device] retain];
            if (!device) device = [drawable.layer.device retain];
            mm.queue = dispatch_queue_create("com.miplay.memory", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
            dispatch_async(mm.queue, ^{
                @autoreleasepool {
                    bool enabled = mm_initialize(device);
                    [device release];
                    if (!enabled) return;
                    mm.timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, mm.queue);
                    if (mm.timer) {
                        dispatch_source_set_timer(mm.timer, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), NSEC_PER_SEC, NSEC_PER_SEC / 10);
                        dispatch_source_set_event_handler(mm.timer, ^{ mm_tick(); });
                        dispatch_resume(mm.timer);
                    }
                    mm.pressure_source = dispatch_source_create(DISPATCH_SOURCE_TYPE_MEMORYPRESSURE, 0,
                        DISPATCH_MEMORYPRESSURE_NORMAL | DISPATCH_MEMORYPRESSURE_WARN | DISPATCH_MEMORYPRESSURE_CRITICAL, mm.queue);
                    if (mm.pressure_source) {
                        dispatch_source_set_event_handler(mm.pressure_source, ^{ @autoreleasepool { mm.pressure = (unsigned)dispatch_source_get_data(mm.pressure_source); } });
                        dispatch_resume(mm.pressure_source);
                    }
                }
            });
        }
    }
    [drawable addPresentedHandler:^(id<MTLDrawable> presented) {
        int current = atomic_load_explicit(&mm_state_flag, memory_order_relaxed);
        if ((current == 1 || current == 2) && !atomic_load_explicit(&mm_layer_dead, memory_order_acquire)) mm_presented(presented.presentedTime);
    }];
}
#ifdef __clang__
#pragma clang diagnostic pop
#endif
#endif
