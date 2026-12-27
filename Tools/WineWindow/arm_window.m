// Re-export the exact Wine driver for this generation. No loader or PE changes.
#import <AppKit/AppKit.h>
#import "miplay_memory.h"
#import "arm_menu.h"
#include <xlocale.h>
#include <dlfcn.h>

static atomic_int miplay_first_frame_state;
static bool miplay_write_first_frame(NSString* path, double presented_time)
{
    char message[256];
    bool success;
    size_t offset = 0;
    locale_t locale = newlocale(LC_NUMERIC_MASK, "C", NULL);
    int length, fd;

    if (!locale) return false;
    length = snprintf_l(message, sizeof(message), locale,
                        "MIPLAY_FIRST_FRAME pid=%d presented_time=%.9f\n",
                        (int)getpid(), presented_time);
    freelocale(locale);
    if (length <= 0 || (size_t)length >= sizeof(message)) return false;

    fd = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (fd < 0) return errno == EEXIST;

    while (offset < (size_t)length)
    {
        ssize_t written = write(fd, message + offset, (size_t)length - offset);
        if (written < 0 && errno == EINTR) continue;
        if (written <= 0) break;
        offset += (size_t)written;
    }
    success = offset == (size_t)length && fsync(fd) == 0;
    close(fd);
    if (!success) unlink(path.fileSystemRepresentation);
    return success;
}

static void miplay_observe_first_frame(id<CAMetalDrawable> drawable)
{
    const char* filename;
    NSString* path;

    if (!drawable ||
        atomic_load_explicit(&miplay_first_frame_state, memory_order_relaxed))
        return;
    filename = getenv("MIPLAY_FIRST_FRAME_PATH");
    if (!filename || filename[0] != '/') return;
    path = [NSString stringWithUTF8String:filename];
    if (!path) return;

    /* addPresentedHandler copies this block and retains its NSString capture.
     * No layer, view or stack pointer is used after nextDrawable returns. */
    [drawable addPresentedHandler:^(id<MTLDrawable> presented) {
        double time = presented.presentedTime;
        int expected = 0;
        if (!isfinite(time) || time <= 0 ||
            !atomic_compare_exchange_strong_explicit(&miplay_first_frame_state, &expected, 1,
                                                     memory_order_relaxed, memory_order_relaxed))
            return;
        bool wrote = miplay_write_first_frame(path, time);
        atomic_store_explicit(&miplay_first_frame_state, wrote ? 2 : 0, memory_order_relaxed);
    }];
}

