/* Verify the same DirectInput8 FindDevice call used by the game's HID arrival
 * handler, without acquiring any device or sending controller output.
 * --wait-arrival tests a real late connection; default replays its exact path
 * for a connected pad and compares with independent DirectInput enumeration.
 * x86_64-w64-mingw32-gcc -O2 -Wall dinput_hotplug_probe.c -o dinput_hotplug_probe.exe -ldinput8 -ldxguid -lhid -luser32 -luuid
 */
#define COBJMACROS
#define DIRECTINPUT_VERSION 0x0800
#include <windows.h>
#include <dinput.h>
#include <dbt.h>
#include <hidsdi.h>
#include <stdio.h>
#include <wchar.h>

static IDirectInput8W *input;
static GUID hid;
static int result = 2; /* no matching attached controller */
static const WCHAR *arrival_path;
static BOOL waiting;

static BOOL CALLBACK verify(const DIDEVICEINSTANCEW *instance, void *context)
{
    DIPROPGUIDANDPATH info = {.diph = {sizeof(info), sizeof(info.diph), 0, DIPH_DEVICE}};
    GUID found = GUID_NULL, sentinel = IID_IDirectInput8W;
    IDirectInputDevice8W *device;
    WCHAR missing[MAX_PATH];
    HRESULT hr;
    (void)context;

    if (instance->guidProduct.Data1 != MAKELONG(0x054c, 0x0ce6) &&
        instance->guidProduct.Data1 != MAKELONG(0x054c, 0x0df2)) return DIENUM_CONTINUE;
    if (FAILED(IDirectInput8_CreateDevice(input, &instance->guidInstance, &device, NULL))) return DIENUM_CONTINUE;
    hr = IDirectInputDevice8_GetProperty(device, DIPROP_GUIDANDPATH, &info.diph);
    IDirectInputDevice8_Release(device);
    if (FAILED(hr) || (arrival_path && _wcsicmp(arrival_path, info.wszPath))) return DIENUM_CONTINUE;
    hr = IDirectInput8_FindDevice(input, &hid, arrival_path ? arrival_path : info.wszPath, &found);
    if (FAILED(hr) || !IsEqualGUID(&instance->guidInstance, &found) ||
        FAILED(IDirectInput8_CreateDevice(input, &found, &device, NULL)))
    {
        printf("found_attached=1 matched_guid=0 hr=%#lx\n", hr);
        result = 1;
        return DIENUM_STOP;
    }
    IDirectInputDevice8_Release(device);
    /* Keep the VID/PID but name an interface that cannot be present. */
    swprintf(missing, MAX_PATH, L"\\\\?\\HID#VID_054C&PID_%04X#MiPlay-absent#{4d1e55b2-f16f-11cf-88cb-001111000030}",
             HIWORD(instance->guidProduct.Data1));
    hr = IDirectInput8_FindDevice(input, &hid, missing, &sentinel);
    result = FAILED(hr) && IsEqualGUID(&sentinel, &GUID_NULL) ? 0 : 1;
    printf("found_attached=1 matched_guid=1 created_device=1 rejected_absent=%d\n", result == 0);
    return DIENUM_STOP;
}

static LRESULT CALLBACK wndproc(HWND window, UINT msg, WPARAM wparam, LPARAM lparam)
{
    const DEV_BROADCAST_DEVICEINTERFACE_W *dev = (void *)lparam;
    if (waiting && msg == WM_DEVICECHANGE && wparam == DBT_DEVICEARRIVAL && dev &&
        dev->dbcc_devicetype == DBT_DEVTYP_DEVICEINTERFACE && IsEqualGUID(&dev->dbcc_classguid, &hid))
    {
        arrival_path = dev->dbcc_name;
        IDirectInput8_EnumDevices(input, DI8DEVCLASS_GAMECTRL, verify, NULL, DIEDFL_ATTACHEDONLY);
        arrival_path = NULL;
        if (result != 2) PostQuitMessage(0);
    }
    return DefWindowProcW(window, msg, wparam, lparam);
}

int main(int argc, char **argv)
{
    WNDCLASSW cls = {.lpfnWndProc = wndproc, .lpszClassName = L"MiPlayFindController", .hInstance = GetModuleHandleW(NULL)};
    DEV_BROADCAST_DEVICEINTERFACE_W filter = {.dbcc_size = sizeof(filter), .dbcc_devicetype = DBT_DEVTYP_DEVICEINTERFACE};
    HDEVNOTIFY notify;
    HWND window;
    MSG msg;

    waiting = argc == 2 && !strcmp(argv[1], "--wait-arrival");
    if (!GetEnvironmentVariableW(L"MIPLAY_DUALSENSE_DIR", NULL, 0) || (argc > 1 && !waiting)) return 3;
    HidD_GetHidGuid(&hid);
    if (FAILED(DirectInput8Create(cls.hInstance, DIRECTINPUT_VERSION, &IID_IDirectInput8W, (void **)&input, NULL))) return 3;
    if (!waiting) IDirectInput8_EnumDevices(input, DI8DEVCLASS_GAMECTRL, verify, NULL, DIEDFL_ATTACHEDONLY);
    else
    {
        filter.dbcc_classguid = hid;
        if (!RegisterClassW(&cls) ||
            !(window = CreateWindowW(cls.lpszClassName, L"", 0, 0, 0, 0, 0, HWND_MESSAGE, NULL, cls.hInstance, NULL)) ||
            !(notify = RegisterDeviceNotificationW(window, &filter, DEVICE_NOTIFY_WINDOW_HANDLE))) return 3;
        puts("waiting_for_hid_arrival"); fflush(stdout);
        if (!SetTimer(window, 1, 30000, NULL)) return 3;
        while (GetMessageW(&msg, NULL, 0, 0) > 0 && msg.message != WM_TIMER) DispatchMessageW(&msg);
        KillTimer(window, 1);
        UnregisterDeviceNotification(notify);
        DestroyWindow(window);
    }
    IDirectInput8_Release(input);
    if (result == 2) puts("no_matching_controller");
    return result;
}
