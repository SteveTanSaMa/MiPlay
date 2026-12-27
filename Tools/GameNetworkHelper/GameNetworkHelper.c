#include <CoreFoundation/CoreFoundation.h>
#include <Network/Network.h>
#include <SystemConfiguration/SystemConfiguration.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <mach-o/dyld.h>
#include <limits.h>
#include <math.h>
#include <os/log.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static volatile sig_atomic_t interrupted;
static char journalPath[PATH_MAX] = "/var/db/miplay-network-window.plist";
static char lockPath[PATH_MAX] = "/var/run/miplay-network-window.lock";
#ifdef MIPLAY_NETWORK_HELPER_TESTING
static char backendPath[PATH_MAX];
#endif

static double monotonicTime(void) {
    struct timespec value;
    clock_gettime(CLOCK_MONOTONIC, &value);
    return value.tv_sec + value.tv_nsec / 1e9;
}
static void pauseBriefly(void) {
    struct timespec value = { .tv_nsec = 50000000 };
    nanosleep(&value, NULL);
}
static void requestStop(int signal) { (void)signal; interrupted = 1; }
static bool stopRequested(const char *path) { return interrupted || access(path, F_OK) == 0; }
static void receipt(const char *event, bool success) {
    os_log_with_type(OS_LOG_DEFAULT, success ? OS_LOG_TYPE_DEFAULT : OS_LOG_TYPE_ERROR,
                     "MiPlay network helper %{public}s result=%{public}s", event, success ? "completed" : "failed");
}
static const char *pathStatusName(nw_path_status_t status) {
    switch (status) {
        case nw_path_status_unsatisfied: return "unsatisfied";
        case nw_path_status_satisfied: return "satisfied";
        case nw_path_status_satisfiable: return "satisfiable";
        default: return "unknown";
    }
}
static void preparationFailed(const char *reason, nw_path_status_t status, bool servicesDisabled) {
    os_log_error(OS_LOG_DEFAULT,
        "MiPlay network helper prepare result=failed reason=%{public}s path_status=%{public}s services_disabled=%{public}s",
        reason, pathStatusName(status), servicesDisabled ? "true" : "false");
}

static bool hasFirstFrame(const char *path) {
    if (!path) return false;
    int fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) return false;
    struct stat info;
    if (fstat(fd, &info) || !S_ISREG(info.st_mode) || info.st_size <= 0 || info.st_size > 256) {
        close(fd); return false;
    }
    char message[257];
    ssize_t count;
    do { count = read(fd, message, sizeof message - 1); } while (count < 0 && errno == EINTR);
    close(fd);
    if (count <= 0 || count != info.st_size) return false;
    message[count] = 0;
    long pid = 0;
    double presentedTime = 0;
    int consumed = 0;
    int fields = sscanf(message, "MIPLAY_FIRST_FRAME pid=%ld presented_time=%lf %n", &pid, &presentedTime, &consumed);
    return fields == 2 && pid > 0 && pid <= INT_MAX && isfinite(presentedTime) && presentedTime > 0 && consumed == count;
}

static CFMutableDictionaryRef readPlist(const char *path, bool secure) {
    int fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) return NULL;
    struct stat info;
    if (fstat(fd, &info) || !S_ISREG(info.st_mode) || info.st_size <= 0 || info.st_size > 1024 * 1024 ||
        (secure && (info.st_uid != geteuid() || (info.st_mode & 077) != 0))) {
        close(fd); errno = EINVAL; return NULL;
    }
    UInt8 *bytes = malloc((size_t)info.st_size);
    ssize_t count = bytes ? read(fd, bytes, (size_t)info.st_size) : -1;
    close(fd);
    if (count != info.st_size) { free(bytes); errno = EIO; return NULL; }
    CFDataRef data = CFDataCreateWithBytesNoCopy(NULL, bytes, count, kCFAllocatorMalloc);
    CFPropertyListRef parsed = CFPropertyListCreateWithData(NULL, data, kCFPropertyListMutableContainers, NULL, NULL);
    CFRelease(data);
    if (!parsed || CFGetTypeID(parsed) != CFDictionaryGetTypeID()) {
        if (parsed) CFRelease(parsed);
        errno = EINVAL; return NULL;
    }
    return (CFMutableDictionaryRef)parsed;
}
static bool writePlist(const char *path, CFDictionaryRef value) {
    CFDataRef data = CFPropertyListCreateData(NULL, value, kCFPropertyListBinaryFormat_v1_0, 0, NULL);
    if (!data) return false;
    char temporary[PATH_MAX];
    int length = snprintf(temporary, sizeof temporary, "%s.%d.tmp", path, getpid());
    int fd = length > 0 && length < PATH_MAX ? open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600) : -1;
    bool success = fd >= 0;
    CFIndex offset = 0;
    while (success && offset < CFDataGetLength(data)) {
        ssize_t count = write(fd, CFDataGetBytePtr(data) + offset, (size_t)(CFDataGetLength(data) - offset));
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) success = false;
        else offset += count;
    }
    if (success) success = fsync(fd) == 0;
    if (fd >= 0) close(fd);
    if (success) success = rename(temporary, path) == 0;
    if (success) {
        char parent[PATH_MAX];
        strlcpy(parent, path, sizeof parent);
        char *last = strrchr(parent, '/');
        if (last) *last = 0;
        int directory = last ? open(parent, O_RDONLY | O_DIRECTORY | O_CLOEXEC) : -1;
        success = directory >= 0 && fsync(directory) == 0;
        if (directory >= 0) close(directory);
    }
    if (!success) unlink(temporary);
    CFRelease(data);
    return success;
}
static bool typed(CFTypeRef value, CFTypeID type) { return value && CFGetTypeID(value) == type; }

