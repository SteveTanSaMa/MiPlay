"""Exercise the ARM adapter's AppKit behavior without moving the user's pointer."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parent
source = (root / "arm_window.m").read_text()
methods = source[source.index("static void buttons"):source.index("static void registerGameArtwork")]
methods = (methods.replace("NSApp.windows", "@[panel]").replace("NSApp.active", "active")
           .replace("w.keyWindow", "focused").replace("!w.visible", "NO")
           .replace("NSEvent.mouseLocation", "point").replace("NSEvent.pressedMouseButtons", "pressed")
           .replace("NSProcessInfo.processInfo.systemUptime", "clockTime")
           .replace("NSWindowStyleMask mask = w.styleMask;", "NSWindowStyleMask mask = w.styleMask | fullscreen;"))
fixture = r"""
#import <AppKit/AppKit.h>
#include <assert.h>
@interface WineWindow : NSPanel
@end
@implementation WineWindow
@end
static WineWindow *panel;
static BOOL active = YES, focused = YES, pressed;
static NSPoint point;
static double clockTime;
static NSWindowStyleMask fullscreen;
""" + methods + r"""
static void check(double time, BOOL hidden) {
    clockTime = time;
    updateWindows();
    for (int i = NSWindowCloseButton; i <= NSWindowZoomButton; i++) {
        NSButton *b = [panel standardWindowButton:i];
        assert(b && b.hidden == hidden);
    }
}
int main(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        panel = [[WineWindow alloc] initWithContentRect:NSMakeRect(50,50,860,540)
            styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskClosable|NSWindowStyleMaskMiniaturizable|NSWindowStyleMaskResizable
            backing:NSBackingStoreBuffered defer:NO];
        check(0, YES);
        assert(panel.titlebarAppearsTransparent && panel.titleVisibility == NSWindowTitleHidden);
        assert(panel.styleMask & NSWindowStyleMaskFullSizeContentView);
        point = NSMakePoint(NSMinX(panel.frame)+12, NSMaxY(panel.frame)-14);
        check(1, YES); check(2.49, YES); check(2.5, NO);
        focused = NO; check(2.6, YES);
        focused = YES; check(3, YES); pressed = YES; check(3.5, YES);
        pressed = NO; check(5, YES);
        active = NO; check(6, YES); active = YES; check(7, YES); check(9, NO);
        point = NSZeroPoint; check(10, YES);
        fullscreen = NSWindowStyleMaskFullScreen; check(11, NO);
        fullscreen = 0; check(12, YES);
    }
}
"""
with tempfile.TemporaryDirectory() as directory:
    binary = Path(directory) / "Window"
    subprocess.run(["clang", "-Wall", "-Werror", "-x", "objective-c", "-", "-framework", "AppKit",
                    "-o", binary], input=fixture, text=True, check=True)
    subprocess.run([binary], check=True, timeout=10)
print("PASS immersive titlebar, hover, click cancellation, focus, fullscreen")
