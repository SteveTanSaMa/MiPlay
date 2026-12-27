"""Exercise WineWindow's patched methods on an offscreen AppKit panel."""
from pathlib import Path
import subprocess
import tempfile

patch = Path(__file__).with_name("wineforge-hidden-titlebar.patch").read_text()
body = patch[patch.index("+static BOOL miplay_hidden_titlebar_enabled"):].split("+@end", 1)[0]
methods = "\n".join(line[1:] for line in body.splitlines() if line.startswith("+"))
flags = patch[patch.index("+static BOOL miplay_cursor_modifier"):].split("+@interface", 1)[0]
modifier = "\n".join(line[1:] for line in flags.splitlines() if line.startswith("+"))
click = patch[patch.index("+            /* During capture"):].split("+            if ((type", 1)[0]
dispatch = "\n".join(line[1:] for line in click.splitlines() if line.startswith("+"))
fixture = r"""
#import <Cocoa/Cocoa.h>
#include <assert.h>
#import <IOKit/hidsystem/ev_keymap.h>
""" + modifier + r"""
@interface WineWindow : NSPanel {
    BOOL miplayHoverPending, miplayButtonsShown;
}
@end
@implementation WineWindow
@end
""" + methods + r"""
@end
// Exercise the real captured-click branch without closing the fixture.
static BOOL dispatchClick(NSEvent *anEvent, WineWindow *mouseCaptureWindow)
{
    NSArray *windowsBeingDragged = @[];
    NSEventType type = anEvent.type;
""" + dispatch + r"""
    return NO;
}
static NSUInteger clicks;
@interface ProbeButton : NSButton
@end
@implementation ProbeButton
- (void)mouseDown:(NSEvent *)event
{
    assert(!(event.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagControl)));
    ++clicks;
}
@end
static NSPoint cursor;
@interface HoverPanel : WineWindow
@end
@implementation HoverPanel
- (BOOL)isKeyWindow { return YES; }
- (BOOL)miplayCanReveal { return YES; }
- (NSPoint)mouseLocationOutsideOfEventStream { return cursor; }
@end
@interface ClickPanel : HoverPanel
@end
@implementation ClickPanel
- (NSButton *)miplayWindowButton:(NSPoint)p
{
    static ProbeButton *probe;
    if (!probe) probe = [[ProbeButton alloc] init];
    return p.x == 14 ? probe : nil;
}
@end
static NSEvent *press(WineWindow *panel, CGFloat x, NSEventModifierFlags flags)
{
    return [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown location:NSMakePoint(x,585)
        modifierFlags:flags timestamp:0 windowNumber:panel.windowNumber context:nil
        eventNumber:1 clickCount:1 pressure:1];
}
static void waitFor(double duration)
{
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:duration]];
}
int main(void)
{
    @autoreleasepool {
        assert(miplay_cursor_modifier(NX_DEVICELCMDKEYMASK));
        assert(miplay_cursor_modifier(NX_DEVICELCTLKEYMASK));
        assert(!miplay_cursor_modifier(NX_DEVICERCMDKEYMASK | NX_DEVICERCTLKEYMASK));
        assert(!miplay_cursor_modifier(0));
        setenv("MIPLAY_HIDDEN_TITLEBAR", "1", 1);
        [NSApplication sharedApplication];
        WineWindow *window = [[WineWindow alloc] initWithContentRect:NSMakeRect(0,0,800,600)
            styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
        miplay_apply_hidden_titlebar(window);
        assert(!(window.styleMask & NSWindowStyleMaskFullSizeContentView));
        window.styleMask = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                           NSWindowStyleMaskResizable | NSWindowStyleMaskMiniaturizable;
        miplay_apply_hidden_titlebar(window);
        assert(!window.isKeyWindow && window.titlebarAppearsTransparent);
        assert(window.titleVisibility == NSWindowTitleHidden);
        assert(window.styleMask & NSWindowStyleMaskFullSizeContentView);
        [window.contentView.superview layoutSubtreeIfNeeded];
        assert([window standardWindowButton:NSWindowCloseButton].hidden);
        window = [[HoverPanel alloc] initWithContentRect:NSMakeRect(0,0,800,600)
            styleMask:window.styleMask backing:NSBackingStoreBuffered defer:NO];
        miplay_apply_hidden_titlebar(window);
        [window.contentView.superview layoutSubtreeIfNeeded];
        NSButton *close = [window standardWindowButton:NSWindowCloseButton];
        cursor = NSMakePoint(14,585);
        [window miplayUpdateHover:cursor];
        waitFor(0.2);
        assert(close.hidden && ![window miplayWindowButton:cursor]);
        [window miplayEndHover]; // game click
        waitFor(1.45);
        assert(close.hidden);
        [window miplayUpdateHover:cursor];
        waitFor(1.3);
        assert(close.hidden);
        waitFor(0.35);
        assert(!close.hidden);
        for (NSWindowButton kind = NSWindowCloseButton; kind <= NSWindowZoomButton; kind++) {
            NSButton *button = [window standardWindowButton:kind];
            assert(button);
            NSPoint p = [button convertPoint:NSMakePoint(NSMidX(button.bounds), NSMidY(button.bounds)) toView:nil];
            assert([window miplayWindowButton:p]);
            button.hidden = YES;
            assert(![window miplayWindowButton:p]);
            button.hidden = NO;
        }
        [window miplayUpdateHover:NSMakePoint(70,585)];
        assert(!close.hidden);
        [window miplayUpdateHover:NSMakePoint(120,590)];
        assert(close.hidden);
        [window miplayUpdateHover:cursor];
        waitFor(1.65);
        assert(!close.hidden);
        cursor = NSMakePoint(-10,610);
        waitFor(0.25);
        assert(close.hidden);
        assert(![window miplayWindowButton:NSMakePoint(120,590)]);
        assert(![window miplayWindowButton:NSMakePoint(400,300)]);
        WineWindow *panel = [[ClickPanel alloc] initWithContentRect:NSMakeRect(0,0,800,600)
            styleMask:window.styleMask backing:NSBackingStoreBuffered defer:NO];
        NSUInteger cmd = NX_DEVICELCMDKEYMASK | NSEventModifierFlagCommand;
        NSUInteger ctrl = NX_DEVICELCTLKEYMASK | NSEventModifierFlagControl;
        assert(dispatchClick(press(panel,14,cmd),panel));
        assert(dispatchClick(press(panel,14,ctrl),panel));
        assert(!dispatchClick(press(panel,14,0),panel));
        assert(!dispatchClick(press(panel,14,cmd),window));
        assert(!dispatchClick(press(panel,100,ctrl),panel));
        assert(clicks == 2);
    }
}
"""
with tempfile.TemporaryDirectory() as tmp:
    src = Path(tmp) / "panel.m"
    src.write_text(fixture)
    subprocess.run(["clang", str(src), "-framework", "Cocoa", "-o", str(src.with_suffix(""))], check=True)
    subprocess.run([str(src.with_suffix(""))], check=True, timeout=15)