#ifdef MIPLAY_NETWORK_HELPER_TESTING
static CFMutableDictionaryRef snapshotServices(void) {
    CFMutableDictionaryRef state = readPlist(backendPath, false);
    if (!state) return NULL;
    CFDictionaryRef services = CFDictionaryGetValue(state, CFSTR("Services"));
    CFStringRef location = CFDictionaryGetValue(state, CFSTR("Location"));
    if (!typed(services, CFDictionaryGetTypeID()) || !typed(location, CFStringGetTypeID())) { CFRelease(state); return NULL; }
    CFIndex count = CFDictionaryGetCount(services);
    const void **keys = calloc((size_t)count, sizeof(void *));
    const void **values = calloc((size_t)count, sizeof(void *));
    CFDictionaryGetKeysAndValues(services, keys, values);
    CFMutableArrayRef enabled = CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks);
    for (CFIndex i = 0; i < count; i++) if (values[i] == kCFBooleanTrue) CFArrayAppendValue(enabled, keys[i]);
    CFMutableDictionaryRef snapshot = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFDictionarySetValue(snapshot, CFSTR("Services"), enabled);
    CFDictionarySetValue(snapshot, CFSTR("Location"), location);
    CFStringRef cancelPath = CFDictionaryGetValue(state, CFSTR("CancelAfterSnapshot"));
    char marker[PATH_MAX];
    if (typed(cancelPath, CFStringGetTypeID()) && CFStringGetFileSystemRepresentation(cancelPath, marker, sizeof marker)) {
        int fd = open(marker, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
        if (fd >= 0) close(fd);
    }
    CFRelease(enabled); CFRelease(state); free(keys); free(values);
    return snapshot;
}
static bool setServices(CFArrayRef identifiers, bool enabled) {
    CFMutableDictionaryRef state = readPlist(backendPath, false);
    if (!state) return false;
    CFMutableDictionaryRef services = (CFMutableDictionaryRef)CFDictionaryGetValue(state, CFSTR("Services"));
    if (!enabled) {
        int64_t attempts = 0;
        CFNumberRef previous = CFDictionaryGetValue(state, CFSTR("DisableAttempts"));
        if (typed(previous, CFNumberGetTypeID())) CFNumberGetValue(previous, kCFNumberSInt64Type, &attempts);
        attempts++;
        CFNumberRef count = CFNumberCreate(NULL, kCFNumberSInt64Type, &attempts);
        CFDictionarySetValue(state, CFSTR("DisableAttempts"), count);
        CFRelease(count);
    }
    bool success = true;
    CFStringRef fail = CFDictionaryGetValue(state, CFSTR("FailDisable"));
    for (CFIndex i = 0; i < CFArrayGetCount(identifiers); i++) {
        CFStringRef identifier = CFArrayGetValueAtIndex(identifiers, i);
        if (!enabled && fail && CFEqual(identifier, fail)) { success = false; break; }
        if (CFDictionaryContainsKey(services, identifier)) CFDictionarySetValue(services, identifier, enabled ? kCFBooleanTrue : kCFBooleanFalse);
    }
    CFStringRef reenabled = CFDictionaryGetValue(state, CFSTR("ReenableAfterDisable"));
    if (!enabled && typed(reenabled, CFStringGetTypeID()) && CFDictionaryContainsKey(services, reenabled))
        CFDictionarySetValue(services, reenabled, kCFBooleanTrue);
    success = writePlist(backendPath, state) && success;
    CFRelease(state); return success;
}
static void releasePreparation(void) {}
static bool servicesAreDisabled(CFArrayRef identifiers) {
    CFMutableDictionaryRef state = readPlist(backendPath, false);
    if (!state) return false;
    CFDictionaryRef services = CFDictionaryGetValue(state, CFSTR("Services"));
    bool disabled = typed(services, CFDictionaryGetTypeID());
    for (CFIndex i = 0; disabled && i < CFArrayGetCount(identifiers); i++)
        disabled = CFDictionaryGetValue(services, CFArrayGetValueAtIndex(identifiers, i)) == kCFBooleanFalse;
    CFRelease(state); return disabled;
}
static double monitorStarted;
static bool startPathMonitor(void) {
    monitorStarted = monotonicTime();
    CFMutableDictionaryRef state = readPlist(backendPath, false);
    bool success = state && CFDictionaryGetValue(state, CFSTR("FailPathMonitor")) != kCFBooleanTrue;
    if (state) CFRelease(state);
    return success;
}
static nw_path_status_t observedPathStatus(void) {
    CFMutableDictionaryRef state = readPlist(backendPath, false);
    if (!state) return nw_path_status_invalid;
    double initiallyUnknown = 0;
    CFNumberRef delay = CFDictionaryGetValue(state, CFSTR("UnknownPathFor"));
    if (typed(delay, CFNumberGetTypeID())) CFNumberGetValue(delay, kCFNumberDoubleType, &initiallyUnknown);
    CFStringRef status = CFDictionaryGetValue(state, CFSTR("PathStatus"));
    nw_path_status_t result = nw_path_status_invalid;
    if (monotonicTime() - monitorStarted >= initiallyUnknown) {
        if (typed(status, CFStringGetTypeID())) {
            if (CFEqual(status, CFSTR("unsatisfied"))) result = nw_path_status_unsatisfied;
            else if (CFEqual(status, CFSTR("satisfied"))) result = nw_path_status_satisfied;
            else if (CFEqual(status, CFSTR("satisfiable"))) result = nw_path_status_satisfiable;
        } else result = CFDictionaryGetValue(state, CFSTR("ForceOnline")) == kCFBooleanTrue
            ? nw_path_status_satisfied : nw_path_status_unsatisfied;
    }
    CFRelease(state); return result;
}
static void stopPathMonitor(void) {}
#else
static SCPreferencesRef preparationPreferences;
static nw_path_monitor_t pathMonitor;
static dispatch_queue_t pathQueue;
static atomic_int pathStatus = nw_path_status_invalid;
static void stopPathMonitor(void) {
    if (pathMonitor) { nw_path_monitor_cancel(pathMonitor); nw_release(pathMonitor); pathMonitor = NULL; }
    if (pathQueue) { dispatch_release(pathQueue); pathQueue = NULL; }
}
static bool startPathMonitor(void) {
    atomic_store_explicit(&pathStatus, nw_path_status_invalid, memory_order_release);
    pathQueue = dispatch_queue_create("com.miplay.network-window.path", DISPATCH_QUEUE_SERIAL);
    pathMonitor = nw_path_monitor_create();
    if (!pathQueue || !pathMonitor) { stopPathMonitor(); return false; }
    nw_path_monitor_set_queue(pathMonitor, pathQueue);
    nw_path_monitor_set_update_handler(pathMonitor, ^(nw_path_t path) {
        atomic_store_explicit(&pathStatus, nw_path_get_status(path), memory_order_release);
    });
    nw_path_monitor_start(pathMonitor);
    return true;
}
static nw_path_status_t observedPathStatus(void) {
    return (nw_path_status_t)atomic_load_explicit(&pathStatus, memory_order_acquire);
}
static void releasePreparation(void) {
    if (!preparationPreferences) return;
    SCPreferencesUnlock(preparationPreferences);
    CFRelease(preparationPreferences);
    preparationPreferences = NULL;
}
static bool lockPreferences(SCPreferencesRef preferences) {
    double deadline = monotonicTime() + 2;
    do {
        if (SCPreferencesLock(preferences, false)) return true;
        pauseBriefly();
    } while (monotonicTime() < deadline);
    return false;
}
static CFMutableDictionaryRef snapshotServices(void) {
    SCPreferencesRef preferences = SCPreferencesCreate(NULL, CFSTR("MiPlay launch network window"), NULL);
    if (!preferences || !lockPreferences(preferences)) { if (preferences) CFRelease(preferences); return NULL; }
    SCNetworkSetRef location = SCNetworkSetCopyCurrent(preferences);
    CFArrayRef services = location ? SCNetworkSetCopyServices(location) : NULL;
    CFMutableArrayRef enabled = CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks);
    if (services) for (CFIndex i = 0; i < CFArrayGetCount(services); i++) {
        SCNetworkServiceRef service = (SCNetworkServiceRef)CFArrayGetValueAtIndex(services, i);
        if (SCNetworkServiceGetEnabled(service)) CFArrayAppendValue(enabled, SCNetworkServiceGetServiceID(service));
    }
    CFMutableDictionaryRef snapshot = NULL;
    if (services && location) {
        snapshot = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        CFDictionarySetValue(snapshot, CFSTR("Services"), enabled);
        CFDictionarySetValue(snapshot, CFSTR("Location"), SCNetworkSetGetSetID(location));
    }
    CFRelease(enabled); if (services) CFRelease(services); if (location) CFRelease(location);
    if (snapshot) preparationPreferences = preferences;
    else { SCPreferencesUnlock(preferences); CFRelease(preferences); }
    return snapshot;
}
static bool setServices(CFArrayRef identifiers, bool enabled) {
    SCPreferencesRef preferences = !enabled ? preparationPreferences : NULL;
    bool alreadyLocked = preferences != NULL;
    preparationPreferences = NULL;
    if (!preferences) preferences = SCPreferencesCreate(NULL, CFSTR("MiPlay launch network window"), NULL);
    if (!preferences || (!alreadyLocked && !lockPreferences(preferences))) { if (preferences) CFRelease(preferences); return false; }
    bool success = true;
    for (CFIndex i = 0; i < CFArrayGetCount(identifiers); i++) {
        SCNetworkServiceRef service = SCNetworkServiceCopy(preferences, CFArrayGetValueAtIndex(identifiers, i));
        if (!service) { if (!enabled) success = false; continue; }
        if (!SCNetworkServiceSetEnabled(service, enabled)) success = false;
        CFRelease(service);
    }
    if (success) success = SCPreferencesCommitChanges(preferences) && SCPreferencesApplyChanges(preferences);
    SCPreferencesUnlock(preferences); CFRelease(preferences);
    return success;
}
static bool servicesAreDisabled(CFArrayRef identifiers) {
    SCPreferencesRef preferences = SCPreferencesCreate(NULL, CFSTR("MiPlay network window confirmation"), NULL);
    if (!preferences) return false;
    bool disabled = true;
    for (CFIndex i = 0; disabled && i < CFArrayGetCount(identifiers); i++) {
        SCNetworkServiceRef service = SCNetworkServiceCopy(preferences, CFArrayGetValueAtIndex(identifiers, i));
        disabled = service && !SCNetworkServiceGetEnabled(service);
        if (service) CFRelease(service);
    }
    CFRelease(preferences); return disabled;
}
#endif

