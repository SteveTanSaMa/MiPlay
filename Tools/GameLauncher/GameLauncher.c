//
//  GameLauncher.c
//  MiPlay
//
//  游戏 bundle 的后台入口：由 LaunchServices 启动，实际 Wine 游戏窗口持有 Dock 图标。
//  fork 后 exec 托管 runtime 的 wine，监控游戏本体并回收本次 Wine 会话。
//
//  用法：GameLauncher <wine 可执行文件> <程序> [参数...]
//  环境：MIPLAY_LAUNCH_LOG=输出日志路径  MIPLAY_LAUNCH_STATUS=退出状态路径  MIPLAY_LAUNCH_CWD=工作目录
//       MIPLAY_LAUNCH_PID_FILE / MIPLAY_LAUNCH_TOKEN=LaunchServices 会话握手（两者必须同时设置）
//       MIPLAY_ALLOWED_RUNTIME_VARIABLES=显式运行环境键，逗号分隔；空值清除所有受控继承键
//
//  构建（放入 MiPlay/Resources/GameLauncher）：
//    cc -O2 -arch arm64 -arch x86_64 -o MiPlay/Resources/GameLauncher Tools/GameLauncher/GameLauncher.c
//

#include <errno.h>
#include <ctype.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <mach-o/loader.h>
#include <sys/event.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include "WineProcess.h"

extern char **environ;

static bool vulkan_runtime_key(const char *key) {
    return strncmp(key, "VK_", sizeof("VK_") - 1) == 0 ||
           strncmp(key, "VKD3D_", sizeof("VKD3D_") - 1) == 0 ||
           strncmp(key, "DXVK_", sizeof("DXVK_") - 1) == 0 ||
           strncmp(key, "MVK_", sizeof("MVK_") - 1) == 0 ||
           strncmp(key, "MIPLAY_VKD3D_", sizeof("MIPLAY_VKD3D_") - 1) == 0;
}

static bool wineforge_runtime_key(const char *key) {
    return strcmp(key, "GRAPHICS_BACKEND") == 0 ||
           strncmp(key, "WFDXCOMPAT_", sizeof("WFDXCOMPAT_") - 1) == 0 ||
           strcmp(key, "WINEUSYNC") == 0;
}

static int proxy_runtime_key(const char *key) {
    return strcmp(key, "HTTP_PROXY") == 0 || strcmp(key, "HTTPS_PROXY") == 0 ||
           strcmp(key, "ALL_PROXY") == 0 || strcmp(key, "NO_PROXY") == 0 ||
           strcmp(key, "http_proxy") == 0 || strcmp(key, "https_proxy") == 0 ||
           strcmp(key, "all_proxy") == 0 || strcmp(key, "no_proxy") == 0 ||
           strcmp(key, "SOCKS_PROXY") == 0 || strcmp(key, "SOCKS5_PROXY") == 0 ||
           strcmp(key, "socks_proxy") == 0 || strcmp(key, "socks5_proxy") == 0;
}

/* These are loader-private state or selectors from unrelated launchers.
 * They are never part of the explicit LaunchServices variable list. In
 * particular, WINELOADERNOEXEC would skip MetalSharp's signed 4K re-exec. */
static bool inherited_loader_key(const char *key) {
    return !strcmp(key, "WINELOADERNOEXEC") || !strcmp(key, "WINE_4K_PAGES") ||
           !strcmp(key, "WINE_LINUXHOST") || !strcmp(key, "CX_ALT_LOADER_SOCKET") ||
           !strcmp(key, "CX_X86_EMULATOR") || !strcmp(key, "CX_GRAPHICS_BACKEND") ||
           !strcmp(key, "ACTIVE_GRAPHICS_BACKEND");
}