// Apply once per layer, before its first drawable. Keep the renderer’s
// normal pool unless the user opts into the two-drawable experiment.
static void configureLowLatency(CAMetalLayer *layer)
{
    static char configured;
    if (objc_getAssociatedObject(layer, &configured)) return;
    @synchronized (layer) {
        if (objc_getAssociatedObject(layer, &configured)) return;
        objc_setAssociatedObject(layer, &configured, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        NSUInteger previous = layer.maximumDrawableCount;
        if (previous == 3) layer.maximumDrawableCount = 2;
        fprintf(stderr, "MiPlay Metal drawable pool: %lu -> %lu\n",
                (unsigned long)previous, (unsigned long)layer.maximumDrawableCount);
    }
}

static void observeFrames(BOOL memory, BOOL firstFrame, BOOL lowLatency)
{
    Class layer = NSClassFromString(@"WineMetalLayer");
    SEL selector = @selector(nextDrawable);
    Method method = layer ? class_getInstanceMethod(layer, selector) : NULL;
    if (!method) return;
    id (*next)(id, SEL) = (void *)method_getImplementation(method);
    IMP replacement = imp_implementationWithBlock(^id(id object) {
        if (lowLatency) configureLowLatency(object);
        // Once the original layer has died its memory monitor cannot accept
        // another layer. Tail-call Wine for the rest of the session. Never
        // restore an IMP here: another component may have chained a hook.
        if ((!firstFrame || atomic_load_explicit(&miplay_first_frame_state, memory_order_relaxed) == 2)
            && (!memory || atomic_load_explicit(&mm_layer_dead, memory_order_acquire)
                || atomic_load_explicit(&mm_state_flag, memory_order_acquire) < 0))
            return next(object, selector);
        id drawable = next(object, selector);
        if (memory) miplay_memory_observe_drawable(drawable);
        if (firstFrame) miplay_observe_first_frame(drawable);
        return drawable;
    });
    class_replaceMethod(layer, selector, replacement, method_getTypeEncoding(method));
}

static BOOL matchesGame(void)
{
    NSDictionary *env = NSProcessInfo.processInfo.environment;
    NSString *target = env[@"MIPLAY_GUI_GAME_EXECUTABLE"];
    NSArray *args = NSProcessInfo.processInfo.arguments;
    if (![target hasPrefix:@"Z:\\"] || args.count < 2) return NO;
    NSString *file = args[1];
    if ([file hasPrefix:@"/"]) file = [@"Z:" stringByAppendingString:file];
    file = [file stringByReplacingOccurrencesOfString:@"/" withString:@"\\"];
    return [file caseInsensitiveCompare:target] == NSOrderedSame;
}

// WineApplication asks its controller before AppKit dispatches the event.
// Route only an actual visible titlebar button through AppKit tracking.
// The button's normal action still reaches WineWindow.windowShouldClose:.
static void installTitlebarTracking(void)
{
    Class controller = NSClassFromString(@"WineApplicationController");
    SEL sel = NSSelectorFromString(@"handleEvent:");
    Method method = controller ? class_getInstanceMethod(controller, sel) : NULL;
    if (!method) return;
    BOOL (*original)(id, SEL, NSEvent *) = (void *)method_getImplementation(method);
    IMP hook = imp_implementationWithBlock(^BOOL(id object, NSEvent *event) {
        if (event.type == NSEventTypeLeftMouseDown && NSApp.active) {
            NSWindow *w = event.window;
            if (w.keyWindow && [w isKindOfClass:NSClassFromString(@"WineWindow")] &&
                !w.attachedSheet && !w.sheetParent &&
                (w.styleMask & NSWindowStyleMaskFullSizeContentView) &&
                !(w.styleMask & NSWindowStyleMaskFullScreen)) {
                for (int i = NSWindowCloseButton; i <= NSWindowZoomButton; ++i) {
                    NSButton *button = [w standardWindowButton:i];
                    if (!button.enabled || button.hiddenOrHasHiddenAncestor || button.window != w) continue;
                    NSPoint point = [button convertPoint:event.locationInWindow fromView:nil];
                    if (![button mouse:point inRect:button.visibleRect]) continue;
                    if (i == NSWindowCloseButton && [[NSProcessInfo.processInfo.environment[@"MIPLAY_GUI_GAME_EXECUTABLE"] lowercaseString] hasSuffix:@"zenlesszonezero.exe"]) {
                        // A borderless client can consume WM_CLOSE. Use the same
                        // cancellable Wine quit handshake as Command-Q on release.
                        [button highlight:YES];
                        NSEvent *up = [NSApp nextEventMatchingMask:NSEventMaskLeftMouseUp
                            untilDate:[NSDate dateWithTimeIntervalSinceNow:3] inMode:NSEventTrackingRunLoopMode dequeue:YES];
                        [button highlight:NO];
                        if (up && up.window == w && w.visible && NSApp.active &&
                            [button mouse:[button convertPoint:up.locationInWindow fromView:nil] inRect:button.bounds])
                            dispatch_async(dispatch_get_main_queue(), ^{ [NSApp terminate:nil]; });
                    } else [button mouseDown:event];
                    return YES;
                }
            }
        }
        return original(object, sel, event);
    });
    class_replaceMethod(controller, sel, hook, method_getTypeEncoding(method));
}

// The signed Wine loader has one shared Info.plist. Publish the game name
// only on this process's LaunchServices registration, never on disk.
static void publishGameName(NSString *name)
{
    if (!name.length) return;
    NSProcessInfo.processInfo.processName = name;
    CFTypeRef (*current)(void) = dlsym(RTLD_DEFAULT, "_LSGetCurrentApplicationASN");
    OSStatus (*setItem)(int, CFTypeRef, CFStringRef, CFTypeRef, CFTypeRef *) =
        dlsym(RTLD_DEFAULT, "_LSSetApplicationInformationItem");
    CFStringRef *key = dlsym(RTLD_DEFAULT, "_kLSDisplayNameKey");
    CFTypeRef asn = current ? current() : NULL;
    if (asn && setItem && key && *key) {
        OSStatus result = setItem(-2, asn, *key, (CFStringRef)name, NULL);
        if (result) fprintf(stderr, "MiPlay game name update failed (%d)\n", (int)result);
    }
}

static void installGameIcon(NSImage *icon)
{
    if (!icon.isValid) return;
    // Wine caches its own icon and replays it during activation. Keep both
    // the cached image and AppKit's public application image game-specific.
    Class controller = NSClassFromString(@"WineApplicationController");
    SEL setter = NSSelectorFromString(@"setApplicationIcon:");
    SEL shared = NSSelectorFromString(@"sharedController");
    Method method = controller ? class_getInstanceMethod(controller, setter) : NULL;
    if (method && [controller respondsToSelector:shared]) {
        void (*original)(id, SEL, NSImage *) = (void *)method_getImplementation(method);
        IMP hook = imp_implementationWithBlock(^(id object, NSImage *ignored) {
            original(object, setter, icon);
            NSApp.applicationIconImage = icon;
            [NSApp.dockTile display];
        });
        class_replaceMethod(controller, setter, hook, method_getTypeEncoding(method));
        id instance = [controller performSelector:shared];
        if (instance) original(instance, setter, icon);
    }
    void (^refresh)(NSNotification *) = ^(NSNotification *note) {
        NSApp.applicationIconImage = icon;
        [NSApp.dockTile display];
    };
    for (NSString *name in @[NSApplicationDidFinishLaunchingNotification, NSApplicationDidBecomeActiveNotification])
        [[NSNotificationCenter defaultCenter] addObserverForName:name object:NSApp queue:nil usingBlock:refresh];
    refresh(nil);
}

// Mirror WineForge's focus-reconcile patch for Petit Planet's ARM driver.
// Let Wine deliver windowDidBecomeKey normally. Never synthesize input,
// activate a background process or replace a key login/IME window.
static void reconcilePlanetFocus(void)
{
    if (!NSApp.active || NSApp.hidden || NSApp.keyWindow || NSApp.modalWindow) return;
    Class controller = NSClassFromString(@"WineApplicationController");
    SEL shared = NSSelectorFromString(@"sharedController");
    SEL front = NSSelectorFromString(@"frontWineWindow");
    if (![controller respondsToSelector:shared]) return;
    id instance = [controller performSelector:shared];
    if (![instance respondsToSelector:front]) return;
    NSWindow *w = [instance performSelector:front];
    if (![w isKindOfClass:NSClassFromString(@"WineWindow")] || !w.visible || w.miniaturized ||
        !w.onActiveSpace || !w.canBecomeKeyWindow || w.attachedSheet || w.sheetParent) return;
    SEL disabled = NSSelectorFromString(@"disabled");
    if (![w respondsToSelector:disabled]) return;
    BOOL (*isDisabled)(id, SEL) = (void *)[w methodForSelector:disabled];
    if (isDisabled(w, disabled)) return;
    [w makeKeyWindow];
    fprintf(stderr, "MiPlay Petit Planet: restored key window=%d\n", w.keyWindow);

}

static void watchPlanetFocus(void)
{
    static BOOL queued;
    void (^schedule)(NSNotification *) = ^(NSNotification *note) {
        if (queued) return;
        queued = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 80 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            reconcilePlanetFocus();
            queued = NO;
        });
    };
    for (NSString *event in @[NSApplicationDidBecomeActiveNotification, NSWindowDidResignKeyNotification,
            NSWindowDidBecomeMainNotification, NSWindowDidChangeOcclusionStateNotification,
            NSWindowDidDeminiaturizeNotification, NSWindowDidEnterFullScreenNotification,
            NSWindowDidExitFullScreenNotification, NSWindowDidEndSheetNotification, NSWindowWillCloseNotification])
        [[NSNotificationCenter defaultCenter] addObserverForName:event object:nil
            queue:NSOperationQueue.mainQueue usingBlock:schedule];
    // Stage Manager may keep a newly created window in the strip, so its
    // occlusion state need not change until the user manually selects it.
    __block unsigned remaining = 90;
    [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *timer) {
        if (!--remaining) [timer invalidate];
        for (NSWindow *w in NSApp.windows) {
            if (![w isKindOfClass:NSClassFromString(@"WineWindow")] || !w.visible || w.miniaturized ||
                w.frame.size.width < 480 || w.frame.size.height < 300) continue;
            [timer invalidate];
            NSRunningApplication *front = NSWorkspace.sharedWorkspace.frontmostApplication;
            if (!NSApp.active && [front.bundleIdentifier isEqualToString:@"SteveTan.MiPlay"])
                [NSRunningApplication.currentApplication activateWithOptions:0];
            schedule(nil);
            break;
        }
    }];
    schedule(nil);

    // Unity can miss the initial Windows activation even when AppKit has a
    // key window. Reconcile Wine's foreground HWND once at first movement.
    // These Wine callbacks update the Windows foreground queue only.
    Class wine = NSClassFromString(@"WineWindow");
    SEL keyDown = @selector(keyDown:);
    Method method = wine ? class_getInstanceMethod(wine, keyDown) : NULL;
    if (!method) return;
    void (*original)(id, SEL, NSEvent *) = (void *)method_getImplementation(method);
    __block BOOL pending = YES;
    IMP hook = imp_implementationWithBlock(^(NSWindow<NSWindowDelegate> *w, NSEvent *event) {
        if (pending && event.type == NSEventTypeKeyDown && !event.isARepeat &&
            !(event.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagControl | NSEventModifierFlagOption)) &&
            (event.keyCode == 0 || event.keyCode == 1 || event.keyCode == 2 || event.keyCode == 13) &&
            NSApp.active && w.keyWindow && w.visible && !w.sheetParent && !w.attachedSheet && !NSApp.modalWindow &&
            w.frame.size.width >= 480 && w.frame.size.height >= 300 &&
            ![w.firstResponder isKindOfClass:NSTextView.class] &&
            [w respondsToSelector:@selector(windowDidResignKey:)] &&
            [w respondsToSelector:@selector(windowDidBecomeKey:)]) {
            pending = NO;
            [w windowDidResignKey:[NSNotification notificationWithName:NSWindowDidResignKeyNotification object:w]];
            if (NSApp.active && w.keyWindow)
                [w windowDidBecomeKey:[NSNotification notificationWithName:NSWindowDidBecomeKeyNotification object:w]];
            fprintf(stderr, "MiPlay Petit Planet: initial Wine focus reconciled\n");
        }
        original(w, keyDown, event);
    });
    class_replaceMethod(wine, keyDown, hook, method_getTypeEncoding(method));
}

