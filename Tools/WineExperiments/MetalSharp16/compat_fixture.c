/* The .inc files are actual functions from the pinned Git object, extracted
 * before and after the patches. No system window, Wine server or game is used. */
#include <assert.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <wchar.h>
#include <wctype.h>
#include "wine/list.h"

typedef int BOOL;
#define TRUE 1
#define FALSE 0
#define ERR(...)
#define TRACE(...)
#define ARRAY_SIZE(a) (sizeof(a) / sizeof((a)[0]))

/* Model the message queue and drawing buffers. Use Wine's actual locking
 * checks, flush decisions, and damage reset condition. */
typedef struct { int left, top, right, bottom; } RECT;
typedef struct { unsigned bmiColors[256]; } BITMAPINFO;
typedef intptr_t LPARAM;
struct window_surface;
struct surface_ops {
    BOOL (*flush)(struct window_surface *, const RECT *, const RECT *, const BITMAPINFO *,
                  const void *, BOOL, const BITMAPINFO *, const void *);
};
struct window_surface { RECT rect, bounds; const struct surface_ops *funcs; int hwnd; };
struct shm_window_surface { struct window_surface header; int section, parent; BITMAPINFO info; };
struct flush_shm_surface_params { int section, hwnd; BITMAPINFO info; RECT bounds; };
static pthread_mutex_t user_mutex;
static unsigned int user_lock_rec, user_lock_thread;
static int sends, invalid_sends, delivered, surface_locks;
static unsigned int caller = 1;
#define GetCurrentThreadId() caller
#define FIELD_OFFSET(type, member) offsetof(type, member)
#define get_shm_surface(s) ((struct shm_window_surface *)(s))
#define HandleToLong(h) (h)
#define SMTO_ABORTIFHUNG 2
#define SMTO_BLOCK 1
#define WM_WINE_FLUSHSHMSURFACE 0x80000011u
#define window_surface_lock(s) (++surface_locks)
#define window_surface_unlock(s) (--surface_locks)
#define window_surface_get_color(s, info) ((void *)(s))
#define window_surface_get_shape(s, info) NULL
#define update_surface_shape(...) FALSE
#define OffsetRect(rect, x, y) assert(!(x) && !(y))
#define reset_bounds(r) (*(r) = (RECT){0})
static BOOL intersect_rect(RECT *out, const RECT *area, const RECT *dirty)
{
    assert(area->right == 64 && area->bottom == 48);
    *out = *dirty;
    return dirty->right > dirty->left && dirty->bottom > dirty->top;
}
static BOOL send_message_timeout(int parent, unsigned msg, int unused, LPARAM data, int flags, int timeout, int ansi)
{
    const struct flush_shm_surface_params *params = (const void *)data;
    assert(parent == 2 && msg == WM_WINE_FLUSHSHMSURFACE && params->hwnd == 1);
    assert(params->bounds.right == 64 && flags == (SMTO_ABORTIFHUNG | SMTO_BLOCK) && timeout == 500);
    /* Count the original assertion condition instead of killing the test. */
    if (user_lock_thread == caller) ++invalid_sends;
    ++sends;
    return delivered;
}
#include "surfaces.inc"

static void test_surface(void)
{
    pthread_mutexattr_t attr;
    assert(!pthread_mutexattr_init(&attr));
    assert(!pthread_mutexattr_settype(&attr, PTHREAD_MUTEX_RECURSIVE));
    assert(!pthread_mutex_init(&user_mutex, &attr));
    assert(!pthread_mutexattr_destroy(&attr));
    const struct surface_ops ops = {shm_surface_flush};
    struct shm_window_surface child = {.header = {{0,0,64,48}, {0,0,63,43}, &ops, 1}, .parent = 2};
    user_lock();
    user_lock();
    window_surface_flush(&child.header);
    user_unlock();
    window_surface_flush(&child.header);
    assert(invalid_sends == (PATCHED ? 0 : 2) && child.header.bounds.right == 63);
    caller = 2; /* Another thread's ownership must not defer this caller. */
    window_surface_flush(&child.header);
    assert(sends == invalid_sends + 1);
    caller = 1;
    user_unlock();
    user_check_not_lock();
    window_surface_flush(&child.header); /* Parent timeout, keep the damage. */
    assert(child.header.bounds.right == 63);
    delivered = 1;
    window_surface_flush(&child.header);
    window_surface_flush(&child.header); /* No duplicate delivery. */
    assert(sends == invalid_sends + 3 && !child.header.bounds.right && !surface_locks);
    assert(!pthread_mutex_destroy(&user_mutex));
}

