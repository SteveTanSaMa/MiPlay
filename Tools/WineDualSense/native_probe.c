/* Read the native Sony HID identity and test its matching WASAPI endpoint.
 * The optional signal is written only to channels 3/4 of that endpoint.
 */
#define COBJMACROS
#define WIN32_LEAN_AND_MEAN
#define _WIN32_WINNT 0x0601
#include <windows.h>
#include <initguid.h>
#include <audioclient.h>
#include <mmdeviceapi.h>
#include <propkey.h>
#include <devpkey.h>
#include <setupapi.h>
#include <hidsdi.h>
#include <hidpi.h>
#include <mmreg.h>
#include <math.h>
#include <stdio.h>
#include <string.h>

static BOOL find_sony_pad(GUID *container)
{
    GUID hid_guid;
    HDEVINFO set;
    BOOL found = FALSE;
    HidD_GetHidGuid(&hid_guid);
    set = SetupDiGetClassDevsW(&hid_guid, NULL, NULL, DIGCF_PRESENT | DIGCF_DEVICEINTERFACE);
    if (set == INVALID_HANDLE_VALUE) return FALSE;

    for (DWORD idx = 0; ; ++idx)
    {
        SP_DEVICE_INTERFACE_DATA iface = {.cbSize = sizeof(iface)};
        SP_DEVINFO_DATA info = {.cbSize = sizeof(info)};
        PSP_DEVICE_INTERFACE_DETAIL_DATA_W detail;
        DWORD size;
        HANDLE fd;
        HIDD_ATTRIBUTES attr = {.Size = sizeof(attr)};
        PHIDP_PREPARSED_DATA data;
        HIDP_CAPS caps;
        DEVPROPTYPE type;

        if (!SetupDiEnumDeviceInterfaces(set, NULL, &hid_guid, idx, &iface)) break;
        SetupDiGetDeviceInterfaceDetailW(set, &iface, NULL, 0, &size, NULL);
        if (!size || !(detail = calloc(1, size))) continue;
        detail->cbSize = sizeof(*detail);
        if (!SetupDiGetDeviceInterfaceDetailW(set, &iface, detail, size, NULL, &info))
        {
            free(detail);
            continue;
        }
        fd = CreateFileW(detail->DevicePath, 0, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL, OPEN_EXISTING, 0, NULL);
        free(detail);
        if (fd == INVALID_HANDLE_VALUE) continue;
        if (!HidD_GetAttributes(fd, &attr) || attr.VendorID != 0x054c || attr.ProductID != 0x0ce6 ||
            !HidD_GetPreparsedData(fd, &data))
        {
            CloseHandle(fd);
            continue;
        }
        NTSTATUS status = HidP_GetCaps(data, &caps);
        HidD_FreePreparsedData(data);
        CloseHandle(fd);
        if (status != HIDP_STATUS_SUCCESS || caps.UsagePage != 1 || caps.Usage != 5) continue;
        BOOL matched = SetupDiGetDevicePropertyW(set, &info, &DEVPKEY_Device_ContainerId,
                                                 &type, (BYTE *)container, sizeof(*container), NULL, 0) &&
                       type == DEVPROP_TYPE_GUID;
        printf("sony_hid vid=%04x pid=%04x input_bytes=%u output_bytes=%u matched_container=%u\n",
               attr.VendorID, attr.ProductID, caps.InputReportByteLength, caps.OutputReportByteLength,
               (unsigned int)matched);
        if (matched) { found = TRUE; break; }
    }
    SetupDiDestroyDeviceInfoList(set);
    return found;
}