// macOS 27 composites Mission Control badges below Wine's status-level
// fullscreen surface. Follow macos27-mission-control.patch for ordinary
// fullscreen windows only. Leave captured displays and native Spaces alone.
// Stage Manager can leave a key Wine window "visible" in its strip.
// Query only our own window, using WindowServer's composited dimensions.
static BOOL presentedAtScreenSize(NSWindow *window)
{
    if (window.windowNumber <= 0) return NO;
    NSArray *rows = (NSArray *)CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow,
                                                        (CGWindowID)window.windowNumber);
    NSDictionary *row = rows.firstObject;
    CGRect bounds;
    NSSize size = window.screen.frame.size;
    BOOL shown = [row[(id)kCGWindowIsOnscreen] boolValue] &&
        CGRectMakeWithDictionaryRepresentation((CFDictionaryRef)row[(id)kCGWindowBounds], &bounds) &&
        bounds.size.width >= size.width - 1 && bounds.size.height >= size.height - 1;
    [rows release];
    return shown;
}

static void installGameWindowLevels(void)
{
    Class wine = NSClassFromString(@"WineWindow");
    SEL minimum = NSSelectorFromString(@"minimumLevelForActive:");
    Method method = wine ? class_getInstanceMethod(wine, minimum) : NULL;
    if (!method) return;
    NSInteger (*original)(id, SEL, BOOL) = (void *)method_getImplementation(method);
    BOOL (^wineFullscreen)(NSWindow *) = ^BOOL(NSWindow *window) {
        if (window.styleMask & NSWindowStyleMaskFullScreen) return NO;
        NSInteger level = original(window, minimum, YES);
        return level == NSStatusWindowLevel + 1 || level == NSStatusWindowLevel + 2;
    };
    // TOPMOST games receive a separate Dock floor even when inactive.
    // Normalize only the three Wine-generated levels on fullscreen surfaces.
    // Replace on WineWindow, never on its NSPanel superclass.
    SEL setter = @selector(setLevel:);
    Method setLevel = class_getInstanceMethod(wine, setter);
    if (!setLevel) return;
    void (*assignLevel)(id, SEL, NSInteger) = (void *)method_getImplementation(setLevel);
    IMP hook = imp_implementationWithBlock(^(NSWindow *window, NSInteger level) {
        if ((level == NSStatusWindowLevel + 1 || level == NSStatusWindowLevel + 2 ||
             level == kCGDockWindowLevel + 1) && wineFullscreen(window))
            level = NSNormalWindowLevel;
        assignLevel(window, setter, level);
    });
    class_replaceMethod(wine, setter, hook, method_getTypeEncoding(setLevel));

    static BOOL queued, ownsPresentation, trackingFullscreen;
    const NSApplicationPresentationOptions hidden = NSApplicationPresentationHideDock |
                                                     NSApplicationPresentationHideMenuBar |
                                                     (NSApplicationPresentationOptions)(1UL << 15); // macOS 27 DisableScreenCornerInteractions
    void (^restore)(void) = ^{
        if (!pthread_main_np() || atomic_load(&gameTerminating)) return;
        if (!ownsPresentation) return;
        ownsPresentation = NO;
        if (NSApp.presentationOptions == hidden)
            NSApp.presentationOptions = NSApplicationPresentationDefault;
    };
    void (^refresh)(NSNotification *) = ^(NSNotification *note) {
        if (queued) return;
        queued = YES;
        dispatch_async(dispatch_get_main_queue(), ^{
            queued = NO;
            if (!pthread_main_np() || atomic_load(&gameTerminating)) return;
            NSApplicationPresentationOptions current = NSApp.presentationOptions;
            if (ownsPresentation && current != hidden) ownsPresentation = NO;
            if (current != NSApplicationPresentationDefault && !ownsPresentation) return;
            NSWindow *window = NSApp.keyWindow;
            BOOL covering = NSApp.active && !NSApp.hidden &&
                NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier == getpid() &&
                [window isKindOfClass:wine] && window.visible && !window.miniaturized &&
                window.onActiveSpace && (window.occlusionState & NSWindowOcclusionStateVisible) &&
                window.screen && !(window.styleMask & NSWindowStyleMaskTitled) && wineFullscreen(window) &&
                NSContainsRect(NSInsetRect(window.frame, -1, -1), window.screen.frame);
            trackingFullscreen = covering;
            if (covering) covering = presentedAtScreenSize(window);
            if (covering && !ownsPresentation) {
                ownsPresentation = YES;
                NSApp.presentationOptions = hidden;
            } else if (!covering && ownsPresentation) {
                restore();
            }
        });
    };
    // AppKit ignores miniaturize: while HideDock is in effect. Restore
    // synchronously before both Cocoa and Windows minimize requests.
    SEL minimize = @selector(miniaturize:);
    Method mini = class_getInstanceMethod(wine, minimize);
    if (mini) {
        void (*originalMini)(id, SEL, id) = (void *)method_getImplementation(mini);
        IMP beforeMini = imp_implementationWithBlock(^(NSWindow *w, id sender) {
            restore();
            originalMini(w, minimize, sender);
            refresh(nil);
        });
        class_replaceMethod(wine, minimize, beforeMini, method_getTypeEncoding(mini));
    }
    // CX Preview 20261211 macdrv_cocoa.h. The driver calls super directly
    // for Windows-originated requests, bypassing WineWindow.miniaturize:.
    struct macdrv_window_state {
        unsigned disabled:1, no_foreground:1, floating:1, excluded_by_expose:1,
                 excluded_by_cycle:1, minimized:1, minimized_valid:1, maximized:1;
    };
    SEL setState = NSSelectorFromString(@"setMacDrvState:");
    Method stateMethod = class_getInstanceMethod(wine, setState);
    if (stateMethod) {
        void (*set)(id, SEL, const struct macdrv_window_state *) = (void *)method_getImplementation(stateMethod);
        IMP beforeState = imp_implementationWithBlock(^(NSWindow *w, const struct macdrv_window_state *state) {
            BOOL minimizing = state && state->minimized_valid && state->minimized;
            if (minimizing) restore();
            set(w, setState, state);
            refresh(nil);
        });
        class_replaceMethod(wine, setState, beforeState, method_getTypeEncoding(stateMethod));
    }
    // Stage transitions may complete without another AppKit notification.
    NSTimer *check = [NSTimer timerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *timer) {
        if (atomic_load(&gameTerminating)) { [timer invalidate]; return; }
        if (trackingFullscreen) refresh(nil);
    }];
    [NSRunLoop.mainRunLoop addTimer:check forMode:NSRunLoopCommonModes];
    // Release before AppKit hands off the menu bar. Wine may stop pumping
    // its main queue in the background, or keep reporting an active app.
    for (NSString *event in @[NSApplicationWillResignActiveNotification, NSApplicationDidResignActiveNotification,
                              NSWindowDidResignKeyNotification])
        [NSNotificationCenter.defaultCenter addObserverForName:event object:nil
            queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
                restore();
            }];
    [NSWorkspace.sharedWorkspace.notificationCenter addObserverForName:NSWorkspaceDidActivateApplicationNotification
        object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            NSRunningApplication *app = note.userInfo[NSWorkspaceApplicationKey];
            if (app.processIdentifier != getpid()) restore();
            refresh(nil);
        }];
    for (NSString *event in @[NSApplicationDidBecomeActiveNotification,
         NSApplicationDidHideNotification, NSApplicationDidUnhideNotification, NSWindowDidBecomeKeyNotification,
         NSWindowDidChangeOcclusionStateNotification, NSWindowDidResizeNotification,
         NSWindowDidMoveNotification, NSWindowDidChangeScreenNotification, NSWindowDidMiniaturizeNotification, NSWindowDidDeminiaturizeNotification,
         NSWindowWillCloseNotification, NSWindowDidExitFullScreenNotification])
        [[NSNotificationCenter defaultCenter] addObserverForName:event object:nil queue:NSOperationQueue.mainQueue usingBlock:refresh];
    // A style-only Unity switch can leave the backing dimensions unchanged.
    [NSNotificationCenter.defaultCenter addObserverForName:NSWindowDidUpdateNotification object:nil
        queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            if (ownsPresentation && [note.object isKindOfClass:wine] &&
                ([note.object styleMask] & NSWindowStyleMaskTitled)) refresh(nil);
        }];
    refresh(nil);
}

