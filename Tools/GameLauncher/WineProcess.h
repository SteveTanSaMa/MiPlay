#ifndef MIPLAY_WINE_PROCESS_H
#define MIPLAY_WINE_PROCESS_H

#include <errno.h>
#include <libproc.h>
#include <limits.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/proc.h>
#include <sys/proc_info.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>

struct WineProcessIdentity {
    pid_t pid;
    uint64_t start_seconds;
    uint64_t start_microseconds;
};

static inline bool wine_process_exited(struct WineProcessIdentity identity) {
    struct proc_bsdinfo info;
    if (proc_pidinfo(identity.pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) == sizeof(info)) {
        return info.pbi_status == SZOMB || info.pbi_start_tvsec != identity.start_seconds ||
               info.pbi_start_tvusec != identity.start_microseconds;
    }
    return kill(identity.pid, 0) != 0 && errno == ESRCH;
}

static inline bool wine_same_file(const struct stat *left, const struct stat *right) {
    return left->st_dev == right->st_dev && left->st_ino == right->st_ino;
}

static inline bool wine_region_matches_file(const struct vinfo_stat *region, const struct stat *file) {
    return region->vst_dev == (uint32_t)file->st_dev && region->vst_ino == file->st_ino;
}

static inline int wine_process_maps_images(pid_t pid, const struct stat *loader, const struct stat *image) {
    uint64_t address = 0;
    struct proc_regionwithpathinfo region;
    bool maps_loader = false, maps_image = false;
    for (;;) {
        errno = 0;
        if (proc_pidinfo(pid, PROC_PIDREGIONPATHINFO, address, &region, sizeof(region)) != sizeof(region)) {
            // The kernel returns EINVAL at the end of this process's VM map.
            return errno == EINVAL && address != 0 ? 0 : -1;
        }
        const struct vinfo_stat *file = &region.prp_vip.vip_vi.vi_stat;
        maps_loader |= wine_region_matches_file(file, loader);
        maps_image |= wine_region_matches_file(file, image);
        if (maps_loader && maps_image) return 1;
        uint64_t next = region.prp_prinfo.pri_address + region.prp_prinfo.pri_size;
        if (next <= address) return -1;
        address = next;
    }
}

static inline bool wine_process_name_matches(const char *name, size_t capacity, const char *image_name) {
    if (strncasecmp(name, image_name, capacity) == 0) return true;
    size_t length = strlen(image_name);
    if (length <= 4 || strcasecmp(image_name + length - 4, ".exe") != 0) return false;
    length -= 4;
    return length < capacity && name[length] == '\0' && strncasecmp(name, image_name, length) == 0;
}

/* Return 1 for a match, 0 when no match was found, or -1 if the PID scan
 * was inconclusive. Wine's process title is only a filter. The per-prefix
 * runtime binds this scan to one loader vnode. Wine can exec a named hardlink
 * or symlink to it, so check the executable path's identity and its mapped
 * vnode along with the matching PE vnode. */
static inline int find_wine_process(const struct stat *loader, const char *image_name,
                                    const struct stat *image, const struct timeval *launched_at,
                                    struct WineProcessIdentity *match) {
    uid_t uid = geteuid();
    int estimate = proc_listpids(PROC_UID_ONLY, uid, NULL, 0);
    if (estimate <= 0 || estimate > INT_MAX / 2) return -1;
    int capacity = estimate * 2;
    pid_t *pids = malloc((size_t)capacity);
    if (!pids) return -1;

    int size = proc_listpids(PROC_UID_ONLY, uid, pids, capacity);
    int result = -1;
    if (size > 0 && size < capacity) {
        result = 0;
        for (size_t index = 0; index < (size_t)size / sizeof(*pids); ++index) {
            pid_t pid = pids[index];
            if (pid <= 0) continue;
            struct proc_bsdinfo info;
            if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != sizeof(info) ||
                info.pbi_uid != uid || info.pbi_status == SZOMB ||
                !wine_process_name_matches(info.pbi_name, sizeof(info.pbi_name), image_name)) continue;
            if (info.pbi_start_tvsec < (uint64_t)launched_at->tv_sec ||
                (info.pbi_start_tvsec == (uint64_t)launched_at->tv_sec &&
                 info.pbi_start_tvusec < (uint64_t)launched_at->tv_usec)) continue;

            struct WineProcessIdentity identity = {pid, info.pbi_start_tvsec, info.pbi_start_tvusec};
            char path[PROC_PIDPATHINFO_MAXSIZE];
            if (proc_pidpath(pid, path, sizeof(path)) <= 0) {
                result = -1;
                continue;
            }
            struct stat executable;
            if (stat(path, &executable) != 0) {
                result = -1;
                continue;
            }
            if (!wine_same_file(&executable, loader)) continue;
            int maps_images = wine_process_maps_images(pid, loader, image);
            if (maps_images < 0 || wine_process_exited(identity)) {
                result = -1;
                continue;
            }
            if (!maps_images) continue;
            *match = identity;
            result = 1;
            break;
        }
    }
    free(pids);
    return result;
}

#endif