static HRESULT play_haptics(IAudioClient *client, const WAVEFORMATEX *format)
{
    IAudioRenderClient *render = NULL;
    UINT32 capacity, padding, frames, written = 0;
    BYTE *buffer;
    HRESULT result;
    WORD tag = format->wFormatTag;
    if (tag == WAVE_FORMAT_EXTENSIBLE && format->cbSize >= 22)
        tag = ((const WAVEFORMATEXTENSIBLE *)format)->SubFormat.Data1;
    if (format->nChannels != 4 || !((tag == WAVE_FORMAT_IEEE_FLOAT && format->wBitsPerSample == 32) ||
                                    (tag == WAVE_FORMAT_PCM && format->wBitsPerSample == 16))) return E_INVALIDARG;
    if (FAILED(result = IAudioClient_Initialize(client, AUDCLNT_SHAREMODE_SHARED, 0, 500000, 0, format, NULL)) ||
        FAILED(result = IAudioClient_GetBufferSize(client, &capacity)) ||
        FAILED(result = IAudioClient_GetService(client, &IID_IAudioRenderClient, (void **)&render))) return result;
    if (FAILED(result = IAudioRenderClient_GetBuffer(render, capacity, &buffer)) ||
        FAILED(result = IAudioRenderClient_ReleaseBuffer(render, capacity, AUDCLNT_BUFFERFLAGS_SILENT)) ||
        FAILED(result = IAudioClient_Start(client))) goto done;

    printf("haptics_signal=two_pulses rear_channels_only\n");
    const UINT32 rate = format->nSamplesPerSec;
    const ULONGLONG deadline = GetTickCount64() + 5000;
    while (written < rate * 2)
    {
        if (GetTickCount64() >= deadline) { result = HRESULT_FROM_WIN32(ERROR_TIMEOUT); break; }
        if (FAILED(result = IAudioClient_GetCurrentPadding(client, &padding))) break;
        frames = capacity - padding;
        if (!frames) { Sleep(5); continue; }
        if (FAILED(result = IAudioRenderClient_GetBuffer(render, frames, &buffer))) break;
        memset(buffer, 0, frames * format->nBlockAlign);
        for (UINT32 i = 0; i < frames; ++i)
        {
            double time = (double)(written + i) / rate;
            double age = time - (time < 0.9 ? 0.20 : 0.95);
            if (age < 0 || age >= 0.37) continue;
            double gain = fmin(1, fmin(age, 0.37 - age) * 65) * 0.52;
            float level = (float)(gain * sin(2 * 3.141592653589793 * 130 * age));
            if (tag == WAVE_FORMAT_IEEE_FLOAT)
            {
                float *samples = (float *)(buffer + i * format->nBlockAlign);
                samples[2] = level;
                samples[3] = level;
            }
            else
            {
                short *samples = (short *)(buffer + i * format->nBlockAlign);
                samples[2] = (short)(level * 32767);
                samples[3] = samples[2];
            }
        }
        if (FAILED(result = IAudioRenderClient_ReleaseBuffer(render, frames, 0))) break;
        written += frames;
    }
    if (SUCCEEDED(result)) Sleep(100);
    IAudioClient_Stop(client);
    printf("haptics_frames_written=%u status=%08lx\n", written, (unsigned long)result);
done:
    IAudioRenderClient_Release(render);
    return result;
}

int main(int argc, char **argv)
{
    BOOL play = argc == 2 && !strcmp(argv[1], "--play");
    GUID hid_container;
    IMMDeviceEnumerator *enumerator = NULL;
    IMMDeviceCollection *endpoints = NULL;
    IMMDevice *device = NULL;
    IPropertyStore *store = NULL;
    IAudioClient *client = NULL;
    WAVEFORMATEX *format = NULL;
    PROPVARIANT container = {0};
    PROPERTYKEY key = {DEVPKEY_Device_ContainerId.fmtid, DEVPKEY_Device_ContainerId.pid};
    UINT count;
    int status = 2;
    HRESULT result;

    setvbuf(stdout, NULL, _IONBF, 0);
    if (argc != 1 && !play) return 64;
    if (!find_sony_pad(&hid_container)) { puts("sony_hid_container_not_found"); return 2; }
    if (FAILED(result = CoInitializeEx(NULL, COINIT_MULTITHREADED))) return 3;
    if (FAILED(result = CoCreateInstance(&CLSID_MMDeviceEnumerator, NULL, CLSCTX_INPROC_SERVER,
                                        &IID_IMMDeviceEnumerator, (void **)&enumerator)) ||
        FAILED(result = IMMDeviceEnumerator_EnumAudioEndpoints(enumerator, eRender, DEVICE_STATE_ACTIVE, &endpoints)) ||
        FAILED(result = IMMDeviceCollection_GetCount(endpoints, &count))) goto done;

    for (UINT i = 0; i < count; ++i)
    {
        if (SUCCEEDED(IMMDeviceCollection_Item(endpoints, i, &device)) &&
            SUCCEEDED(IMMDevice_OpenPropertyStore(device, STGM_READ, &store)) &&
            SUCCEEDED(IPropertyStore_GetValue(store, &key, &container)) &&
            container.vt == VT_CLSID && container.puuid && IsEqualGUID(container.puuid, &hid_container))
        {
            printf("haptics_endpoint_container_match=1\n");
            if (FAILED(result = IMMDevice_Activate(device, &IID_IAudioClient, CLSCTX_INPROC_SERVER,
                                                   NULL, (void **)&client)) ||
                FAILED(result = IAudioClient_GetMixFormat(client, &format))) goto done;
            printf("haptics_endpoint_channels=%u sample_rate=%lu sample_bits=%u\n",
                   format->nChannels, (unsigned long)format->nSamplesPerSec, format->wBitsPerSample);
            if (format->nChannels != 4) goto done;
            if (play && FAILED(result = play_haptics(client, format))) goto done;
            status = 0;
            goto done;
        }
        PropVariantClear(&container);
        if (store) { IPropertyStore_Release(store); store = NULL; }
        if (device) { IMMDevice_Release(device); device = NULL; }
    }
    puts("haptics_endpoint_container_match=0");
done:
    if (FAILED(result)) printf("probe_hresult=%08lx\n", (unsigned long)result);
    PropVariantClear(&container);
    CoTaskMemFree(format);
    if (client) IAudioClient_Release(client);
    if (store) IPropertyStore_Release(store);
    if (device) IMMDevice_Release(device);
    if (endpoints) IMMDeviceCollection_Release(endpoints);
    if (enumerator) IMMDeviceEnumerator_Release(enumerator);
    CoUninitialize();
    return status;
}
