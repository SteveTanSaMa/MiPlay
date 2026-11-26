/* Isolated native Metal evidence. Never launches Wine or changes global pressure.
 * Includes the production header without MIPLAY_MEMORY_TESTING or fake clocks. */
#import <AppKit/AppKit.h>
#include "miplay_memory.h"

#define FIXTURE_CAPACITY 12000
typedef struct {
    double presented_time;
    uint64_t submitted, callback, hook;
    _Atomic bool complete;
} fixture_frame;
static fixture_frame fixture_frames[FIXTURE_CAPACITY];
static _Atomic bool fixture_stress_done;
static mm_memory fixture_stress_before, fixture_stress_live, fixture_stress_freed;
static uint64_t fixture_stress_started, fixture_stress_finished;
static size_t fixture_stress_allocated;

@interface MemoryMetalView : NSView
@end
@implementation MemoryMetalView
- (CALayer *)makeBackingLayer { return [CAMetalLayer layer]; }
- (BOOL)isOpaque { return YES; }
@end

static void fixture_stress(void)
{
    /* 128 MiB of ordinary malloc storage, all touched and then freed. Never
     * invokes pressure APIs; the explicit request remains the sole relief. */
    enum { count = 2048, chunk = 64 * 1024 };
    void **blocks = calloc(count, sizeof(*blocks));
    fixture_stress_started = mm_now();
    mm_read_memory(&fixture_stress_before);
    if (blocks) {
        for (unsigned i = 0; i < count; ++i) {
            blocks[i] = malloc(chunk);
            if (!blocks[i]) break;
            volatile unsigned char *bytes = blocks[i];
            for (unsigned j = 0; j < chunk; j += 4096) bytes[j] = (unsigned char)(i + j);
            fixture_stress_allocated += chunk;
        }
        mm_read_memory(&fixture_stress_live);
        for (unsigned i = 0; i < count; ++i) free(blocks[i]);
        free(blocks);
    }
    mm_read_memory(&fixture_stress_freed);
    fixture_stress_finished = mm_now();
    atomic_store_explicit(&fixture_stress_done, true, memory_order_release);
}