static bool validSnapshot(CFDictionaryRef snapshot) {
    CFArrayRef services = CFDictionaryGetValue(snapshot, CFSTR("Services"));
    if (!typed(services, CFArrayGetTypeID()) || !typed(CFDictionaryGetValue(snapshot, CFSTR("Location")), CFStringGetTypeID())) return false;
    for (CFIndex i = 0; i < CFArrayGetCount(services); i++)
        if (!typed(CFArrayGetValueAtIndex(services, i), CFStringGetTypeID())) return false;
    return true;
}
static bool ownerAlive(CFDictionaryRef snapshot) {
    int pid = 0;
    int64_t expectedStart = 0;
    CFNumberRef pidValue = CFDictionaryGetValue(snapshot, CFSTR("PID"));
    CFNumberRef startValue = CFDictionaryGetValue(snapshot, CFSTR("ProcessStart"));
    if (!typed(pidValue, CFNumberGetTypeID()) || !typed(startValue, CFNumberGetTypeID()) ||
        !CFNumberGetValue(pidValue, kCFNumberIntType, &pid) || !CFNumberGetValue(startValue, kCFNumberSInt64Type, &expectedStart) || pid <= 0) return true;
    struct proc_bsdinfo info;
    int count = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof info);
    return count == sizeof info && (int64_t)info.pbi_start_tvsec * 1000000 + (int64_t)info.pbi_start_tvusec == expectedStart;
}
static bool restore(CFDictionaryRef snapshot) {
    if (!validSnapshot(snapshot)) return false;
    double deadline = monotonicTime() + 5;
    do {
        if (setServices(CFDictionaryGetValue(snapshot, CFSTR("Services")), true)) {
            bool success = unlink(journalPath) == 0 || errno == ENOENT;
            receipt("restored", success); return success;
        }
        struct timespec delay = { .tv_nsec = 250000000 };
        nanosleep(&delay, NULL);
    } while (monotonicTime() < deadline);
    receipt("restore", false); return false;
}
static char hostsFilePath[PATH_MAX] = "/etc/hosts";
static const char *hostsMarkerBegin = "# >>> MiPlay HSR network window >>>";
static const char *hostsMarkerEnd = "# <<< MiPlay HSR network window <<<";
static bool hostsMode = false;
static const char *blockedHosts[4];
static int blockedHostCount = 0;