static int controlled_runtime_key(const char *key) {
    return strncmp(key, "MTL_", 4) == 0 || strncmp(key, "METAL_", 6) == 0 ||
           proxy_runtime_key(key) ||
           strncmp(key, "DYLD_", 5) == 0 || strncmp(key, "LSFGM_", 6) == 0 ||
           strncmp(key, "MIPLAY_LSFG_", 12) == 0 || strcmp(key, "DISABLE_LSFGM") == 0 ||
           strncmp(key, "DXMT_", 5) == 0 || wineforge_runtime_key(key) || vulkan_runtime_key(key) || strcmp(key, "MallocSpaceEfficient") == 0 ||
           strncmp(key, "D3DM", 4) == 0 || strcmp(key, "WINEDLLPATH") == 0 || strcmp(key, "WINEDLLPATH_PREPEND") == 0 ||
           strcmp(key, "CX_ACTIVE_GRAPHICS_BACKEND") == 0 ||
           strcmp(key, "CX_APPLEGPTK_LIBD3DSHARED_PATH") == 0 ||
           strcmp(key, "MIPLAY_GAME_EXECUTABLE") == 0 || strcmp(key, "MIPLAY_WAIT_WINESERVER") == 0 ||
           strcmp(key, "MIPLAY_DUALSENSE_DIR") == 0 || strcmp(key, "MIPLAY_FIRST_FRAME_PATH") == 0 ||
           strncmp(key, "MIPLAY_MEMORY_", sizeof("MIPLAY_MEMORY_") - 1) == 0 ||
           strncmp(key, "MIPLAY_GUI_GAME_", sizeof("MIPLAY_GUI_GAME_") - 1) == 0;
}

static int valid_runtime_key(const char *key) {
    size_t length = strlen(key);
    if (length == 0 || length > 255 || !controlled_runtime_key(key)) return 0;
    for (size_t index = 0; index < length; ++index) {
        unsigned char byte = (unsigned char)key[index];
        if (!((byte >= 'A' && byte <= 'Z') || (byte >= 'a' && byte <= 'z') ||
              (byte >= '0' && byte <= '9') || byte == '_')) return 0;
    }
    return 1;
}

static int allowed_runtime_key(const char *key, const char *allowed, const char *end) {
    for (const char *entry = allowed; entry < end; entry += strlen(entry) + 1) {
        if (strcmp(key, entry) == 0) return 1;
    }
    return 0;
}

/* LaunchServices adds inherited values even when OpenConfiguration omits
 * them. The caller lists only explicitly prepared diagnostic/injection keys.
 * Duplicate the marker before unsetenv, and fetch every other getenv pointer
 * only after this pass: mutations may invalidate prior environment pointers. */
static int sanitize_launch_services_environment(void) {
    const char *marker = getenv("MIPLAY_ALLOWED_RUNTIME_VARIABLES");
    if (!marker) return 0; /* Direct launches already use a complete environment. */
    size_t length = strlen(marker);
    if (length > 16384) return -1;
    char *allowed = strdup(marker);
    if (!allowed) return -1;
    const char *end = allowed + length;
    if (length) {
        char *entry = allowed;
        for (;;) {
            char *separator = strchr(entry, ',');
            if (separator) *separator = '\0';
            if (!valid_runtime_key(entry)) { free(allowed); return -1; }
            if (!separator) break;
            entry = separator + 1;
        }
    }
    for (size_t index = 0; environ[index];) {
        const char *entry = environ[index];
        const char *equal = strchr(entry, '=');
        if (!equal) { ++index; continue; }
        char *key = strndup(entry, (size_t)(equal - entry));
        if (!key) { free(allowed); return -1; }
        int remove = inherited_loader_key(key) ||
                     (controlled_runtime_key(key) && !allowed_runtime_key(key, allowed, end));
        int result = remove ? unsetenv(key) : 0;
        free(key);
        if (result != 0) { free(allowed); return -1; }
        if (remove) index = 0; else ++index;
    }
    free(allowed);
    return unsetenv("MIPLAY_ALLOWED_RUNTIME_VARIABLES");
}

static int write_all(int fd, const char *buffer, size_t length) {
    while (length) {
        ssize_t count = write(fd, buffer, length);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) return -1;
        buffer += count;
        length -= (size_t)count;
    }
    return 0;
}

static void publish_status(const char *path, int status) {
    if (!path || !*path) return;
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_NONBLOCK, 0644);
    if (fd < 0) return;
    struct stat file;
    if (fstat(fd, &file) == 0 && S_ISREG(file.st_mode)) {
        char buffer[64];
        int length = WIFSIGNALED(status)
            ? snprintf(buffer, sizeof(buffer), "signal:%d\n", WTERMSIG(status))
            : snprintf(buffer, sizeof(buffer), "exit:%d\n", WEXITSTATUS(status));
        if (length > 0) (void)write_all(fd, buffer, (size_t)length);
    }
    close(fd);
}

