// clang -fsanitize=address,undefined test_standby.c -framework CoreAudio -framework AudioToolbox -framework CoreFoundation -o /tmp/test_standby
#include <AudioToolbox/AudioToolbox.h>
#include <assert.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <mach/mach_time.h>
#include <mach/mach.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>
#define BOOL int
typedef uint8_t BYTE;
typedef int16_t INT16;
typedef int32_t INT32;
typedef uint32_t UINT32;
#include "dualsense_bt.h"

static void exercise(const char *game, const char *model, int persistent)
{
    struct sockaddr_un addr = {.sun_family = AF_UNIX};
    struct mgf_unit stream = {.fd = -1};
    char uid[160], packet[4];
    memset(mgf_pads, 0, sizeof(mgf_pads));
    assert(!setenv("MIPLAY_GUI_GAME_EXECUTABLE", game, 1));
    assert(!mgf_refresh_socket_address(&stream));
    strcpy(uid, mgf_pads[0].uid);
    snprintf(addr.sun_path, sizeof(addr.sun_path), "%s/pad-01234567-%s-%s.sock",
             mgf_dir(), model, model);
    for (int attempt = 0; attempt < 2; attempt++)
    {
        int peer = socket(AF_UNIX, SOCK_DGRAM, 0);
        assert(peer >= 0 && !bind(peer, (struct sockaddr *)&addr, sizeof(addr)));
        mgf_scan();
        assert(mgf_pads[0].live && (!strcmp(uid, mgf_pads[0].uid)) == persistent);
        assert(mgf_pads[persistent].connected && mgf_pads[persistent].location == 0x01234567);
        stream.reconnect_after = 0;
        assert(mgf_send_haptics(&stream, "MGFH", 4) == 4);
        assert(recv(peer, packet, 4, MSG_DONTWAIT) == 4 && !memcmp(packet, "MGFH", 4));
        close(peer);
        assert(!unlink(addr.sun_path));
        mgf_scan();
        assert(mgf_pads[0].live && !strcmp(uid, mgf_pads[0].uid));
        assert(mgf_send_haptics(&stream, "MGFH", 4) < 0 && stream.fd == -1);
    }
}

static void exercise_capacity(int late)
{
    struct sockaddr_un addr[4] = {0};
    int peers[4];
    memset(mgf_pads, 0, sizeof(mgf_pads));
    assert(!setenv("MIPLAY_GUI_GAME_EXECUTABLE", "YuanShen.exe", 1));
    if (late) mgf_scan();
    for (int i = 0; i < 4; i++)
    {
        addr[i].sun_family = AF_UNIX;
        snprintf(addr[i].sun_path, sizeof(addr[i].sun_path), "%s/pad-%08x-0ce6-0ce6.sock",
                 mgf_dir(), i + 1);
        peers[i] = socket(AF_UNIX, SOCK_DGRAM, 0);
        assert(peers[i] >= 0 && !bind(peers[i], (struct sockaddr *)&addr[i], sizeof(addr[i])));
    }
    mgf_scan();
    assert((mgf_pads[0].location == MGF_PLACEHOLDER_LOCATION) == late);
    for (int i = 0; i < 4; i++)
    {
        assert(mgf_pads[i + late].connected);
        close(peers[i]);
        assert(!unlink(addr[i].sun_path));
    }
}

int main(void)
{
    char dir[] = "/tmp/miplay-pad-XXXXXX";
    assert(mkdtemp(dir) && !setenv("MIPLAY_DUALSENSE_DIR", dir, 1));
    exercise("Z:\\Game\\YuanShen.exe", "0ce6", 1);
    exercise("/Game/GenshinImpact.exe", "0df2", 1);
    exercise("ZenlessZoneZero.exe", "0ce6", 0);
    exercise_capacity(0);
    exercise_capacity(1);
    assert(!rmdir(dir));
    return 0;
}
