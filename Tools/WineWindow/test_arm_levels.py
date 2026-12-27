"""Test the macOS 27 WineWindow-only level adjustment without showing a game."""
from pathlib import Path
import tempfile
import subprocess

source = Path(__file__).with_name("arm_window.m").read_text()
hook = source[source.index("static void installGameWindowLevels"):source.index("static void buttons")]
fixture = r"""
#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#include <assert.h>
#include <pthread.h>
#include <stdatomic.h>
static atomic_bool gameTerminating;
static NSInteger minimumLevel;
static BOOL visible, front, key = YES, exposed = YES;
static pid_t foreground;
@interface TestWorkspace : NSObject
@end
@implementation TestWorkspace
+ (instancetype)sharedWorkspace { static id ws; if (!ws) ws=[self new]; return ws; }
- (NSNotificationCenter *)notificationCenter { return NSNotificationCenter.defaultCenter; }
- (instancetype)frontmostApplication { return self; }
- (pid_t)processIdentifier { return foreground; }
@end
#define NSWorkspace TestWorkspace
static BOOL expanded = YES;
static BOOL presentedAtScreenSize(NSWindow *w) { return expanded; }
static int minimized;
static NSPanel *target;
static NSApplicationPresentationOptions options;
@interface TestPresentation : NSObject
@property NSApplicationPresentationOptions presentationOptions;
@property (readonly, getter=isActive) BOOL active;
@property (readonly, getter=isHidden) BOOL hidden;
@property (readonly) NSArray *windows;
@end
@implementation TestPresentation
- (BOOL)isActive { return front; }
- (BOOL)isHidden { return NO; }
- (NSWindow *)keyWindow { return key ? target : nil; }
- (NSArray *)windows { return @[target]; }
- (NSApplicationPresentationOptions)presentationOptions { return options; }
- (void)setPresentationOptions:(NSApplicationPresentationOptions)value { options=value; }
@end
static TestPresentation *presentation;
#define NSApp presentation

@interface WineWindow : NSPanel
- (void)setMacDrvState:(const unsigned *)state;
@end
@implementation WineWindow
- (NSWindowOcclusionState)occlusionState { return exposed ? NSWindowOcclusionStateVisible : 0; }
- (BOOL)isVisible { return visible; }
- (BOOL)isOnActiveSpace { return YES; }
- (NSScreen *)screen { return NSScreen.mainScreen; }
- (NSRect)frame { return visible ? NSScreen.mainScreen.frame : super.frame; }
- (void)miniaturize:(id)sender {
    assert(options == NSApplicationPresentationDefault);
    minimized++;
}
- (void)setMacDrvState:(const unsigned *)state {
    if (*state == 0x60) {
        assert(options == NSApplicationPresentationDefault);
        minimized++;
    }
}
- (NSInteger)minimumLevelForActive:(BOOL)active { return active ? minimumLevel : 0; }
@end
""" + hook + r"""
int main(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        NSPanel *panel = [[WineWindow alloc] initWithContentRect:NSMakeRect(0,0,800,500)
            styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
        IMP parent = class_getMethodImplementation(NSPanel.class, @selector(setLevel:));
        presentation = [TestPresentation new];
        target = panel;
        installGameWindowLevels();
        assert(parent == class_getMethodImplementation(NSPanel.class, @selector(setLevel:)));
        for (int i=1; i<=2; ++i) {
            minimumLevel = NSStatusWindowLevel+i;
            panel.level = minimumLevel;
            assert(panel.level == NSNormalWindowLevel);
            panel.level = kCGDockWindowLevel+1;
            assert(panel.level == NSNormalWindowLevel);
            panel.level = NSFloatingWindowLevel;
            assert(panel.level == NSFloatingWindowLevel);
        }
        minimumLevel = NSNormalWindowLevel;
        panel.level = kCGDockWindowLevel+1;
        assert(panel.level == kCGDockWindowLevel+1);
        minimumLevel = CGShieldingWindowLevel()+1;
        panel.level = NSStatusWindowLevel+1;
        assert(panel.level == NSStatusWindowLevel+1);
        foreground = getpid();
        visible = front = YES;
        minimumLevel = NSStatusWindowLevel+1;
        void (^drain)(void) = ^{
            [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        };
        drain();
        assert(options == (NSApplicationPresentationHideDock | NSApplicationPresentationHideMenuBar | (1UL << 15)));
        [panel miniaturize:nil];
        drain();
        unsigned request = 0x60;
        [(WineWindow *)panel setMacDrvState:&request];
        assert(minimized == 2);
        drain();
        assert(options == (NSApplicationPresentationHideDock | NSApplicationPresentationHideMenuBar | (1UL << 15)));
        NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
        expanded = NO;
        for (int j=0; j<14; j++) drain();
        assert(!options);
        expanded = YES;
        for (int j=0; j<14; j++) drain();
        assert(options);
        for (int i=0; i<12; i++) {
            [nc postNotificationName:NSWindowDidResizeNotification object:panel];
            foreground = 0;
            [nc postNotificationName:NSWorkspaceDidActivateApplicationNotification object:nil
                userInfo:@{NSWorkspaceApplicationKey:TestWorkspace.sharedWorkspace}];
            assert(!options);
            drain();
            assert(!options);
            foreground = getpid();
            [nc postNotificationName:NSWorkspaceDidActivateApplicationNotification object:nil
                userInfo:@{NSWorkspaceApplicationKey:TestWorkspace.sharedWorkspace}];
            drain();
            assert(options);
            key = NO;
            [nc postNotificationName:NSWindowDidResignKeyNotification object:panel];
            assert(!options);
            key = YES; exposed = NO;
            [nc postNotificationName:NSWindowDidBecomeKeyNotification object:panel];
            drain();
            assert(!options);
            exposed = YES;
            [nc postNotificationName:NSWindowDidChangeOcclusionStateNotification object:panel];
            drain();
            assert(options);
        }
        [nc postNotificationName:NSApplicationWillResignActiveNotification object:nil];
        assert(!options);
        front = NO;
        [NSNotificationCenter.defaultCenter postNotificationName:NSApplicationDidResignActiveNotification object:nil];
        drain();
        assert(options == NSApplicationPresentationDefault);
        visible = NO;
    }
}
"""
with tempfile.TemporaryDirectory() as tmp:
    binary = Path(tmp) / "levels"
    subprocess.run(["clang", "-Wall", "-Werror", "-fblocks", "-x", "objective-c", "-", "-framework",
                    "AppKit", "-framework", "CoreGraphics", "-o", binary], input=fixture, text=True, check=True)
    subprocess.run([binary], check=True, timeout=10)
print("PASS levels, superclass isolation, immersive edges, Cocoa/Win32 minimize and focus restore")
