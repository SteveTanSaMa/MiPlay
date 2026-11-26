/* Isolated native fixture. No Wine process, game, or synthetic OS pressure. */
#define MIPLAY_MEMORY_TESTING 1
#include "miplay_memory.h"
#include <sys/wait.h>

static unsigned relief_calls;
static uint64_t fake_footprint = 128u * 1024u * 1024u;
static uint64_t relief_memory_drop, relief_delay;
static bool memory_available = true;
static bool memory_value(mm_memory *value)
{
    if (!memory_available) return false;
    *value = (mm_memory){ .footprint = fake_footprint, .resident = fake_footprint + 4096, .compressed = 4096, .valid = true };
    return true;
}
static size_t relief_value(size_t goal)
{
    ++relief_calls;
    if (relief_memory_drop <= fake_footprint) fake_footprint -= relief_memory_drop;
    mm_test_now += relief_delay;
    return goal / 2;
}
static int fail(const char *message) { fprintf(stderr, "%s\n", message); return 1; }
#define REQUIRE(condition, message) do { if (!(condition)) return fail(message); } while (0)

@interface MemoryFixtureDevice : NSObject
@end
@implementation MemoryFixtureDevice
- (NSUInteger)currentAllocatedSize { return 123456; }
- (uint64_t)recommendedMaxWorkingSetSize { return 987654321; }
@end
@interface MemoryFixtureLayer : NSObject
{
    id _device;
}
- (id)initWithDevice:(id)device;
- (id)device;
@end
@implementation MemoryFixtureLayer
- (id)initWithDevice:(id)device { if ((self = [super init])) _device = [device retain]; return self; }
- (id)device { return _device; }
- (void)dealloc { [_device release]; [super dealloc]; }
@end
@interface MemoryFixtureTexture : NSObject
{
    id _device;
}
- (id)initWithDevice:(id)device;
- (id)device;
@end
@implementation MemoryFixtureTexture
- (id)initWithDevice:(id)device { if ((self = [super init])) _device = [device retain]; return self; }
- (id)device { return _device; }
- (void)dealloc { [_device release]; [super dealloc]; }
@end
@interface MemoryFixtureDrawable : NSObject <CAMetalDrawable>
{
    NSMutableArray *_handlers;
    id _layer, _texture;
    double _time;
}
- (id)initWithLayer:(id)layer device:(id)device;
- (void)complete:(double)time;
@end
@implementation MemoryFixtureDrawable
- (id)initWithLayer:(id)layer device:(id)device
{
    if ((self = [super init])) { _handlers = [[NSMutableArray alloc] init]; _layer = [layer retain]; _texture = [[MemoryFixtureTexture alloc] initWithDevice:device]; }
    return self;
}
- (void)dealloc { [_handlers release]; [_layer release]; [_texture release]; [super dealloc]; }
- (CAMetalLayer *)layer { return _layer; }
- (id<MTLTexture>)texture { return _texture; }
- (CFTimeInterval)presentedTime { return _time; }
- (NSUInteger)drawableID { return 1; }
- (void)addPresentedHandler:(MTLDrawablePresentedHandler)handler { [_handlers addObject:[[handler copy] autorelease]]; }
- (void)present {}
- (void)presentAtTime:(CFTimeInterval)time { (void)time; }
- (void)presentAfterMinimumDuration:(CFTimeInterval)duration { (void)duration; }
- (void)complete:(double)time { _time = time; for (MTLDrawablePresentedHandler handler in _handlers) handler(self); }
@end

