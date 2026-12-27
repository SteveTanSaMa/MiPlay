"""Exercise the ARM presentation hook with fake layers, without opening any window."""
from pathlib import Path
import tempfile
import subprocess

source = Path(__file__).with_name("arm_window.m").read_text()
hook = source[source.index("static void configureLowLatency"):source.index("static BOOL matchesGame")]
fixture = r'''
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <assert.h>
#include <stdatomic.h>
static atomic_int mm_state_flag, miplay_first_frame_state;
static atomic_bool mm_layer_dead;
@interface WineMetalLayer : NSObject
@property(nonatomic) NSUInteger maximumDrawableCount;
@end
@implementation WineMetalLayer
- (id)nextDrawable { return self; }
@end
#define CAMetalLayer WineMetalLayer
static void miplay_memory_observe_drawable(id d) { abort(); }
static void miplay_observe_first_frame(id d) { abort(); }
''' + hook + r'''
int main(int argc, char **argv) {
    @autoreleasepool {
        BOOL enabled = argc > 1;
        observeFrames(NO, NO, enabled);
        for (int i=0; i<2; i++) {
            WineMetalLayer *layer = [WineMetalLayer new];
            layer.maximumDrawableCount = 3;
            assert([layer nextDrawable] == layer);
            assert(layer.maximumDrawableCount == (enabled ? 2 : 3));
            layer.maximumDrawableCount = 3;
            [layer nextDrawable];
            assert(layer.maximumDrawableCount == 3);
            [layer release];
        }
    }
}
'''
with tempfile.TemporaryDirectory() as tmp:
    exe = Path(tmp) / "test"
    subprocess.run(["clang", "-fblocks", "-Wall", "-Werror", "-x", "objective-c", "-",
                    "-framework", "Foundation", "-o", exe], text=True, input=fixture, check=True)
    for args in ([], ["enabled"]):
        subprocess.run([exe, *args], check=True, timeout=5)
    print("PASS default, opt-in, new layer, renderer override")
