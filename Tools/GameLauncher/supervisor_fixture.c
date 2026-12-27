/* Native test double for the Wine loader/server. It exercises the same libproc
 * image identity and detached-process lifetime without loading Wine or a game. */
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

static const char *const renderer_keys[] = {
    "DYLD_LIBRARY_PATH", "MIPLAY_VKD3D_LIBRARY_PATH", "VK_DRIVER_FILES",
    "VK_ICD_FILENAMES", "VKD3D_CONFIG_FILE", "DXVK_CONFIG_FILE",
    "MVK_CONFIG_LOG_LEVEL", "MallocSpaceEfficient", "GRAPHICS_BACKEND",
    "WFDXCOMPAT_RUNTIME_DIR", "D3DMETAL_RUNTIME_DIR", "D3DMETAL_UNIXLIB_DIR",
    "D3DMETAL_UPSCALER_PROFILE", "D3DM_VENDOR_ID", "D3DM_DEVICE_ID", "WINEUSYNC",
    "METALSHARP_CROSSARCHITECTURE", "WINELOADERNOEXEC", "WINE_4K_PAGES", "WINE_LINUXHOST",
    "CX_ALT_LOADER_SOCKET", "CX_X86_EMULATOR", "CX_GRAPHICS_BACKEND", "ACTIVE_GRAPHICS_BACKEND"
};

int main(int argc, char **argv) {
    if (argc == 2 && strcmp(argv[1], "--renderer-env") == 0) {
        for (size_t i = 0; i < sizeof(renderer_keys) / sizeof(renderer_keys[0]); ++i) {
            const char *value = getenv(renderer_keys[i]);
            printf("%s=%s\n", renderer_keys[i], value ? value : "<unset>");
        }
        return 0;
    }
    if (argc == 2 && (strcmp(argv[1], "-w") == 0 || strcmp(argv[1], "-k") == 0)) {
        if (getenv("MIPLAY_TEST_CHECK_RENDERER_WAITER")) {
            for (size_t i = 0; i < sizeof(renderer_keys) / sizeof(renderer_keys[0]); ++i) {
                if (getenv(renderer_keys[i])) return 78;
            }
            puts("renderer-waiter-clean");
        }
        char marker[4096];
        const char *prefix = getenv("WINEPREFIX");
        if (!prefix || snprintf(marker, sizeof(marker), "%s/stopped", prefix) >= (int)sizeof(marker)) return 64;
        if (strcmp(argv[1], "-k") == 0) {
            int fd = open(marker, O_WRONLY | O_CREAT, 0600);
            if (fd < 0) return 73;
            close(fd);
        } else {
            while (access(marker, F_OK) != 0) usleep(20000);
        }
        return 0;
    }
    if (argc == 5 && strcmp(argv[1], "--detach") == 0) {
        pid_t child = fork();
        if (child < 0) return 71;
        if (child > 0) return 0;
        setsid();
        const char *loader = getenv("MIPLAY_TEST_NAMED_LOADER");
        if (!loader) loader = argv[0];
        execl(loader, loader, argv[2], argv[3], argv[4], (char *)NULL);
        return 127;
    }
    if (argc != 4) return 64;
    int fd = open(argv[1], O_RDONLY);
    struct stat image;
    if (fd < 0 || fstat(fd, &image) != 0) return 66;
    void *mapped = mmap(NULL, (size_t)image.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
    if (mapped == MAP_FAILED) return 71;
    close(fd);
    const char *name = strrchr(argv[1], '/');
    if (!getenv("MIPLAY_TEST_NAMED_LOADER") || !strcmp(getprogname(), "wine")) setprogname(name ? name + 1 : argv[1]);
    usleep((useconds_t)(strtod(argv[2], NULL) * 1000000));
    return atoi(argv[3]);
}
