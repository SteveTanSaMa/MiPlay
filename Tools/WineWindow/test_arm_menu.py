"""Exercise queue/termination races in a disposable process, without Wine."""
from pathlib import Path
import subprocess
import tempfile

fixture = r"""
#import "arm_menu.h"
#include <assert.h>

static unsigned calls;
@interface TestMenu : NSObject
- (void)_agent_pushMenuBarItems;
@end
@implementation TestMenu
- (void)_agent_pushMenuBarItems {
    assert(pthread_main_np());
    ++calls;
}
@end
@interface ChangedABI : NSObject
@end
@implementation ChangedABI
- (int)_agent_pushMenuBarItems { return 1; }
@end

static void *worker(void *obj) {
    @autoreleasepool {
        assert(!pthread_main_np());
        for (unsigned i = 0; i < 128; ++i) [(TestMenu *)obj _agent_pushMenuBarItems];
    }
    return NULL;
}
static void enqueue(TestMenu *menu) {
    pthread_t thread;
    assert(!pthread_create(&thread, NULL, worker, menu));
    // Waiting here also catches accidental dispatch_sync to the main queue.
    assert(!pthread_join(thread, NULL));
}
static void drain(void) {
    [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
}
int main(void) {
    @autoreleasepool {
        assert(!installMenuDeliveryGuard(NSObject.class));
        assert(!installMenuDeliveryGuard(ChangedABI.class));
        assert(installMenuDeliveryGuard(TestMenu.class));
        watchGameTermination();
        TestMenu *menu = [TestMenu new];
        [menu _agent_pushMenuBarItems];
        assert(calls == 1);
        enqueue(menu);
        assert(calls == 1);
        drain();
        assert(calls == 129);
        enqueue(menu);
        [NSNotificationCenter.defaultCenter postNotificationName:NSApplicationWillTerminateNotification object:NSApp];
        enqueue(menu);
        drain();
        assert(calls == 129);
        [menu _agent_pushMenuBarItems];
        assert(calls == 130);
        [menu release];
    }
}
"""
with tempfile.TemporaryDirectory() as tmp:
    binary = Path(tmp) / "menu"
    subprocess.run(["clang", "-fblocks", "-Wall", "-Werror", "-x", "objective-c", "-",
                    "-I", Path(__file__).resolve().parent, "-framework", "AppKit", "-o", binary],
                   input=fixture, text=True, check=True)
    subprocess.run([binary], check=True, timeout=8)
print("PASS main delivery, 128 worker calls, quit before/after enqueue and changed ABI")