static bool allowedBlockHost(const char *host) {
    return host && (!strcmp(host, "globaldp-prod-cn01.bhsr.com") ||
                    !strcmp(host, "globaldp-prod-os01.starrails.com"));
}

static bool writeAll(int fd, const char *bytes, size_t length) {
    while (length) {
        ssize_t written = write(fd, bytes, length);
        if (written < 0 && errno == EINTR) continue;
        if (written <= 0) return false;
        bytes += written; length -= (size_t)written;
    }
    return true;
}

/* Rewrite /etc/hosts atomically, adding or removing our marked block. */
static bool rewriteHostsBlock(bool add) {
    int fd = open(hostsFilePath, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) return false;
    struct stat info;
    if (fstat(fd, &info) || !S_ISREG(info.st_mode) || info.st_size < 0 || info.st_size > 4 * 1024 * 1024) {
        close(fd); return false;
    }
    size_t size = (size_t)info.st_size;
    char *content = malloc(size + 1);
    if (!content) { close(fd); return false; }
    size_t offset = 0;
    while (offset < size) {
        ssize_t count = read(fd, content + offset, size - offset);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) break;
        offset += (size_t)count;
    }
    close(fd);
    if (offset != size) { free(content); return false; }
    content[size] = 0;

    size_t capacity = size + 4096;
    char *output = malloc(capacity);
    if (!output) { free(content); return false; }
    size_t used = 0;
    bool inBlock = false, foundBlock = false;
    char *line = content;
    while (*line) {
        char *end = strchr(line, '\n');
        size_t length = end ? (size_t)(end - line + 1) : strlen(line);
        bool isBegin = length >= strlen(hostsMarkerBegin) && !strncmp(line, hostsMarkerBegin, strlen(hostsMarkerBegin));
        bool isEnd = length >= strlen(hostsMarkerEnd) && !strncmp(line, hostsMarkerEnd, strlen(hostsMarkerEnd));
        if (isBegin) { inBlock = true; foundBlock = true; }
        else if (isEnd) { inBlock = false; foundBlock = true; }
        if (!inBlock && !isBegin && !isEnd) {
            if (used + length > capacity) { free(content); free(output); return false; }
            memcpy(output + used, line, length); used += length;
        }
        line += length;
    }
    if (add) {
        size_t needed = strlen(hostsMarkerBegin) + strlen(hostsMarkerEnd) + 2 + 256;
        if (used + needed > capacity) { free(content); free(output); return false; }
        used += (size_t)snprintf(output + used, capacity - used, "%s\n", hostsMarkerBegin);
        for (int i = 0; i < blockedHostCount; i++) {
            used += (size_t)snprintf(output + used, capacity - used, "0.0.0.0 %s\n", blockedHosts[i]);
        }
        used += (size_t)snprintf(output + used, capacity - used, "%s\n", hostsMarkerEnd);
    } else if (!foundBlock) {
        free(content); free(output); return true;
    }

    char temporary[PATH_MAX];
    if (snprintf(temporary, sizeof temporary, "%s.XXXXXX", hostsFilePath) >= (int)sizeof temporary) {
        free(content); free(output); return false;
    }
    int temporaryFD = mkstemp(temporary);
    if (temporaryFD < 0) { free(content); free(output); return false; }
    if (fchmod(temporaryFD, info.st_mode & 07777) ||
#ifndef MIPLAY_NETWORK_HELPER_TESTING
        fchown(temporaryFD, info.st_uid, info.st_gid) ||
#endif
        !writeAll(temporaryFD, output, used) || fsync(temporaryFD)) {
        close(temporaryFD); unlink(temporary); free(content); free(output); return false;
    }
    close(temporaryFD);
    if (rename(temporary, hostsFilePath)) { unlink(temporary); free(content); free(output); return false; }
    char directoryPath[PATH_MAX];
    strlcpy(directoryPath, hostsFilePath, sizeof directoryPath);
    char *slash = strrchr(directoryPath, '/');
    if (slash) *slash = 0;
    int directory = slash ? open(directoryPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC) : -1;
    if (directory >= 0) { fsync(directory); close(directory); }
    free(content); free(output);
    (void)foundBlock;
    return true;
}