static NSArray *events(void)
{
    NSMutableArray *result = [NSMutableArray array];
    for (NSString *name in @[@"events.1.jsonl", @"events.jsonl"]) {
        int fd = openat(mm.directory, [name UTF8String], O_RDONLY | O_NOFOLLOW);
        if (fd < 0) continue;
        NSMutableData *data = [NSMutableData data]; char buffer[4096]; ssize_t count;
        while ((count = read(fd, buffer, sizeof(buffer))) > 0) [data appendBytes:buffer length:(NSUInteger)count];
        close(fd);
        NSString *text = [[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] autorelease];
        for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
            if (![line length]) continue;
            id value = [NSJSONSerialization JSONObjectWithData:[line dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL];
            if (value) [result addObject:value];
        }
    }
    return result;
}
static NSDictionary *last_event(NSString *type)
{
    for (NSDictionary *event in [events() reverseObjectEnumerator]) if ([event[@"type"] isEqual:type]) return event;
    return nil;
}
static bool begin(void)
{
    mm_test_now = 1000000000ull;
    atomic_store(&mm_owner_pid, getpid());
    atomic_store(&mm_state_flag, 1);
    MemoryFixtureDevice *device = [[[MemoryFixtureDevice alloc] init] autorelease];
    return mm_initialize((id<MTLDevice>)device);
}
static double frame_time = 1;
static void second(bool spike)
{
    for (unsigned i = 0; i < 60; ++i) { frame_time += spike && i == 0 ? 0.2 : 1.0 / 60; mm_presented(frame_time); }
    mm_test_now += 1000000000ull;
    mm_tick();
}
static bool request(const char *nonce, const char *goal)
{
    int fd = openat(mm.directory, "relief.request", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
    if (fd < 0) return false;
    char session[37]; memcpy(session, mm.session, sizeof(session));
    for (unsigned i = 0; i < 36; ++i) if (session[i] >= 'A' && session[i] <= 'F') session[i] += 'a' - 'A';
    char text[256]; int length = snprintf(text, sizeof(text), "v1:%s:%s:%s\n", session, nonce, goal);
    bool okay = mm_write_all(fd, text, (size_t)length);
    close(fd); return okay;
}
static const char *nonce1 = "b4b75f2a-8c80-40ce-808e-f81494ea5d67";
static const char *nonce2 = "213f8ae6-b26b-4b5c-8598-a26d4c72e126";
static void advance(unsigned seconds, bool frames)
{
    for (unsigned i = 0; i < seconds; ++i) {
        if (frames) second(false);
        else { mm_test_now += 1000000000ull; mm_tick(); }
    }
}
static int automatic_scenario(NSString *name)
{
    mm.pressure = DISPATCH_MEMORYPRESSURE_NORMAL;
    bool disabled = [name isEqual:@"auto_off"] || [name isEqual:@"auto_invalid_env"];
    REQUIRE(mm.automatic_enabled == !disabled, "Only exact env=1 authorizes automatic relief");
    REQUIRE([last_event(@"start")[@"automatic_relief"] boolValue] == !disabled, "Start event declares actual automatic authorization");
    if (disabled) {
        mm.pressure = DISPATCH_MEMORYPRESSURE_WARN; advance(120, true);
        REQUIRE(relief_calls == 0, "Observe-only env cannot automatically relieve pressure"); return 0;
    }
    if ([name isEqual:@"auto_normal"]) {
        advance(1200, true);
        REQUIRE(mm.automatic_baseline_valid && relief_calls == 0, "Stable normal pressure must remain observation only");
        REQUIRE(mm.automatic_baseline == fake_footprint, "Baseline comes from post-warmup footprint"); return 0;
    }
    if ([name isEqual:@"auto_no_frames"]) {
        mm.pressure = DISPATCH_MEMORYPRESSURE_CRITICAL; advance(120, false);
        REQUIRE(relief_calls == 0 && !mm.automatic_baseline_valid, "No-frame session cannot auto-relieve even critical pressure");
        advance(30, true); REQUIRE(relief_calls == 1, "Automatic policy may resume after valid frame history"); return 0;
    }
    if ([name isEqual:@"auto_missing_memory"]) {
        mm.pressure = DISPATCH_MEMORYPRESSURE_WARN; memory_available = false; advance(90, true);
        REQUIRE(relief_calls == 0 && !mm.automatic_baseline_valid && !strcmp(mm.automatic_reason, "no_memory"), "Missing footprint must fail closed"); return 0;
    }
    if ([name isEqual:@"auto_warmup"] || [name isEqual:@"auto_critical"]) {
        mm.pressure = [name isEqual:@"auto_critical"] ? DISPATCH_MEMORYPRESSURE_CRITICAL : DISPATCH_MEMORYPRESSURE_WARN;
        advance(59, true); REQUIRE(relief_calls == 0, "Pressure cannot bypass sixty-second warmup");
        advance(1, true); REQUIRE(relief_calls == 1 && mm.relief_pending, "Warning/critical triggers after warmup without a request");
        NSDictionary *start = last_event(@"relief_started");
        REQUIRE([start[@"source"] isEqual:@"automatic"] && [start[@"trigger"] isEqual:@"memory_pressure"] && [start[@"goal_bytes"] unsignedLongLongValue] == 64ull * 1024ull * 1024ull, "Automatic source, pressure trigger, and best-effort goal");
        REQUIRE(faccessat(mm.directory, "relief.request", F_OK, 0) && faccessat(mm.directory, "relief.processing", F_OK, 0), "Automatic relief creates no manual control file");
        advance(29, true); REQUIRE(relief_calls == 1, "Automatic work remains single-flight"); return 0;
    }
    advance(60, true);
    REQUIRE(relief_calls == 0 && mm.automatic_baseline_valid, "Warmup alone must not relieve stable memory");
    if ([name isEqual:@"auto_paused"] || [name isEqual:@"auto_dead_layer"]) {
        mm.pressure = DISPATCH_MEMORYPRESSURE_WARN;
        bool dead = [name isEqual:@"auto_dead_layer"];
        if (dead) atomic_store(&mm_layer_dead, true);
        advance(30, dead);
        REQUIRE(relief_calls == 0, "Paused or destroyed layer must not auto-relieve");
        REQUIRE(!strcmp(mm.automatic_reason, "insufficient_frame_history"), "Log the missing active frame guard");
        if (!dead) { advance(30, true); REQUIRE(relief_calls == 1, "Active selected layer can resume policy"); }
        return 0;
    }
    if ([name isEqual:@"auto_growth"] || [name isEqual:@"auto_growth_reset"]) {
        uint64_t baseline = mm.automatic_baseline;
        fake_footprint += 1024ull * 1024ull * 1024ull;
        advance(10, true); REQUIRE(relief_calls == 0 && mm.automatic_growth_samples == 1, "Growth first sample only starts evidence");
        if ([name isEqual:@"auto_growth_reset"]) {
            fake_footprint = baseline; advance(10, true);
            REQUIRE(mm.automatic_growth_samples == 0, "A nongrowth sample breaks the consecutive streak");
            fake_footprint = baseline + 1024ull * 1024ull * 1024ull; advance(10, true);
            memory_available = false; advance(10, true);
            REQUIRE(mm.automatic_growth_samples == 0 && relief_calls == 0, "Missing samples break the growth streak");
            memory_available = true; advance(10, true);
            REQUIRE(mm.automatic_growth_samples == 1 && relief_calls == 0, "Growth needs three new valid samples after a gap");
        }
        advance(10, true); REQUIRE(relief_calls == 0 && mm.automatic_growth_samples == 2, "Growth requires all three samples");
        advance(10, true); REQUIRE(relief_calls == 1 && [last_event(@"relief_started")[@"trigger"] isEqual:@"sustained_growth"], "Sustained one-GiB growth authorizes one automatic attempt");
        advance(30, true);
        REQUIRE(mm.automatic_baseline == fake_footprint && mm.automatic_growth_samples == 0, "Attempt rebases footprint after the comparison window");
        advance(700, true); REQUIRE(relief_calls == 1, "Unchanged elevated memory does not repeatedly trigger growth relief"); return 0;
    }
    /* Other cases start their first attempt at the next ten-second sample. */
    mm.pressure = DISPATCH_MEMORYPRESSURE_WARN;
    if ([name isEqual:@"auto_slow"]) relief_delay = 9ull * 1000000ull;
    advance(10, true);
    REQUIRE(relief_calls == 1 && mm.relief_pending, "Expected initial automatic attempt");
    if ([name isEqual:@"auto_slow"]) {
        REQUIRE(mm.automatic_suspended && !strcmp(mm.automatic_suspension, "allocator_duration"), "An allocator call over eight milliseconds suspends automation immediately");
        advance(360, true); REQUIRE(relief_calls == 1, "Slow allocator remains suspended for the session");
        REQUIRE(request(nonce1, "8388608"), "Create explicit request after auto suspension"); mm_tick();
        REQUIRE(relief_calls == 2 && !mm.relief_automatic, "Explicit manual work remains possible after auto suspension and cooldown"); return 0;
    }
    if ([name isEqual:@"auto_manual"]) {
        REQUIRE(request(nonce1, "8388608"), "Queue manual request while auto comparison is inflight");
        advance(29, true); REQUIRE(relief_calls == 1 && !faccessat(mm.directory, "relief.request", F_OK, 0), "Manual request cannot run during automatic flight");
        advance(1, true);
        REQUIRE(relief_calls == 1 && [last_event(@"request_rejected")[@"reason"] isEqual:@"cooldown"], "Manual request shares automatic cooldown");
        advance(270, true);
        REQUIRE(request(nonce2, "8388608"), "Request after shared three-hundred-second boundary"); mm_tick();
        REQUIRE(relief_calls == 2 && !mm.relief_automatic, "Automatic backoff does not block explicitly requested manual relief");
        REQUIRE([last_event(@"relief_started")[@"source"] isEqual:@"manual"] && [last_event(@"relief_started")[@"trigger"] isEqual:@"explicit_request"], "Manual source and trigger survive the common implementation"); return 0;
    }
    if ([name isEqual:@"auto_spike"]) {
        fake_footprint -= 8u * 1024u * 1024u;
        advance(5, true); second(true); advance(24, true);
        REQUIRE([last_event(@"relief_result")[@"outcome"] isEqual:@"frame_regression"] && mm.automatic_suspended && !strcmp(mm.automatic_suspension, "frame_regression"), "A single new long frame suspends automation despite footprint improvement");
        advance(700, true); REQUIRE(relief_calls == 1, "Frame regression cannot automatically retry later in the session"); return 0;
    }
    if ([name isEqual:@"auto_inconclusive"]) {
        advance(30, false);
        REQUIRE([last_event(@"relief_result")[@"outcome"] isEqual:@"inconclusive"] && mm.automatic_backoff_seconds == 600, "No comparable post-relief frames causes inconclusive backoff"); return 0;
    }
    advance(30, true);
    REQUIRE([last_event(@"relief_result")[@"outcome"] isEqual:@"no_benefit"] && mm.automatic_backoff_seconds == 600, "Returned bytes alone give no benefit and ten-minute initial backoff");
    if ([name isEqual:@"auto_benefit_reset"]) {
        while (mm_test_now < mm.automatic_next_retry - 1000000000ull) second(false);
        REQUIRE(relief_calls == 1, "Backoff cannot retry early");
        relief_memory_drop = 8u * 1024u * 1024u; second(false);
        REQUIRE(relief_calls == 2, "Pressure retries after backoff"); advance(30, true);
        REQUIRE([last_event(@"relief_result")[@"outcome"] isEqual:@"observed_improvement"] && mm.automatic_failures == 0 && mm.automatic_backoff_seconds == 300, "Observed improvement resets failure backoff to five minutes"); return 0;
    }
    REQUIRE([name isEqual:@"auto_backoff"], "Unknown automatic fixture scenario");
    const unsigned delays[] = {1200, 2400, 3600, 3600};
    for (unsigned i = 0; i < 4; ++i) {
        unsigned calls = relief_calls;
        while (mm_test_now < mm.automatic_next_retry - 1000000000ull) second(false);
        REQUIRE(relief_calls == calls, "No-benefit retries must obey the current backoff");
        second(false); REQUIRE(relief_calls == calls + 1, "Ongoing pressure may retry exactly after backoff");
        advance(30, true); REQUIRE(mm.automatic_backoff_seconds == delays[i], "No-benefit exponential backoff is ten/twenty/forty/sixty minutes and capped");
    }
    return 0;
}
static int scenario(NSString *name)
{
    if ([name hasPrefix:@"gate_"]) {
        MemoryFixtureDevice *device = [[[MemoryFixtureDevice alloc] init] autorelease];
        MemoryFixtureLayer *layer = [[[MemoryFixtureLayer alloc] initWithDevice:device] autorelease];
        MemoryFixtureDrawable *drawable = [[[MemoryFixtureDrawable alloc] initWithLayer:layer device:device] autorelease];
        miplay_memory_observe_drawable(drawable);
        if (mm.queue) dispatch_sync(mm.queue, ^{});
        [drawable complete:1];
        REQUIRE(atomic_load(&mm_state_flag) == -1, "Unsafe or absent opt-in must stay inert");
        REQUIRE(atomic_load(&mm_counters.count) == 0 && relief_calls == 0, "Inert mode must not observe or reclaim");
        return 0;
    }
    if ([name isEqual:@"observe_layer"]) {
        mm_test_now = 1000000000ull;
        MemoryFixtureDevice *device = [[MemoryFixtureDevice alloc] init];
        MemoryFixtureLayer *layer = [[MemoryFixtureLayer alloc] initWithDevice:device];
        MemoryFixtureDrawable *drawable = [[MemoryFixtureDrawable alloc] initWithLayer:layer device:device];
        miplay_memory_observe_drawable(drawable);
        dispatch_sync(mm.queue, ^{});
        [drawable complete:1]; [drawable complete:1.016];
        MemoryFixtureLayer *other = [[MemoryFixtureLayer alloc] initWithDevice:device];
        MemoryFixtureDrawable *other_drawable = [[MemoryFixtureDrawable alloc] initWithLayer:other device:device];
        miplay_memory_observe_drawable(other_drawable); [other_drawable complete:7];
        REQUIRE(atomic_load(&mm_counters.count) == 1, "Different layer must not pollute frame intervals");
        [drawable release]; [layer release];
        REQUIRE(atomic_load(&mm_layer_dead), "The monitor must not retain the selected layer");
        miplay_memory_observe_drawable(other_drawable); [other_drawable complete:8];
        REQUIRE(atomic_load(&mm_counters.count) == 1, "Destroyed layer cannot be replaced silently");
        REQUIRE(mm.device == (id<MTLDevice>)device, "Retain the game's own Metal device");
        [other_drawable release]; [other release]; [device release];
        return 0;
    }
    REQUIRE(begin(), "Expected valid private opt-in directory");
    REQUIRE(last_event(@"sample") != nil, "First memory sample must be immediate");
    if ([name isEqual:@"memory"]) {
        mm_memory reading;
        REQUIRE(mm_read_memory(&reading) && reading.valid && reading.footprint > 0 && reading.resident > 0, "Real TASK_VM_INFO must provide memory bytes");
        NSDictionary *sample = last_event(@"sample");
        REQUIRE([sample[@"metal"][@"allocated_bytes"] unsignedLongLongValue] == 123456, "Read the selected Metal device allocation");
        REQUIRE(sample[@"frames"][@"fps"] == [NSNull null], "No frames must not invent FPS");
        return 0;
    }
    mm_test_memory = memory_value; mm_test_relief = relief_value;
    if ([name hasPrefix:@"auto_"]) return automatic_scenario(name);
    if ([name isEqual:@"frames"]) {
        mm_presented(0); mm_presented(NAN); mm_presented(INFINITY);
        mm_presented(1); mm_presented(1); mm_presented(0.5);
        mm_presented(1.01); mm_presented(1.05); mm_presented(1.11); mm_presented(1.31);
        mm_test_now += 10000000000ull; mm_tick();
        NSDictionary *f = last_event(@"sample")[@"frames"];
        REQUIRE([f[@"count"] intValue] == 4 && [f[@"invalid"] intValue] == 3 && [f[@"nonmonotonic"] intValue] == 2 && [f[@"dropped"] intValue] == 5, "Invalid/nonmonotonic frame accounting");
        REQUIRE(fabs([f[@"avg_ms"] doubleValue] - 77.5) < .001 && fabs([f[@"max_ms"] doubleValue] - 200) < .001, "Presented intervals must use actual timestamps");
        return 0;
    }
    if ([name isEqual:@"normal"]) {
        mm.pressure = DISPATCH_MEMORYPRESSURE_NORMAL;
        for (unsigned i = 0; i < 600; ++i) second(false);
        REQUIRE(relief_calls == 0 && !mm.has_relieved, "Normal pressure and large footprint are observation only");
        REQUIRE([last_event(@"sample")[@"pressure"] isEqual:@"normal"], "Record normal pressure truthfully");
        return 0;
    }
    if ([name isEqual:@"rotation"]) {
        for (unsigned i = 0; i < 5000; ++i) { @autoreleasepool { mm_log(@"sample", mm_snapshot((mm_frames){0}, 10)); } }
        struct stat a, b;
        REQUIRE(!fstatat(mm.directory, "events.jsonl", &a, AT_SYMLINK_NOFOLLOW) && !fstatat(mm.directory, "events.1.jsonl", &b, AT_SYMLINK_NOFOLLOW), "Two-file rotation must occur");
        REQUIRE(a.st_size <= MM_LOG_LIMIT && b.st_size <= MM_LOG_LIMIT, "Each log must stay within 512 KiB");
        REQUIRE(a.st_size > 0 && b.st_size > 0 && [events() count] > 0, "Rotated logs must remain readable JSONL");
        return 0;
    }
    if ([name isEqual:@"write_failure"]) {
        close(mm.log); mm.log = -1; unlinkat(mm.directory, "events.jsonl", 0);
        REQUIRE(!symlinkat("outside", mm.directory, "events.jsonl"), "Create log symlink attack");
        mm_log(@"sample", @{});
        REQUIRE(mm.retry_at > mm_test_now && mm.log < 0, "Failed log writes must enter cooldown");
        uint64_t retry = mm.retry_at;
        for (unsigned i = 0; i < 100; ++i) mm_log(@"sample", @{});
        REQUIRE(mm.retry_at == retry, "Failed writes must not queue unlimited retries");
        return 0;
    }
    if ([name isEqual:@"fork"]) {
        pid_t child = fork();
        if (child == 0) {
            uint64_t count = atomic_load(&mm_counters.count);
            mm_presented(3); mm_tick();
            _exit(atomic_load(&mm_counters.count) == count ? 0 : 1);
        }
        int status; waitpid(child, &status, 0);
        REQUIRE(WIFEXITED(status) && WEXITSTATUS(status) == 0, "Forked child must not reuse parent monitor state");
        return 0;
    }
    if ([name isEqual:@"no_frames"]) {
        mm_test_now += 31000000000ull; mm_tick();
        REQUIRE(request(nonce1, "8388608"), "Write request"); mm_tick();
        REQUIRE(relief_calls == 0 && [last_event(@"request_rejected")[@"reason"] isEqual:@"insufficient_frame_history"], "No-frame sessions must refuse relief");
        return 0;
    }
    for (unsigned i = 0; i < 31; ++i) second(false);
    if ([name isEqual:@"unsafe_requests"]) {
        REQUIRE(!symlinkat("outside", mm.directory, "relief.request"), "Make request symlink"); mm_tick();
        REQUIRE(relief_calls == 0, "Never follow request symlinks"); unlinkat(mm.directory, "relief.request", 0);
        REQUIRE(request(nonce1, "0"), "Make zero request"); mm_tick();
        REQUIRE(relief_calls == 0 && [last_event(@"request_rejected")[@"reason"] isEqual:@"invalid_goal"], "Reject zero goal"); unlinkat(mm.directory, "relief.request", 0);
        REQUIRE(request(nonce1, "67108865"), "Make oversized goal"); mm_tick(); REQUIRE(relief_calls == 0, "Reject goal over 64 MiB"); unlinkat(mm.directory, "relief.request", 0);
        REQUIRE(request(nonce1, "1"), "Make permissive request"); fchmodat(mm.directory, "relief.request", 0644, 0); mm_tick();
        REQUIRE(relief_calls == 0, "Reject permissive request mode"); unlinkat(mm.directory, "relief.request", 0);
        int fd = openat(mm.directory, "relief.request", O_WRONLY | O_CREAT | O_EXCL, 0600); char oversized[257]; memset(oversized, 'x', sizeof(oversized)); write(fd, oversized, sizeof(oversized)); close(fd); mm_tick();
        REQUIRE(relief_calls == 0, "Reject oversized request payload");
        return 0;
    }
    REQUIRE(request(nonce1, "8388608"), "Write explicit request"); mm_tick();
    REQUIRE(relief_calls == 1 && mm.relief_pending, "Explicit validated request invokes relief exactly once");
    REQUIRE(faccessat(mm.directory, "relief.request", F_OK, 0) && !faccessat(mm.directory, "relief.processing", F_OK, 0), "Claimed request remains visibly processing");
    bool spike = [name isEqual:@"spike"];
    if ([name isEqual:@"benefit"] || spike) fake_footprint -= 8u * 1024u * 1024u;
    for (unsigned i = 0; i < 30; ++i) second(spike && i == 5);
    NSDictionary *result = last_event(@"relief_result");
    REQUIRE(result && !mm.relief_pending && faccessat(mm.directory, "relief.processing", F_OK, 0), "Relief completes after bounded 30 second comparison");
    NSString *expected = spike ? @"frame_regression" : [name isEqual:@"benefit"] ? @"observed_improvement" : @"no_benefit";
    REQUIRE([result[@"outcome"] isEqual:expected], "Returned allocator bytes alone must not imply benefit; spikes must regress");
    REQUIRE([result[@"relief_returned_bytes"] unsignedLongLongValue] == 4194304, "Record allocator return independently");
    REQUIRE(request(nonce1, "8388608"), "Replay completed request"); mm_tick();
    REQUIRE(relief_calls == 1 && [last_event(@"request_rejected")[@"reason"] isEqual:@"replayed_nonce"], "Repeated nonce must never invoke relief");
    REQUIRE(request(nonce2, "8388608"), "Make cooldown request"); mm_tick();
    REQUIRE(relief_calls == 1 && [last_event(@"request_rejected")[@"reason"] isEqual:@"cooldown"], "Cooldown must be at least 300 seconds");
    return 0;
}
int main(int argc, char **argv)
{
    @autoreleasepool {
        if (argc != 3) return 64;
        setenv("MIPLAY_MEMORY_DIRECTORY", argv[2], 1);
        setenv("MIPLAY_MEMORY_SESSION", "a38b4bd5-52c4-41f9-a253-a9f00ba679bc", 1);
        setenv("MIPLAY_MEMORY_GAME_ID", "GenshinImpact", 1);
        setenv("MIPLAY_MEMORY_BACKEND", "dxmt", 1);
        setenv("MIPLAY_MEMORY_DX12", "0", 1);
        NSString *name = [NSString stringWithUTF8String:argv[1]];
        unsetenv("MIPLAY_MEMORY_AUTOMATIC"); /* Never inherit authorization from the test runner. */
        if ([name hasPrefix:@"auto_"]) setenv("MIPLAY_MEMORY_AUTOMATIC", [name isEqual:@"auto_off"] ? "0" : [name isEqual:@"auto_invalid_env"] ? "yes" : "1", 1);
        if ([name isEqual:@"gate_missing"]) unsetenv("MIPLAY_MEMORY_DIRECTORY");
        if ([name isEqual:@"gate_relative"]) setenv("MIPLAY_MEMORY_DIRECTORY", "relative-memory-dir", 1);
        if ([name isEqual:@"gate_metadata"]) setenv("MIPLAY_MEMORY_BACKEND", "untrusted-backend", 1);
        if ([name isEqual:@"uppercase"]) setenv("MIPLAY_MEMORY_SESSION", "A38B4BD5-52C4-41F9-A253-A9F00BA679BC", 1);
        int result = scenario(name);
        if (mm.timer) dispatch_source_cancel(mm.timer);
        if (mm.pressure_source) dispatch_source_cancel(mm.pressure_source);
        if (mm.queue) dispatch_sync(mm.queue, ^{});
        return result;
    }
}
