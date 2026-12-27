"""Exercise the actual ARM registration filter without launching Wine or checking in."""
from pathlib import Path
import os
import plistlib
import subprocess
import tempfile

driver = Path(__file__).with_name("arm_window.m").read_text()
match = driver[driver.index("static BOOL matchesGame"):driver.index("// WineApplication asks")]
register = driver[driver.index("static void registerGameArtwork"):driver.index("__attribute__((constructor))")]
fixture = r"""
#import <AppKit/AppKit.h>
#include <assert.h>
#include <dlfcn.h>
static NSString *key = @"LSBundlePath";
static int calls;
static CFDictionaryRef record(int session, CFDictionaryRef data) {
    NSDictionary *info = (NSDictionary *)data;
    assert(session == -2);
    assert([info[key] isEqualToString:NSProcessInfo.processInfo.environment[@"MIPLAY_GUI_GAME_ICON_BUNDLE"]]);
    assert([info[@"CFBundleDisplayName"] isEqualToString:@"星布谷地"]);
    assert([info[@"CFBundleIdentifier"] isEqualToString:@"dev.miplay.testloader"]);
    assert([info[@"CFBundleExecutable"] isEqualToString:@"loader"]);
    calls++;
    return data;
}
static void *lookup(void *handle, const char *symbol) {
    if (getenv("NO_API")) return NULL;
    if (!strcmp(symbol, "_LSApplicationCheckIn")) return (void *)record;
    if (!strcmp(symbol, "_kLSBundlePathKey")) return &key;
    abort();
}
#define dlsym lookup
""" + match + register + r"""
int main(int argc, char **argv) {
    @autoreleasepool {
        registerGameArtwork();
        assert(calls == atoi(argv[2]));
    }
}
"""
with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    loader = root / "Test.app/Contents/MacOS/loader"
    app = root / "LaunchApps/PetitPlanet.app"
    icon = app / "Contents/Resources/AppIcon.icns"
    for path, identifier, executable in [(loader, "dev.miplay.testloader", "loader"),
                                         (icon, "dev.miplay.game.PetitPlanet", "PetitPlanet")]:
        path.parent.mkdir(parents=True)
        (path.parent.parent / "Info.plist").write_bytes(plistlib.dumps(
            dict(CFBundleIdentifier=identifier, CFBundleExecutable=executable, CFBundlePackageType="APPL")))
    subprocess.run(["clang", "-Wall", "-Werror", "-x", "objective-c", "-", "-framework", "AppKit",
                    "-o", loader], text=True, input=fixture, check=True)
    env = dict(os.environ, MIPLAY_GUI_GAME_EXECUTABLE=r"Z:\game\PetitPlanet.exe",
               MIPLAY_GUI_GAME_ICON_BUNDLE=str(app), MIPLAY_GUI_GAME_NAME="星布谷地")
    def run(count, exe="/game/PetitPlanet.exe", **extra):
        subprocess.run([loader, exe, str(count)], env={**env, **extra}, check=True, timeout=10)
    run(0)
    icon.write_bytes(b"fixture")
    run(1)
    run(0, "/game/helper.exe")
    run(0, NO_API="1")
    run(0, MIPLAY_GUI_GAME_ICON_BUNDLE="")
    app.rename(app.with_name("Other.app"))
    run(0, MIPLAY_GUI_GAME_ICON_BUNDLE=str(app.with_name("Other.app")))
print("PASS icon registration, loader identity and fallbacks")