static void buttons(NSWindow *window, BOOL hidden)
{
    for (int i = NSWindowCloseButton; i <= NSWindowZoomButton; i++) {
        NSButton *button = [window standardWindowButton:i];
        if (button && button.hidden != hidden) button.hidden = hidden;
    }
}

static void updateWindows(void)
{
    static NSInteger hoverWindow;
    static double hoverStart;
    static BOOL blocked;
    Class wine = NSClassFromString(@"WineWindow");
    if (!wine) return;
    NSInteger candidate = 0;
    double now = NSProcessInfo.processInfo.systemUptime;
    for (NSWindow *w in NSApp.windows) {
        if (![w isKindOfClass:wine] || !w.visible || w.sheetParent || !w.contentView) continue;
        NSWindowStyleMask mask = w.styleMask;
        if (mask & NSWindowStyleMaskFullScreen) {
            buttons(w, NO);
            continue;
        }
        if (!(mask & NSWindowStyleMaskTitled) || !(mask & NSWindowStyleMaskClosable) ||
            w.frame.size.width < 480 || w.frame.size.height < 300) continue;
        if (!(mask & NSWindowStyleMaskFullSizeContentView)) w.styleMask = mask | NSWindowStyleMaskFullSizeContentView;
        if (!w.titlebarAppearsTransparent) w.titlebarAppearsTransparent = YES;
        if (w.titleVisibility != NSWindowTitleHidden) w.titleVisibility = NSWindowTitleHidden;
        NSPoint p = NSEvent.mouseLocation;
        NSRect corner = NSMakeRect(NSMinX(w.frame), NSMaxY(w.frame)-36, 88, 36);
        BOOL inside = NSApp.active && w.keyWindow && NSPointInRect(p, corner);
        if (inside) {
            candidate = w.windowNumber;
            if (candidate != hoverWindow) { hoverStart = now; blocked = NO; }
            if (NSEvent.pressedMouseButtons && now-hoverStart < 1.5) blocked = YES;
        }
        buttons(w, !inside || blocked || now-hoverStart < 1.5);
    }
    hoverWindow = candidate;
}