static void runHostsWindow(int ready, double duration, const char *stopPath, const char *firstFramePath, double firstFrameDelay) {
    int lock = open(lockPath, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0600);
    struct stat info;
    if (lock < 0 || fstat(lock, &info) || !S_ISREG(info.st_mode) || info.st_uid != geteuid() ||
        flock(lock, LOCK_EX | LOCK_NB)) {
        preparationFailed("transaction_lock", nw_path_status_invalid, false);
        write(ready, "E", 1); _exit(1);
    }
    if (!blockedHostCount || stopRequested(stopPath)) {
        receipt("cancelled", true); write(ready, "E", 1); close(lock); _exit(1);
    }
    if (!rewriteHostsBlock(true)) {
        preparationFailed("hosts_write", nw_path_status_invalid, false);
        write(ready, "E", 1); close(lock); _exit(1);
    }
    receipt("offline", true);
    if (write(ready, "R", 1) != 1) interrupted = 1;
    close(ready);
    double deadline = monotonicTime() + duration;
    bool firstFrameObserved = false;
    while (!stopRequested(stopPath) && monotonicTime() < deadline) {
        if (!firstFrameObserved && hasFirstFrame(firstFramePath)) {
            firstFrameObserved = true;
            double frameDeadline = monotonicTime() + firstFrameDelay;
            if (frameDeadline < deadline) deadline = frameDeadline;
            receipt("first_frame", true);
            if (firstFrameDelay == 0) break;
        }
        pauseBriefly();
    }
    bool restored = rewriteHostsBlock(false);
    receipt(restored ? "restored" : "restore", restored);
    close(lock); _exit(restored ? 0 : 1);
}