static void fixture_events(void)
{
    NSEvent *event;
    while ((event = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:[NSDate distantPast]
        inMode:NSDefaultRunLoopMode dequeue:YES])) [NSApp sendEvent:event];
    [NSApp updateWindows];
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        if (argc != 4) return 64;
        NSString *mode = [NSString stringWithUTF8String:argv[1]];
        NSString *directory = [NSString stringWithUTF8String:argv[2]];
        double duration = strtod(argv[3], NULL);
        if (duration < 10 || duration > 120 ||
            ![@[@"baseline", @"observe", @"relief", @"automatic"] containsObject:mode]) return 64;
        bool run_stress = ![mode isEqualToString:@"automatic"];
        if ([mode isEqualToString:@"baseline"]) unsetenv("MIPLAY_MEMORY_DIRECTORY");
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [NSApp finishLaunching];
        id activity = [[NSProcessInfo processInfo] beginActivityWithOptions:NSActivityUserInitiatedAllowingIdleSystemSleep
            reason:@"MiPlay isolated Metal diagnostics evidence"];
        NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(90, 90, 240, 135)
            styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
        [window setReleasedWhenClosed:NO];
        /* An accessory window behind Codex can complete drawables with time=0.
         * Keep this small local fixture visible without activating the app. */
        window.level = NSFloatingWindowLevel;
        window.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        if (!device) { fprintf(stderr, "No Metal device\n"); return 1; }
        MemoryMetalView *view = [[[MemoryMetalView alloc] initWithFrame:window.contentView.bounds] autorelease];
        window.contentView = view;
        view.wantsLayer = YES;
        view.layerContentsRedrawPolicy = NSViewLayerContentsRedrawNever;
        CAMetalLayer *layer = (CAMetalLayer *)view.layer;
        layer.device = device;
        layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        layer.drawableSize = CGSizeMake(240, 135);
        layer.frame = window.contentView.bounds;
        layer.displaySyncEnabled = YES;
        [window orderFront:nil];
        [CATransaction flush];
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.15]];
        id<MTLCommandQueue> queue = [device newCommandQueue];
        NSMutableArray *memory = [NSMutableArray array];
        uint64_t started = mm_now(), unix_started = mm_unix();
        uint64_t last_memory = 0;
        size_t submitted = 0;
        if (run_stress)
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC),
                dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ fixture_stress(); });
        while ((mm_now() - started) / 1e9 < duration && submitted < FIXTURE_CAPACITY) {
            @autoreleasepool {
                fixture_events();
                uint64_t now = mm_now();
                if (!last_memory || now - last_memory >= NSEC_PER_SEC) {
                    mm_memory sample;
                    mm_read_memory(&sample);
                    [memory addObject:@{ @"elapsed_seconds": @((now - started) / 1e9), @"memory": mm_memory_json(sample) }];
                    last_memory = now;
                }
                id<CAMetalDrawable> drawable = [layer nextDrawable];
                if (!drawable) { fprintf(stderr, "No drawable\n"); return 1; }
                size_t index = submitted++;
                fixture_frames[index].submitted = mm_now();
                uint64_t hook_started = mm_now();
                /* Same production API and branch as the selected PE process. */
                miplay_memory_observe_drawable(drawable);
                fixture_frames[index].hook = mm_now() - hook_started;
                [drawable addPresentedHandler:^(id<MTLDrawable> presented) {
                    fixture_frames[index].presented_time = presented.presentedTime;
                    fixture_frames[index].callback = mm_now();
                    atomic_store_explicit(&fixture_frames[index].complete, true, memory_order_release);
                }];
                id<MTLCommandBuffer> buffer = [queue commandBuffer];
                MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
                pass.colorAttachments[0].texture = drawable.texture;
                pass.colorAttachments[0].loadAction = MTLLoadActionClear;
                pass.colorAttachments[0].storeAction = MTLStoreActionStore;
                pass.colorAttachments[0].clearColor = MTLClearColorMake(0.08, 0.18, 0.3, 1);
                id<MTLRenderCommandEncoder> encoder = [buffer renderCommandEncoderWithDescriptor:pass];
                [encoder endEncoding];
                [buffer presentDrawable:drawable];
                [buffer commit];
                /* Equal 60 Hz pacing in every case; actual presentation times
                 * come from CAMetalDrawable rather than this timer. */
                double remaining = 1.0 / 60 - (mm_now() - now) / 1e9;
                if (remaining > 0)
                    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:remaining]];
            }
        }
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.5]];
        NSMutableArray *frames = [NSMutableArray arrayWithCapacity:submitted];
        for (size_t i = 0; i < submitted; ++i) {
            fixture_frame *sample = &fixture_frames[i];
            if (!atomic_load_explicit(&sample->complete, memory_order_acquire)) continue;
            [frames addObject:@{ @"presented_time": @(sample->presented_time),
                @"submitted_elapsed_seconds": @((sample->submitted - started) / 1e9),
                @"callback_elapsed_seconds": @((sample->callback - started) / 1e9), @"observe_call_ns": @(sample->hook) }];
        }
        bool stress_done = atomic_load_explicit(&fixture_stress_done, memory_order_acquire);
        NSDictionary *stress = stress_done ? @{ @"allocated_bytes": @(fixture_stress_allocated),
            @"started_elapsed_seconds": @((fixture_stress_started - started) / 1e9),
            @"finished_elapsed_seconds": @((fixture_stress_finished - started) / 1e9),
            @"before": mm_memory_json(fixture_stress_before), @"live": mm_memory_json(fixture_stress_live),
            @"freed": mm_memory_json(fixture_stress_freed) } : @{};
        NSDictionary *result = @{ @"version": @1, @"mode": mode, @"pid": @(getpid()),
            @"process_arch": @"x86_64", @"duration_seconds": @(duration), @"unix_started_ns": @(unix_started),
            @"monotonic_started_ns": @(started), @"submitted": @(submitted), @"completed": @([frames count]),
            @"visible_at_end": @(window.visible), @"occlusion_state_at_end": @(window.occlusionState),
            @"device": device.name ?: @"unknown", @"frames": frames, @"memory_samples": memory, @"malloc_stress": stress,
            @"observe_call_scope": @"synchronous miplay_memory_observe_drawable call only; asynchronous presented callback excluded" };
        NSData *json = [NSJSONSerialization dataWithJSONObject:result options:NSJSONWritingPrettyPrinted error:NULL];
        NSString *output = [directory stringByAppendingPathComponent:@"metal-raw.json"];
        bool wrote = json && [json writeToFile:output atomically:YES];
        [window orderOut:nil];
        [[NSProcessInfo processInfo] endActivity:activity];
        [queue release]; [device release]; [window release];
        printf("%s: submitted=%zu completed=%lu stress=%zu bytes\n", argv[1], submitted, (unsigned long)[frames count], fixture_stress_allocated);
        return wrote && [frames count] > 300 && (!run_stress || stress_done) ? 0 : 1;
    }
}
