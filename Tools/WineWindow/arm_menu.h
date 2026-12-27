// macOS 27: NSMenuBarImpl can enqueue one last menu push on a worker
// during shutdown. No waiting on the main queue, which may be draining.
#pragma once
#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#include <pthread.h>
#include <stdatomic.h>
#include <string.h>

static atomic_bool gameTerminating;

static bool installMenuDeliveryGuard(Class menuClass)
{
    SEL push = NSSelectorFromString(@"_agent_pushMenuBarItems");
    Method method = class_getInstanceMethod(menuClass, push);
    if (!method || method_getNumberOfArguments(method) != 2) return false;
    char type[8];
    method_getReturnType(method, type, sizeof(type));
    if (strcmp(type, @encode(void)) != 0) return false;

    void (*deliver)(id, SEL) = (void *)method_getImplementation(method);
    IMP replacement = imp_implementationWithBlock(^(id menu) {
        if (pthread_main_np()) {
            deliver(menu, push);
            return;
        }
        if (atomic_load(&gameTerminating)) return;
        // Capture the menu until delivery, without reading any AppKit state
        // on this thread. A pending quit can still be cancelled by Wine.
        CFRunLoopRef main = CFRunLoopGetMain();
        CFRunLoopPerformBlock(main, kCFRunLoopCommonModes, ^{
            if (pthread_main_np() && !atomic_load(&gameTerminating)) deliver(menu, push);
        });
        CFRunLoopWakeUp(main);
    });
    if (!replacement) return false;
    class_replaceMethod(menuClass, push, replacement, method_getTypeEncoding(method));
    return true;
}

static void watchGameTermination(void)
{
    // Only a committed termination invalidates queued work. Do not disable
    // updates at applicationShouldTerminate: or on a window close request.
    [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationWillTerminateNotification
        object:NSApp queue:nil usingBlock:^(NSNotification *note) {
            atomic_store(&gameTerminating, true);
        }];
}