static void runWindow(int ready, double duration, const char *stopPath, const char *firstFramePath, double firstFrameDelay) {
    if (hostsMode) {
        runHostsWindow(ready, duration, stopPath, firstFramePath, firstFrameDelay);
        return;
    }
    bool cancelledOnEntry = stopRequested(stopPath);
    int lock = open(lockPath, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0600);
    struct stat info;
    if (lock < 0 || fstat(lock, &info) || !S_ISREG(info.st_mode) || info.st_uid != geteuid() ||
        flock(lock, LOCK_EX | LOCK_NB)) {
        preparationFailed("transaction_lock", nw_path_status_invalid, false);
        write(ready, "E", 1); _exit(1);
    }
    CFMutableDictionaryRef old = readPlist(journalPath, true);
    if (old) {
        bool recovered = !ownerAlive(old) && restore(old);
        CFRelease(old);
        if (!recovered) {
            preparationFailed("stale_recovery", nw_path_status_invalid, false);
            write(ready, "E", 1); _exit(1);
        }
    } else if (errno != ENOENT) {
        preparationFailed("journal_read", nw_path_status_invalid, false);
        write(ready, "E", 1); _exit(1);
    }
    // A cancelled request must still recover an earlier crashed worker, but must
    // never begin a new offline window after late administrator authorization.
    if (cancelledOnEntry || stopRequested(stopPath)) {
        receipt("cancelled", true); write(ready, "E", 1); close(lock); _exit(1);
    }
    // This runs only in the freshly exec'd worker, never between fork and exec.
    if (!startPathMonitor()) {
        preparationFailed("path_monitor_start", nw_path_status_invalid, false);
        write(ready, "E", 1); close(lock); _exit(1);
    }
    CFMutableDictionaryRef snapshot = snapshotServices();
    struct proc_bsdinfo process;
    int64_t started;
    int pid = getpid();
    bool success = snapshot && validSnapshot(snapshot) &&
        proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &process, sizeof process) == sizeof process;
    const char *failureReason = "snapshot";
    if (success) {
        started = (int64_t)process.pbi_start_tvsec * 1000000 + (int64_t)process.pbi_start_tvusec;
        CFNumberRef pidValue = CFNumberCreate(NULL, kCFNumberIntType, &pid);
        CFNumberRef startValue = CFNumberCreate(NULL, kCFNumberSInt64Type, &started);
        CFDictionarySetValue(snapshot, CFSTR("PID"), pidValue);
        CFDictionarySetValue(snapshot, CFSTR("ProcessStart"), startValue);
        CFDateRef timestamp = CFDateCreate(NULL, CFAbsoluteTimeGetCurrent());
        CFDictionarySetValue(snapshot, CFSTR("StartedAt"), timestamp);
        CFRelease(pidValue); CFRelease(startValue); CFRelease(timestamp);
        failureReason = "journal_write";
        success = writePlist(journalPath, snapshot);
    }
    bool attemptedDisable = false;
    if (success && !stopRequested(stopPath)) {
        attemptedDisable = true;
        failureReason = "disable";
        success = setServices(CFDictionaryGetValue(snapshot, CFSTR("Services")), false);
    } else {
        if (success) failureReason = "cancelled";
        success = false;
    }