// Mission Control and Force Quit resolve artwork from the initial LS
// registration. Keep the signed loader's own identifier and executable.
static void registerGameArtwork(void)
{
    NSDictionary *env = NSProcessInfo.processInfo.environment;
    NSString *path = env[@"MIPLAY_GUI_GAME_ICON_BUNDLE"];
    NSString *name = env[@"MIPLAY_GUI_GAME_NAME"];
    if (!path.isAbsolutePath || !name.length || !matchesGame()) return;
    NSString *game = path.lastPathComponent.stringByDeletingPathExtension;
    NSString *identifier = [@"dev.miplay.game." stringByAppendingString:game];
    if (![path.pathExtension isEqualToString:@"app"] ||
        ![path.stringByDeletingLastPathComponent.lastPathComponent isEqualToString:@"LaunchApps"] ||
        ![[NSBundle bundleWithPath:path].bundleIdentifier isEqualToString:identifier] ||
        ![[NSFileManager defaultManager] isReadableFileAtPath:
            [path stringByAppendingPathComponent:@"Contents/Resources/AppIcon.icns"]]) return;

    CFDictionaryRef (*checkIn)(int, CFDictionaryRef) = dlsym(RTLD_DEFAULT, "_LSApplicationCheckIn");
    NSString **key = dlsym(RTLD_DEFAULT, "_kLSBundlePathKey");
    NSDictionary *loader = NSBundle.mainBundle.infoDictionary;
    if (!checkIn || !key || !*key || !loader) return;
    NSMutableDictionary *info = [NSMutableDictionary dictionaryWithDictionary:loader];
    info[*key] = path;
    info[@"CFBundleDisplayName"] = name;
    NSDictionary *result = (NSDictionary *)checkIn(-2, (CFDictionaryRef)info);
    fprintf(stderr, "MiPlay ARM icon registration: %s\n",
            [result[*key] isEqualToString:path] ? "game" : "fallback");
}