typedef uint64_t ULONGLONG;
typedef struct { int64_t QuadPart; } LARGE_INTEGER;
enum { ABS_TIMER, REL_TIMER, TP_OBJECT_TYPE_TIMER };
#define THREADPOOL_WORKER_TIMEOUT 60000
#define MAXLONGLONG INT64_MAX
static struct { int objcount, timers[2]; struct list abs_timers, rel_timers; } timerqueue;
struct threadpool_object {
    int type;
    struct { struct { ULONGLONG timeout; unsigned window_length; struct list timer_entry; } timer; } u;
};
static int64_t deadlines[2];
#define NtSetTimer(which, value, ...) (deadlines[which] = (value)->QuadPart)
#include "timers.inc"

static void test_timers(void)
{
    const int64_t now = 987654321;
    struct threadpool_object absolute = {.type = TP_OBJECT_TYPE_TIMER};
    struct threadpool_object relative = {.type = TP_OBJECT_TYPE_TIMER};
    timerqueue.timers[REL_TIMER] = REL_TIMER;
    list_init(&timerqueue.rel_timers);
    list_init(&timerqueue.abs_timers);
    timerqueue.objcount = 1;
    absolute.u.timer.timeout = now + 8000;
    list_add_tail(&timerqueue.abs_timers, &absolute.u.timer.timer_entry);
    update_timers(now);
    assert(deadlines[ABS_TIMER] == now + 8000);
    int64_t relative_due = deadlines[REL_TIMER], output;
    assert(relative_due == (PATCHED ? MAXLONGLONG : now - MAXLONGLONG));
    /* The server treats MAXLONGLONG as infinite. Otherwise its clock has
     * advanced by two ticks between preparing and receiving the request. */
    int overflow = relative_due < 0 && __builtin_sub_overflow(relative_due, now + 2, &output);
    assert(overflow == !PATCHED);
    timerqueue.objcount++;
    list_add_tail(&timerqueue.rel_timers, &relative.u.timer.timer_entry);
    relative.u.timer.timeout = now + 7500;
    update_timers(now);
    assert(deadlines[REL_TIMER] == -7500);
    update_timers(now + 7500);
    assert(!deadlines[REL_TIMER]);
    list_remove(&relative.u.timer.timer_entry);
    list_remove(&absolute.u.timer.timer_entry);
    timerqueue.objcount = 0;
    update_timers(now);
    assert(deadlines[REL_TIMER] == -600000000 && deadlines[ABS_TIMER] == MAXLONGLONG);
}

typedef wchar_t WCHAR;
typedef size_t SIZE_T;
#define lstrlenW wcslen
static int wcsnicmp(const WCHAR *a, const WCHAR *b, size_t n)
{
    for (size_t i = 0; i < n; ++i) {
        if (towlower(a[i]) != towlower(b[i])) return 1;
        if (!a[i]) break;
    }
    return 0;
}
#define lstrcmpiW(a,b) wcsnicmp(a, b, wcslen(b)+1)
static int preserved;
#define MESSAGE(...) (++preserved)
static BOOL is_chromium_browser(const WCHAR *name) { return !!name; }
#include "browser.inc"
static void test_browser(void)
{
    const WCHAR *ipc = L"10001 12 C:/Steam/bin/cef/steamwebhelper.exe";
    assert(!!get_launcher_process_args(L"C:\\Game\\ZFGameBrowser.exe", L"10001 12") == !PATCHED);
    assert(!!get_launcher_process_args(L"C:/game/zfgamebrowser.EXE", ipc) == !PATCHED);
    assert(get_launcher_process_args(L"OtherZFGameBrowser.exe", L""));
    assert(get_launcher_process_args(L"ZFGameBrowser.exe.bak", L""));
    assert(!get_launcher_process_args(L"Other.exe", L"--type=renderer"));
    assert(preserved == (PATCHED ? 2 : 0));
}

int main(void)
{
    test_surface();
    test_timers();
    test_browser();
    printf("%s: sends while owning USER=%d, idle timer and browser policy checks passed\n",
           PATCHED ? "patched" : "stock", invalid_sends);
    return 0;
}