#ifdef MIPLAY_NETWORK_HELPER_TESTING
    const double settleDuration = 0.25;
#else
    const double settleDuration = 8;
#endif
    double deadline = monotonicTime() + settleDuration;
    nw_path_status_t lastPathStatus = nw_path_status_invalid;
    bool lastServicesDisabled = false;
    bool offline = false;
    while (success && !stopRequested(stopPath)) {
        lastPathStatus = observedPathStatus();
        lastServicesDisabled = servicesAreDisabled(CFDictionaryGetValue(snapshot, CFSTR("Services")));
        // Unknown and reconnect-on-demand are never proof of an offline state.
        // Observe the global path rather than reachability of a proxy TUN route.
        if (lastPathStatus == nw_path_status_unsatisfied && lastServicesDisabled) { offline = true; break; }
        if (monotonicTime() >= deadline) break;
        pauseBriefly();
    }
    if (success && (!offline || stopRequested(stopPath))) {
        failureReason = stopRequested(stopPath) ? "cancelled" : "offline_confirmation_timeout";
        success = false;
    }
    if (!success) {
        lastPathStatus = observedPathStatus();
        if (attemptedDisable) lastServicesDisabled = servicesAreDisabled(CFDictionaryGetValue(snapshot, CFSTR("Services")));
        preparationFailed(failureReason, lastPathStatus, lastServicesDisabled);
        stopPathMonitor();
        releasePreparation();
        if (snapshot && access(journalPath, F_OK) == 0) {
            if (attemptedDisable) restore(snapshot);
            else if (unlink(journalPath) != 0 && errno != ENOENT) receipt("cancel_cleanup", false);
        }
        if (snapshot) CFRelease(snapshot);
        close(lock);
        write(ready, "E", 1); _exit(1);
    }
    stopPathMonitor();
    receipt("offline", true);
    if (write(ready, "R", 1) != 1) interrupted = 1;
    close(ready);
    deadline = monotonicTime() + duration;
    bool firstFrameObserved = false;
    while (!stopRequested(stopPath) && monotonicTime() < deadline) {
        if (!firstFrameObserved && hasFirstFrame(firstFramePath)) {
            firstFrameObserved = true;
            double frameDeadline = monotonicTime() + firstFrameDelay;
            if (frameDeadline < deadline) deadline = frameDeadline;
            receipt("first_frame", true);
            if (firstFrameDelay == 0) break;
        }
        pauseBriefly();
    }
    bool restored = restore(snapshot);
    CFRelease(snapshot); close(lock); _exit(restored ? 0 : 1);
}
int main(int argc, char **argv) {
    double duration = 30;
    double firstFrameDelay = 0;
    const char *stopPath = NULL;
    const char *firstFramePath = NULL;
    int workerFD = -1;
#ifdef MIPLAY_NETWORK_HELPER_TESTING
    const char *testRoot = NULL;
#endif
    for (int i = 1; i < argc; i++) {
        const char *option = argv[i];
        if (++i >= argc) return 64;
        const char *argument = argv[i];
        if (!strcmp(option, "--duration")) {
            char *end; duration = strtod(argument, &end);
            if (end == argument || *end) return 64;
        } else if (!strcmp(option, "--first-frame-delay")) {
            char *end; firstFrameDelay = strtod(argument, &end);
            if (end == argument || *end) return 64;
        } else if (!strcmp(option, "--stop-path")) stopPath = argument;
        else if (!strcmp(option, "--first-frame-path")) firstFramePath = argument;
        else if (!strcmp(option, "--block-host")) {
            if (blockedHostCount >= (int)(sizeof blockedHosts / sizeof blockedHosts[0]) || !allowedBlockHost(argument)) return 64;
            blockedHosts[blockedHostCount++] = argument;
            hostsMode = true;
        }
        else if (!strcmp(option, "--worker-fd")) {
            char *end; long value = strtol(argument, &end, 10);
            if (end == argument || *end || value < 3 || value > INT_MAX) return 64;
            workerFD = (int)value;
        }
#ifdef MIPLAY_NETWORK_HELPER_TESTING
        else if (!strcmp(option, "--test-root")) testRoot = argument;
        else if (!strcmp(option, "--test-hosts")) {
            if (argument[0] != '/' || strlen(argument) >= PATH_MAX) return 64;
            strlcpy(hostsFilePath, argument, sizeof hostsFilePath);
        }
#endif
        else return 64;
    }
    if (!isfinite(duration) || duration <= 0 || duration > 120 ||
        !isfinite(firstFrameDelay) || firstFrameDelay < 0 || firstFrameDelay > 120) return 64;
    if (!stopPath || stopPath[0] != '/' || strlen(stopPath) >= PATH_MAX) return 64;
    if (firstFramePath && (firstFramePath[0] != '/' || strlen(firstFramePath) >= PATH_MAX)) return 64;
#ifdef MIPLAY_NETWORK_HELPER_TESTING
    if (!testRoot || testRoot[0] != '/' || strlen(testRoot) > PATH_MAX - 64) return 64;
    snprintf(backendPath, sizeof backendPath, "%s/backend.plist", testRoot);
    snprintf(journalPath, sizeof journalPath, "%s/journal.plist", testRoot);
    snprintf(lockPath, sizeof lockPath, "%s/lock", testRoot);
#else
    if (geteuid() != 0) { fprintf(stderr, "Administrator authorization required\n"); return 77; }
#endif
    if (workerFD >= 0) {
        struct stat channel;
        if (fstat(workerFD, &channel) || !S_ISFIFO(channel.st_mode)) return 64;
        signal(SIGTERM, requestStop); signal(SIGINT, requestStop); signal(SIGHUP, requestStop); signal(SIGPIPE, SIG_IGN);
        runWindow(workerFD, duration, stopPath, firstFramePath, firstFrameDelay);
    }
    char executable[PATH_MAX], fdArgument[32];
    uint32_t executableLength = sizeof executable;
    if (_NSGetExecutablePath(executable, &executableLength)) return 1;
    int channel[2];
    if (pipe(channel)) return 1;
    snprintf(fdArgument, sizeof fdArgument, "%d", channel[1]);
    char *arguments[argc + 3];
    for (int i = 0; i < argc; i++) arguments[i] = argv[i];
    arguments[0] = executable;
    arguments[argc] = "--worker-fd"; arguments[argc + 1] = fdArgument; arguments[argc + 2] = NULL;
    pid_t child = fork();
    if (child < 0) return 1;
    if (!child) {
        close(channel[0]); setsid();
        int null = open("/dev/null", O_RDWR);
        if (null >= 0) { dup2(null, 0); dup2(null, 1); dup2(null, 2); if (null > 2) close(null); }
        // CoreFoundation/SystemConfiguration require a fresh process after fork.
        execv(executable, arguments);
        _exit(1);
    }
    close(channel[1]);
    struct pollfd waiter = { .fd = channel[0], .events = POLLIN };
    char result = 'E';
    int waited = poll(&waiter, 1, 20000);
    bool ready = waited > 0 && read(channel[0], &result, 1) == 1 && result == 'R';
    close(channel[0]);
    if (ready) { puts("MIPLAY_OFFLINE_READY"); return 0; }
    kill(child, SIGTERM);
    double finish = monotonicTime() + 3;
    while (waitpid(child, NULL, WNOHANG) == 0 && monotonicTime() < finish) pauseBriefly();
    // A blocked system preference operation may finish later. The independent
    // worker keeps the recovery journal and retries restoration before exiting.
    fprintf(stderr, "Unable to confirm temporary offline state; restoration attempted\n");
    return 1;
}
