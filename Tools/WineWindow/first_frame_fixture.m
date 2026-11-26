#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <errno.h>
#include <fcntl.h>
#include <locale.h>
#include <math.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include <xlocale.h>

static CFStringRef miplay_game_name;
#include "first_frame_hook.inc"

@interface FixtureDrawable : NSObject <CAMetalDrawable>
{
    NSMutableArray *_handlers;
    double _time;
}
- (void)completeWithTime:(double)time;
@end
@implementation FixtureDrawable
- (id)init { if ((self = [super init])) _handlers = [[NSMutableArray alloc] init]; return self; }
- (void)dealloc { [_handlers release]; [super dealloc]; }
- (CFTimeInterval)presentedTime { return _time; }
- (NSUInteger)drawableID { return 1; }
- (id<MTLTexture>)texture { return nil; }
- (CAMetalLayer *)layer { return nil; }
- (void)addPresentedHandler:(MTLDrawablePresentedHandler)handler { [_handlers addObject:[[handler copy] autorelease]]; }
- (void)present {}
- (void)presentAtTime:(CFTimeInterval)time { (void)time; }
- (void)presentAfterMinimumDuration:(CFTimeInterval)duration { (void)duration; }
- (void)completeWithTime:(double)time
{
    _time = time;
    for (MTLDrawablePresentedHandler handler in _handlers) handler(self);
}
@end

static FixtureDrawable *observe(void)
{
    FixtureDrawable *drawable = [[[FixtureDrawable alloc] init] autorelease];
    miplay_observe_first_frame(drawable);
    return drawable;
}
static BOOL hasMarker(NSString *path) { return [[NSFileManager defaultManager] fileExistsAtPath:path]; }
static int check(BOOL passed, const char *failure)
{
    if (!passed) fprintf(stderr, "%s\n", failure);
    return passed ? 0 : 1;
}
static BOOL validMarker(NSString *path)
{
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
    int pid = 0; double time = 0;
    return text && sscanf([text UTF8String], "MIPLAY_FIRST_FRAME pid=%d presented_time=%lf", &pid, &time) == 2 &&
        pid == getpid() && isfinite(time) && time > 0;
}
@interface FixtureMetalView : NSView
@end
@implementation FixtureMetalView
- (CALayer *)makeBackingLayer { return [CAMetalLayer layer]; }
- (BOOL)isOpaque { return YES; }
@end
static void renderDrawable(id<MTLCommandQueue> queue, id<CAMetalDrawable> drawable)
{
    id<MTLCommandBuffer> buffer = [queue commandBuffer];
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = drawable.texture;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0.1, 0.3, 0.2, 1);
    id<MTLRenderCommandEncoder> encoder = [buffer renderCommandEncoderWithDescriptor:pass];
    [encoder endEncoding];
    [buffer presentDrawable:drawable];
    [buffer commit];
}
static int realPresentation(NSString *path)
{
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    [NSApp finishLaunching];
    NSWindow *window = [[[NSWindow alloc] initWithContentRect:NSMakeRect(100, 100, 160, 90)
        styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO] autorelease];
    [window setReleasedWhenClosed:NO];
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    FixtureMetalView *view = [[[FixtureMetalView alloc] initWithFrame:window.contentView.bounds] autorelease];
    window.contentView = view;
    view.wantsLayer = YES;
    view.layerContentsRedrawPolicy = NSViewLayerContentsRedrawNever;
    CAMetalLayer *layer = (CAMetalLayer *)view.layer;
    layer.device = device;
    layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    layer.drawableSize = CGSizeMake(160, 90);
    layer.frame = window.contentView.bounds;
    [window orderFront:nil];
    [CATransaction flush];
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
    id<CAMetalDrawable> drawable = [layer nextDrawable];
    if (!drawable) return check(NO, "No drawable available for the isolated Metal window");
    miplay_observe_first_frame(drawable);
    int result = check(!hasMarker(path), "Acquiring a real drawable must not signal presentation");
    id<MTLCommandQueue> queue = [device newCommandQueue];
    renderDrawable(queue, drawable);
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:4];
    while (!hasMarker(path) && [deadline timeIntervalSinceNow] > 0)
    {
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
        @autoreleasepool
        {
            id<CAMetalDrawable> next = [layer nextDrawable];
            if (next)
            {
                miplay_observe_first_frame(next);
                renderDrawable(queue, next);
            }
        }
    }
    result |= check(validMarker(path), "A displayed Metal drawable must record positive presentation time");
    if (result)
        fprintf(stderr, "Metal fixture: visible=%d drawable_time=%.9f transaction=%d layer=%.0fx%.0f\n",
                window.visible, drawable.presentedTime, layer.presentsWithTransaction,
                layer.bounds.size.width, layer.bounds.size.height);
    [window orderOut:nil];
    [queue release];
    [device release];
    return result;
}
int main(int argc, char **argv)
{
    @autoreleasepool
    {
        if (argc != 3) return 64;
        NSString *path = [NSString stringWithUTF8String:argv[2]];
        setenv("MIPLAY_FIRST_FRAME_PATH", argv[2], 1);
        if (!strcmp(argv[1], "gating"))
        {
            [observe() completeWithTime:4];
            if (check(!hasMarker(path), "Another PE process must not record a marker")) return 1;
            miplay_game_name = CFSTR("fixture game");
            FixtureDrawable *drawable = observe();
            if (check(!hasMarker(path), "Acquisition must not record a marker")) return 1;
            [drawable completeWithTime:0];
            [drawable completeWithTime:NAN];
            [drawable completeWithTime:INFINITY];
            if (check(!hasMarker(path), "Dropped or invalid presentations must not record a marker")) return 1;
            [drawable completeWithTime:123.25];
            return check(validMarker(path), "First valid presentation must record a marker");
        }
        miplay_game_name = CFSTR("fixture game");
        if (!strcmp(argv[1], "once"))
        {
            FixtureDrawable *a = observe(), *b = observe();
            [a completeWithTime:10.25];
            NSString *before = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
            [b completeWithTime:20.25];
            return check(validMarker(path) && [before isEqualToString:[NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL]],
                         "Later drawable presentations must preserve the first marker");
        }
        if (!strcmp(argv[1], "existing"))
        {
            [@"existing contents" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
            [observe() completeWithTime:10];
            return check([[NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL] isEqualToString:@"existing contents"],
                         "The callback must never overwrite a pre-existing marker");
        }
        if (!strcmp(argv[1], "retry"))
        {
            NSString *parent = [path stringByDeletingLastPathComponent];
            [observe() completeWithTime:10];
            if (check(!hasMarker(path), "Missing control directory should not produce a marker")) return 1;
            [[NSFileManager defaultManager] createDirectoryAtPath:parent withIntermediateDirectories:YES attributes:nil error:NULL];
            [observe() completeWithTime:11];
            return check(validMarker(path), "A later presented drawable must retry a failed marker write");
        }
        if (!strcmp(argv[1], "real")) return realPresentation(path);
        return 64;
    }
}
