// D3D12 -> Neptune -> D3DMetal (#199). Verify the back buffer on the GPU path
// and exercise the separate, marked presentation pool both sides of ResizeBuffers.
#include <windows.h>
#include <d3d12.h>
#include <dxgi1_4.h>
#include <wrl/client.h>
#include <cstdio>

using Microsoft::WRL::ComPtr;
#define CHECK(call) do { HRESULT hr = (call); if (FAILED(hr)) { \
    printf("%s: %#lx\n", #call, (unsigned long)hr); return 1; } } while (0)

static int present(HWND window, HANDLE event)
{
    ComPtr<ID3D12Device> device;
    ComPtr<ID3D12CommandQueue> queue;
    ComPtr<ID3D12Fence> fence;
    ComPtr<IDXGIFactory2> factory;
    ComPtr<IDXGISwapChain1> chain;
    ComPtr<IDXGISwapChain3> swap;
    D3D12_COMMAND_QUEUE_DESC q{};
    CHECK(D3D12CreateDevice(nullptr, D3D_FEATURE_LEVEL_11_0, IID_PPV_ARGS(&device)));
    CHECK(device->CreateCommandQueue(&q, IID_PPV_ARGS(&queue)));
    CHECK(device->CreateFence(0, D3D12_FENCE_FLAG_NONE, IID_PPV_ARGS(&fence)));
    CHECK(CreateDXGIFactory2(0, IID_PPV_ARGS(&factory)));
    DXGI_SWAP_CHAIN_DESC1 desc{};
    desc.Width = 256; desc.Height = 128;
    desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    desc.SampleDesc.Count = 1;
    desc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
    desc.BufferCount = 2;
    desc.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;
    CHECK(factory->CreateSwapChainForHwnd(queue.Get(), window, &desc, nullptr, nullptr, &chain));
    CHECK(chain.As(&swap));

    ComPtr<ID3D12Resource> readback;
    D3D12_HEAP_PROPERTIES heap{};
    heap.Type = D3D12_HEAP_TYPE_READBACK;
    D3D12_RESOURCE_DESC buffer{};
    buffer.Dimension = D3D12_RESOURCE_DIMENSION_BUFFER;
    buffer.Width = D3D12_TEXTURE_DATA_PITCH_ALIGNMENT;
    buffer.Height = buffer.DepthOrArraySize = buffer.MipLevels = buffer.SampleDesc.Count = 1;
    buffer.Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR;
    CHECK(device->CreateCommittedResource(&heap, D3D12_HEAP_FLAG_NONE, &buffer,
        D3D12_RESOURCE_STATE_COPY_DEST, nullptr, IID_PPV_ARGS(&readback)));
    ComPtr<ID3D12DescriptorHeap> views;
    D3D12_DESCRIPTOR_HEAP_DESC hd{};
    hd.Type = D3D12_DESCRIPTOR_HEAP_TYPE_RTV;
    hd.NumDescriptors = 1;
    CHECK(device->CreateDescriptorHeap(&hd, IID_PPV_ARGS(&views)));
    auto rtv = views->GetCPUDescriptorHandleForHeapStart();
    const float colors[][4] = {{1,0,0,1}, {0,1,0,1}, {0,0,1,1}};
    for (unsigned i = 0; i < 12; ++i) {
        if (i == 6) {
            desc.Width = 192; desc.Height = 96;
            CHECK(swap->ResizeBuffers(2, desc.Width, desc.Height, desc.Format, 0));
        }
        ComPtr<ID3D12Resource> back;
        CHECK(swap->GetBuffer(swap->GetCurrentBackBufferIndex(), IID_PPV_ARGS(&back)));
        auto d = back->GetDesc();
        if (d.Width != desc.Width || d.Height != desc.Height || d.Format != desc.Format) {
            printf("frame %u: unexpected buffer %llux%u format=%u\n", i, d.Width, d.Height, d.Format);
            return 1;
        }
        device->CreateRenderTargetView(back.Get(), nullptr, rtv);
        ComPtr<ID3D12CommandAllocator> alloc;
        ComPtr<ID3D12GraphicsCommandList> list;
        constexpr auto direct = D3D12_COMMAND_LIST_TYPE_DIRECT;
        CHECK(device->CreateCommandAllocator(direct, IID_PPV_ARGS(&alloc)));
        CHECK(device->CreateCommandList(0, direct, alloc.Get(), nullptr, IID_PPV_ARGS(&list)));
        auto transition = [&](D3D12_RESOURCE_STATES from, D3D12_RESOURCE_STATES to) {
            D3D12_RESOURCE_BARRIER b{};
            b.Transition = {back.Get(), 0, from, to};
            list->ResourceBarrier(1, &b);
        };
        transition(D3D12_RESOURCE_STATE_PRESENT, D3D12_RESOURCE_STATE_RENDER_TARGET);
        list->ClearRenderTargetView(rtv, colors[i % 3], 0, nullptr);
        transition(D3D12_RESOURCE_STATE_RENDER_TARGET, D3D12_RESOURCE_STATE_COPY_SOURCE);
        D3D12_TEXTURE_COPY_LOCATION dst{}, src{};
        dst.pResource = readback.Get();
        dst.Type = D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT;
        dst.PlacedFootprint.Footprint = {desc.Format, 1, 1, 1, D3D12_TEXTURE_DATA_PITCH_ALIGNMENT};
        src.pResource = back.Get();
        src.Type = D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX;
        D3D12_BOX box = {0, 0, 0, 1, 1, 1};
        list->CopyTextureRegion(&dst, 0, 0, 0, &src, &box);
        transition(D3D12_RESOURCE_STATE_COPY_SOURCE, D3D12_RESOURCE_STATE_PRESENT);
        CHECK(list->Close());
        ID3D12CommandList *commands[] = {list.Get()};
        queue->ExecuteCommandLists(1, commands);
        CHECK(swap->Present(1, 0));
        CHECK(queue->Signal(fence.Get(), i + 1));
        CHECK(fence->SetEventOnCompletion(i + 1, event));
        if (WaitForSingleObject(event, 5000) != WAIT_OBJECT_0 || fence->GetCompletedValue() != i + 1) {
            printf("frame %u: fence at %llu\n", i, fence->GetCompletedValue());
            return 1;
        }
        D3D12_RANGE read = {0, 4}, none = {0, 0};
        void *mapped;
        CHECK(readback->Map(0, &read, &mapped));
        auto p = static_cast<unsigned char *>(mapped);
        bool correct = p[2 - i % 3] == 255 && p[3] == 255 && p[0] + p[1] + p[2] == 255;
        if (!correct) printf("frame %u: BGRA %u,%u,%u,%u\n", i, p[0], p[1], p[2], p[3]);
        readback->Unmap(0, &none);
        if (!correct) return 1;
    }
    puts("D3D12 BGRA presented 12 frames across resize");
    return 0;
}

int main()
{
    if (!freopen("bgra-present.log", "w", stdout)) return 1;
    setvbuf(stdout, nullptr, _IONBF, 0);
    if (!GetModuleHandleA("steamac-gptk.dll") || GetModuleHandleA("vulkan-1.dll")) {
        puts("Expected direct unified D3D12");
        return 1;
    }
    HWND window = CreateWindowA("STATIC", "BGRA", WS_POPUP | WS_VISIBLE, 0, 0, 256, 128,
                                nullptr, nullptr, GetModuleHandle(nullptr), nullptr);
    HANDLE event = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    if (!window || !event) return 1;
    int result = present(window, event);
    CloseHandle(event);
    DestroyWindow(window);
    return result;
}
