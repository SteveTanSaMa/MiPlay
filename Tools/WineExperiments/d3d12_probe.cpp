#include <cstdint>
#include <cstdio>
#include <cstring>
#include <windows.h>
#include <d3d12.h>

static bool succeeded(const char *operation, HRESULT result)
{
    std::printf("%s HRESULT=0x%08lx\n", operation, static_cast<unsigned long>(result));
    return SUCCEEDED(result);
}

int main()
{
    ID3D12Device *device = nullptr;
    if (!succeeded("D3D12CreateDevice", D3D12CreateDevice(nullptr, D3D_FEATURE_LEVEL_11_0, IID_PPV_ARGS(&device))))
        return 10;

    D3D12_COMMAND_QUEUE_DESC queue_desc{};
    queue_desc.Type = D3D12_COMMAND_LIST_TYPE_DIRECT;
    ID3D12CommandQueue *queue = nullptr;
    ID3D12CommandAllocator *allocator = nullptr;
    ID3D12GraphicsCommandList *list = nullptr;
    ID3D12Fence *fence = nullptr;
    if (!succeeded("CreateCommandQueue", device->CreateCommandQueue(&queue_desc, IID_PPV_ARGS(&queue))) ||
        !succeeded("CreateCommandAllocator", device->CreateCommandAllocator(D3D12_COMMAND_LIST_TYPE_DIRECT, IID_PPV_ARGS(&allocator))) ||
        !succeeded("CreateCommandList", device->CreateCommandList(0, D3D12_COMMAND_LIST_TYPE_DIRECT, allocator, nullptr, IID_PPV_ARGS(&list))) ||
        !succeeded("CreateFence", device->CreateFence(0, D3D12_FENCE_FLAG_NONE, IID_PPV_ARGS(&fence))))
        return 11;

    uint32_t payload[64];
    for (uint32_t index = 0; index < 64; ++index) payload[index] = (index * 27937u) ^ 0x1234abcdu;
    D3D12_RESOURCE_DESC buffer{};
    buffer.Dimension = D3D12_RESOURCE_DIMENSION_BUFFER;
    buffer.Width = sizeof(payload);
    buffer.Height = 1;
    buffer.DepthOrArraySize = 1;
    buffer.MipLevels = 1;
    buffer.SampleDesc.Count = 1;
    buffer.Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR;
    D3D12_HEAP_PROPERTIES heap{};
    heap.CreationNodeMask = heap.VisibleNodeMask = 1;
    heap.Type = D3D12_HEAP_TYPE_UPLOAD;
    ID3D12Resource *upload = nullptr;
    if (!succeeded("CreateUploadBuffer", device->CreateCommittedResource(&heap, D3D12_HEAP_FLAG_NONE, &buffer,
                   D3D12_RESOURCE_STATE_GENERIC_READ, nullptr, IID_PPV_ARGS(&upload))))
        return 12;
    heap.Type = D3D12_HEAP_TYPE_READBACK;
    ID3D12Resource *readback = nullptr;
    if (!succeeded("CreateReadbackBuffer", device->CreateCommittedResource(&heap, D3D12_HEAP_FLAG_NONE, &buffer,
                   D3D12_RESOURCE_STATE_COPY_DEST, nullptr, IID_PPV_ARGS(&readback))))
        return 13;

    const D3D12_RANGE empty{0, 0}, all{0, sizeof(payload)};
    void *bytes = nullptr;
    if (!succeeded("MapUpload", upload->Map(0, &empty, &bytes))) return 14;
    std::memcpy(bytes, payload, sizeof(payload));
    upload->Unmap(0, &all);
    list->CopyBufferRegion(readback, 0, upload, 0, sizeof(payload));
    if (!succeeded("CloseCommandList", list->Close())) return 15;
    ID3D12CommandList *lists[] = {list};
    queue->ExecuteCommandLists(1, lists);

    HANDLE completion = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    if (!completion ||
        !succeeded("Signal", queue->Signal(fence, 1)) ||
        !succeeded("SetEventOnCompletion", fence->SetEventOnCompletion(1, completion)) ||
        WaitForSingleObject(completion, 5000) != WAIT_OBJECT_0 || fence->GetCompletedValue() != 1)
        return 16;
    if (!succeeded("MapReadback", readback->Map(0, &all, &bytes))) return 17;
    const bool matches = std::memcmp(bytes, payload, sizeof(payload)) == 0;
    readback->Unmap(0, &empty);
    std::printf("GPU CopyBufferRegion readback sees %zu bytes, match=%s\n", sizeof(payload), matches ? "yes" : "no");

    CloseHandle(completion);
    list->Release();
    allocator->Release();
    upload->Release();
    readback->Release();
    fence->Release();
    queue->Release();
    device->Release();
    if (!matches) return 18;
    std::puts("D3D12_PROBE_DONE");
    return 0;
}