__attribute__((constructor)) static void installWindowSupport(void)
{
    @autoreleasepool { registerGameArtwork(); }
    dispatch_async(dispatch_get_main_queue(), ^{
        @autoreleasepool {
            if (!matchesGame()) return;
            NSDictionary *env = NSProcessInfo.processInfo.environment;
            NSString *exe = [env[@"MIPLAY_GUI_GAME_EXECUTABLE"] stringByReplacingOccurrencesOfString:@"\\" withString:@"/"];
            if ([exe.lastPathComponent.lowercaseString isEqualToString:@"petitplanet.exe"]) watchPlanetFocus();
            if (@available(macOS 27, *)) {
                if (env[@"MIPLAY_GUI_GAME_ICON_BUNDLE"]) {
                    if ([exe.lastPathComponent.lowercaseString isEqualToString:@"zenlesszonezero.exe"] &&
                        NSProcessInfo.processInfo.operatingSystemVersion.majorVersion == 27) {
                        watchGameTermination();
                        BOOL guarded = installMenuDeliveryGuard(NSMenu.class);
                        fprintf(stderr, "MiPlay ZZZ menu delivery: %s\n", guarded ? "main run loop" : "unsupported");
                    }
                    installGameWindowLevels();
                }
            }
            BOOL firstFrame = env[@"MIPLAY_FIRST_FRAME_PATH"] != nil;
            BOOL memory = env[@"MIPLAY_MEMORY_DIRECTORY"] != nil;
            BOOL lowLatency = [env[@"MIPLAY_GUI_GAME_LOW_LATENCY"] isEqualToString:@"1"];
            if (memory || firstFrame || lowLatency) observeFrames(memory, firstFrame, lowLatency);
            NSString *name = env[@"MIPLAY_GUI_GAME_NAME"];
            if (name.length) NSProcessInfo.processInfo.processName = name;
            [[NSNotificationCenter defaultCenter] addObserverForName:NSApplicationDidFinishLaunchingNotification
                object:nil queue:nil usingBlock:^(NSNotification *notification) { publishGameName(name); }];
            [[NSNotificationCenter defaultCenter] addObserverForName:NSApplicationDidBecomeActiveNotification
                object:nil queue:nil usingBlock:^(NSNotification *notification) { publishGameName(name); }];
            if (NSApp.running) publishGameName(name);
            NSString *path = env[@"MIPLAY_GUI_GAME_ICON"];
            NSImage *icon = path ? [[[NSImage alloc] initWithContentsOfFile:path] autorelease] : nil;
            installGameIcon(icon);
            BOOL immersive = [env[@"MIPLAY_HIDDEN_TITLEBAR"] isEqualToString:@"1"];
            /* The GUI app and wineserver may use 16K while Wine uses 4K.
             * Report the page size from the game itself, before first present. */
            fprintf(stderr, "MiPlay ARM window: %s, Metal layer: %s, pid=%d page_size=%d\n",
                    immersive ? "immersive" : "standard", NSClassFromString(@"WineMetalLayer") ? "available" : "unavailable",
                    (int)getpid(), getpagesize());
            if (!immersive) return;
            installTitlebarTracking();
            NSTimer *timer = [NSTimer timerWithTimeInterval:0.15 repeats:YES block:^(NSTimer *t) {
                if (atomic_load(&gameTerminating)) { [t invalidate]; return; }
                updateWindows();
            }];
            [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
            updateWindows();
        }
    });
}