static int valid_token(const char *token) {
    if (!token || strlen(token) != 36) return 0;
    for (size_t index = 0; index < 36; ++index) {
        if (index == 8 || index == 13 || index == 18 || index == 23) {
            if (token[index] != '-') return 0;
        } else if (!isxdigit((unsigned char)token[index])) return 0;
    }
    return 1;
}

/* Publish our identity before starting any Wine process, then wait for MiPlay
 * to accept supervision. NSWorkspace may otherwise return Wine's registered
 * child PID instead of this helper. Without an acknowledgement no child runs,
 * so launch cancellation and fallback cannot leave an unowned Wine session. */
static int accept_supervision(void) {
    const char *path = getenv("MIPLAY_LAUNCH_PID_FILE");
    const char *token = getenv("MIPLAY_LAUNCH_TOKEN");
    if (!path && !token) return 0; /* Direct ProcessManager launch owns us already. */
    if (!path || path[0] != '/' || !valid_token(token)) return -1;

    char *temporary = NULL;
    char *acceptance = NULL;
    if (asprintf(&temporary, "%s.%ld.tmp", path, (long)getpid()) < 0) return -1;
    if (asprintf(&acceptance, "%s.accepted", path) < 0) { free(temporary); return -1; }
    int fd = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
    int result = -1;
    if (fd >= 0) {
        char receipt[128];
        int length = snprintf(receipt, sizeof(receipt), "v1:%s:%ld:%ld\n", token, (long)getpid(), (long)getpgrp());
        int written = length > 0 && (size_t)length < sizeof(receipt)
            ? write_all(fd, receipt, (size_t)length) : -1;
        int closed = close(fd);
        if (written == 0 && closed == 0 && rename(temporary, path) == 0) {
            struct timespec start, now;
            if (clock_gettime(CLOCK_MONOTONIC, &start) != 0) goto finished;
            for (;;) {
                int accepted = open(acceptance, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
                if (accepted >= 0) {
                    struct stat file;
                    char contents[64];
                    ssize_t count = -1;
                    if (fstat(accepted, &file) == 0 && S_ISREG(file.st_mode) && file.st_uid == getuid() && file.st_size == 37) {
                        do { count = read(accepted, contents, sizeof(contents)); } while (count < 0 && errno == EINTR);
                    }
                    close(accepted);
                    if (count == 37 && memcmp(contents, token, 36) == 0 && contents[36] == '\n') result = 0;
                    break; /* A malformed acceptance is a refusal, never a retry. */
                }
                if (errno != ENOENT) break;
                if (clock_gettime(CLOCK_MONOTONIC, &now) != 0 || now.tv_sec - start.tv_sec > 10 ||
                    (now.tv_sec - start.tv_sec == 10 && now.tv_nsec >= start.tv_nsec)) break;
                struct timespec delay = { .tv_sec = 0, .tv_nsec = 20000000 };
                while (nanosleep(&delay, &delay) != 0 && errno == EINTR) {}
            }
        }
    }
finished:
    unlink(temporary);
    unlink(acceptance);
    unlink(path);
    free(temporary);
    free(acceptance);
    return result;
}

/* Resource signatures, hashes and GPU preflight are Swift's responsibility. */
static bool thin_macho(const char *path, uint32_t filetype, cpu_type_t architecture) {
    struct mach_header_64 header;
    FILE *file = fopen(path, "rb");
    if (!file) return 0;
    bool ok = fread(&header, sizeof(header), 1, file) == 1 &&
             header.magic == MH_MAGIC_64 && header.cputype == architecture &&
             header.filetype == filetype;
    fclose(file);
    return ok;
}

static bool valid_moltenvk_directory(const char *directory) {
    struct stat metadata;
    if (directory[0] != '/' || strchr(directory, ':') ||
        lstat(directory, &metadata) != 0 || !S_ISDIR(metadata.st_mode)) return false;

    static const char library[] = "libMoltenVK.dylib";
    static const char *const aliases[] = { "libvulkan.dylib", "libvulkan.1.dylib" };
    char path[PATH_MAX];
    int length = snprintf(path, sizeof(path), "%s/%s", directory, library);
    if (length < 0 || (size_t)length >= sizeof(path) ||
        lstat(path, &metadata) != 0 || !S_ISREG(metadata.st_mode)) return false;

    for (size_t i = 0; i < sizeof(aliases) / sizeof(aliases[0]); ++i) {
        length = snprintf(path, sizeof(path), "%s/%s", directory, aliases[i]);
        if (length < 0 || (size_t)length >= sizeof(path)) return false;
        char target[sizeof(library)];
        if (readlink(path, target, sizeof(target)) != sizeof(library) - 1 ||
            memcmp(target, library, sizeof(library) - 1) != 0) return false;
    }
    return true;
}

static bool resolve_supervised_loader(const char *server, const char *entry, struct stat *loader) {
    const char *separator = strrchr(server, '/');
    if (!separator) return false;
    char path[PATH_MAX];
    int length = snprintf(path, sizeof(path), "%.*s/../lib/wine/x86_64-unix/wine",
                          (int)(separator - server), server);
    if (length > 0 && (size_t)length < sizeof(path) && stat(path, loader) == 0 && S_ISREG(loader->st_mode))
        return true;
    /* MetalSharp's bin/wine shell wrapper execs wine-launcher and the native loader. */
    length = snprintf(path, sizeof(path), "%.*s/../lib/wine/aarch64-unix/wine",
                      (int)(separator - server), server);
    if (length > 0 && (size_t)length < sizeof(path) && stat(path, loader) == 0 && S_ISREG(loader->st_mode))
        return true;
    /* This distribution exposes bin/wine as an alias to the ARM64 app loader.
     * Require both paths to resolve to the same executable before supervision. */
    struct stat entry_file;
    length = snprintf(path, sizeof(path), "%.*s/../lib/wine/aarch64-unix/wine.app/Contents/MacOS/wine",
                      (int)(separator - server), server);
    return length > 0 && (size_t)length < sizeof(path) && stat(path, loader) == 0 && S_ISREG(loader->st_mode) &&
           stat(entry, &entry_file) == 0 && wine_same_file(loader, &entry_file);
}

static void clear_renderer_environment_for_waiter(void) {
    for (size_t index = 0; environ[index];) {
        const char *entry = environ[index];
        const char *equal = strchr(entry, '=');
        if (!equal) { ++index; continue; }
        char *key = strndup(entry, (size_t)(equal - entry));
        if (!key) _exit(70);
        bool remove = strncmp(key, "DYLD_", 5) == 0 || strncmp(key, "LSFGM_", 6) == 0 ||
                      strncmp(key, "MIPLAY_LSFG_", 12) == 0 || vulkan_runtime_key(key) ||
                      wineforge_runtime_key(key) || inherited_loader_key(key) ||
                      strcmp(key, "METALSHARP_CROSSARCHITECTURE") == 0 || strncmp(key, "D3DM", 4) == 0 ||
                      strcmp(key, "CX_ACTIVE_GRAPHICS_BACKEND") == 0 ||
                      strcmp(key, "CX_APPLEGPTK_LIBD3DSHARED_PATH") == 0 ||
                      strcmp(key, "MallocSpaceEfficient") == 0;
        int result = remove ? unsetenv(key) : 0;
        free(key);
        if (result != 0) _exit(70);
        if (remove) index = 0; else ++index;
    }
}

static pid_t start_server_command(const char *server, const char *option) {
    pid_t child = fork();
    if (child == 0) {
        clear_renderer_environment_for_waiter();
        unsetenv("MIPLAY_LAUNCH_PID_FILE");
        unsetenv("MIPLAY_LAUNCH_TOKEN");
        execl(server, server, option, (char *)NULL);
        perror("GameLauncher: wineserver");
        _exit(127);
    }
    return child;
}

static pid_t wait_child(pid_t child, int *status, int options) {
    pid_t result;
    do { result = waitpid(child, status, options); } while (result < 0 && errno == EINTR);
    if (result < 0) *status = 70 << 8;
    return result;
}

static void pause_monitor(void) {
    struct timespec delay = { .tv_nsec = 200000000 };
    while (nanosleep(&delay, &delay) != 0 && errno == EINTR) {}
}

static int reap_after_shutdown(pid_t child) {
    int status;
    for (int attempt = 0; attempt < 25; ++attempt) {
        if (wait_child(child, &status, WNOHANG) != 0) return status;
        pause_monitor();
    }
    /* Only our direct child is signalled here. The game has already exited. */
    kill(child, SIGKILL);
    wait_child(child, &status, 0);
    return status;
}

static void read_game_exit(int queue, pid_t pid, int *status, bool *has_status) {
    struct kevent event;
    struct timespec immediately = {0};
    if (queue >= 0 && kevent(queue, NULL, 0, &event, 1, &immediately) == 1 &&
        event.ident == (uintptr_t)pid && (event.fflags & NOTE_EXITSTATUS)) {
        *status = (int)event.data;
        *has_status = true;
    }
}

static int supervise_game(pid_t child, const char *server, const struct stat *loader,
                          const char *image_name, const struct stat *image,
                          const struct timeval *launched_at) {
    int child_status = 70 << 8, game_status = 0, server_status = 0;
    bool has_game_status = false;
    struct WineProcessIdentity game = {0};
    pid_t waiter = 0;
    int quiet_polls = 0;
    int queue = kqueue();
    if (queue >= 0) fcntl(queue, F_SETFD, FD_CLOEXEC);

    for (;;) {
        if (child > 0 && wait_child(child, &child_status, WNOHANG) != 0) {
            child = 0;
            if (child_status == 0 || game.pid || quiet_polls) {
                waiter = start_server_command(server, "-w");
                if (waiter < 0) server_status = 70 << 8;
            }
        }

        if (game.pid) {
            read_game_exit(queue, game.pid, &game_status, &has_game_status);
            if (wine_process_exited(game)) {
                // Exit can race the first nonblocking kevent read. Drain once
                // more before discarding the identity so Steam's exit 0 cannot
                // replace the detached game's terminal status.
                read_game_exit(queue, game.pid, &game_status, &has_game_status);
                game.pid = 0;
                quiet_polls = 1;
            }
        }

        if (!game.pid) {
            int found = find_wine_process(loader, image_name, image, launched_at, &game);
            if (found > 0) {
                quiet_polls = 0;
                has_game_status = false;
                if (queue >= 0) {
                    struct kevent event;
                    EV_SET(&event, game.pid, EVFILT_PROC, EV_ADD | EV_ONESHOT, NOTE_EXIT | NOTE_EXITSTATUS, 0, NULL);
                    (void)kevent(queue, &event, 1, NULL, 0, NULL);
                }
            } else if (quiet_polls) {
                quiet_polls = found < 0 ? 1 : quiet_polls + 1;
                if (quiet_polls > 10) {
                    pid_t shutdown = start_server_command(server, "-k");
                    if (shutdown > 0) (void)reap_after_shutdown(shutdown);
                    if (child > 0) child_status = reap_after_shutdown(child);
                    if (waiter > 0) (void)reap_after_shutdown(waiter);
                    break;
                }
            }
        }

        if (waiter > 0 && wait_child(waiter, &server_status, WNOHANG) != 0) waiter = 0;
        if (!child && waiter <= 0 && !game.pid && !quiet_polls) break;
        pause_monitor();
    }
    if (queue >= 0) close(queue);
    if (has_game_status) return game_status;
    return child_status != 0 ? child_status : server_status;
}

int main(int argc, char *argv[]) {
    if (sanitize_launch_services_environment() != 0) {
        fprintf(stderr, "GameLauncher: invalid explicit runtime environment allowlist\n");
        return 78;
    }
    if (argc < 3) {
        fprintf(stderr, "GameLauncher: 参数不足（需要 wine 路径与程序参数）\n");
        return 64;
    }

    const char *relay = getenv("MIPLAY_LSFG_LIBRARY");
    if (relay && (!*relay || relay[0] != '/' || strchr(relay, ':') ||
                  !thin_macho(relay, MH_DYLIB, CPU_TYPE_X86_64) || !thin_macho(argv[1], MH_EXECUTE, CPU_TYPE_X86_64))) {
        fprintf(stderr, "GameLauncher: invalid LSFG relay or non-x86_64 target\n");
        return 78;
    }
    const char *renderer = getenv("MIPLAY_VKD3D_LIBRARY_PATH");
    char moltenvk_path[PATH_MAX] = {0};
    if (renderer && (strlcpy(moltenvk_path, renderer, sizeof(moltenvk_path)) >= sizeof(moltenvk_path) ||
                     !valid_moltenvk_directory(moltenvk_path) || !thin_macho(argv[1], MH_EXECUTE, CPU_TYPE_ARM64))) {
        fprintf(stderr, "GameLauncher: invalid VKD3D relay or non-ARM64 target\n");
        return 78;
    }

    const char *logPath = getenv("MIPLAY_LAUNCH_LOG");
    const char *statusPath = getenv("MIPLAY_LAUNCH_STATUS");
    const char *cwd = getenv("MIPLAY_LAUNCH_CWD");
    const char *server = getenv("MIPLAY_WAIT_WINESERVER");
    const char *game_image = getenv("MIPLAY_GAME_EXECUTABLE");

    /* 自成进程组：MiPlay 按组终止时不会遗留孤儿进程。 */
    if (setpgid(0, 0) != 0 && getpgrp() != getpid()) {
        perror("GameLauncher: process group");
        return 70;
    }
    if (accept_supervision() != 0) {
        fprintf(stderr, "GameLauncher: launch supervision was not accepted; Wine was not started\n");
        return 78;
    }

    struct timeval launched_at;
    struct stat image, loader;
    const char *image_name = game_image ? strrchr(game_image, '/') : NULL;
    bool supervise = false;
    if (server && *server && image_name && image_name[1])
        supervise = resolve_supervised_loader(server, argv[1], &loader) &&
                    stat(game_image, &image) == 0 && S_ISREG(image.st_mode) && gettimeofday(&launched_at, NULL) == 0;

    pid_t child = fork();
    if (child < 0) {
        perror("GameLauncher: fork");
        publish_status(statusPath, 70 << 8);
        return 70;
    }

    if (child == 0) {
        if (cwd && *cwd) {
            if (chdir(cwd) != 0) {
                perror("GameLauncher: chdir");
                _exit(72);
            }
        }
        if (logPath && *logPath) {
            /* 输出日志封顶：超过 64MB 时丢弃旧内容，避免调试通道洪泛写满磁盘。 */
            struct stat existing;
            if (stat(logPath, &existing) == 0 && existing.st_size > (64 * 1024 * 1024)) {
                unlink(logPath);
            }
            int fd = open(logPath, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_NONBLOCK, 0644);
            struct stat opened;
            if (fd < 0 || fstat(fd, &opened) != 0 || !S_ISREG(opened.st_mode) ||
                dup2(fd, STDOUT_FILENO) < 0 || dup2(fd, STDERR_FILENO) < 0) {
                perror("GameLauncher: log");
                _exit(73);
            }
            close(fd);
        }
        unsetenv("DYLD_INSERT_LIBRARIES");
        if (relay && setenv("DYLD_INSERT_LIBRARIES", relay, 1) != 0) {
            perror("GameLauncher: LSFG relay");
            _exit(78);
        }
        unsetenv("MIPLAY_LSFG_LIBRARY");
        // DYLD affects startup before main. Keep the relay inert until this
        // child execs the checked ARM64 Wine target.
        if (unsetenv("DYLD_LIBRARY_PATH") != 0 ||
            (moltenvk_path[0] && setenv("DYLD_LIBRARY_PATH", moltenvk_path, 1) != 0)) {
            perror("GameLauncher: VKD3D relay");
            _exit(78);
        }
        unsetenv("MIPLAY_VKD3D_LIBRARY_PATH");
        unsetenv("MIPLAY_LAUNCH_PID_FILE");
        unsetenv("MIPLAY_LAUNCH_TOKEN");
        unsetenv("MIPLAY_GAME_EXECUTABLE");
        unsetenv("MIPLAY_WAIT_WINESERVER");
        execv(argv[1], &argv[1]);
        perror("GameLauncher: execv");
        _exit(127);
    }

    int status;
    if (supervise) {
        status = supervise_game(child, server, &loader, image_name + 1, &image, &launched_at);
    } else {
        wait_child(child, &status, 0);
        /* Some launchers return before the game starts. In the absence of an
         * identified game process, keep the Wine server lifetime boundary. */
        if (server && *server && status == 0) {
            pid_t waiter = start_server_command(server, "-w");
            if (waiter < 0) status = 70 << 8;
            else wait_child(waiter, &status, 0);
        }
    }

    publish_status(statusPath, status);

    return WIFSIGNALED(status) ? 128 + WTERMSIG(status) : WEXITSTATUS(status);
}
