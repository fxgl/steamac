// Exercise the Intel adapter with Neptune's actual allocation flags (#199, #200).
// Use the pinned adapter's own COM, socket and lifetime helpers. No Wine or VM.
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <sys/mman.h>
#include <windows.h>
#include <d3d11_4.h>
#include <d3d12.h>
#include <dxgi1_2.h>
#include "d3dmetal_native.h"
#define T_TAG "shared-bgra"
#include "common/check.h"
#include "common/dx11.h"
#include "common/dx12.h"
#include "common/ipc.h"
#include "common/sentinel.h"
#include "common/util.h"

namespace {
struct Surface {
    UINT width, height;
    DXGI_FORMAT format;
    UINT flags;
};
constexpr auto bgra = DXGI_FORMAT_B8G8R8A8_UNORM;
constexpr auto srgb = DXGI_FORMAT_B8G8R8A8_UNORM_SRGB;
constexpr UINT legacy = D3D11_RESOURCE_MISC_SHARED;
constexpr UINT marked = legacy | DXN_MISC_LINEAR_EXPORT;
constexpr Surface cases11[] = {{256, 128, bgra, legacy}, {192, 96, bgra, marked},
                               {256, 128, bgra, marked}, {192, 96, bgra, legacy}};
constexpr Surface cases12[] = {{256, 128, bgra, 0}, {192, 96, bgra, 0},
                               {192, 96, srgb, 0}, {256, 128, srgb, 0}};
// Endpoints are unchanged by sRGB encoding. Every frame differs from its predecessor.
constexpr float colors[][4] = {{1,0,0,1}, {0,1,0,1}, {0,0,1,1}};
constexpr unsigned frames = 6;
struct Wire { dxn_shared_texture tex; dxn_shared_fence fence; };

bool send_handles(int fd, HANDLE tex, HANDLE fence) {
    if (!tex || !fence) return false;
    Wire wire;
    memcpy(&wire.tex, tex, sizeof(wire.tex));
    memcpy(&wire.fence, fence, sizeof(wire.fence));
    int fds[] = {wire.tex.fd, wire.fence.fd};
    return send_with_fds(fd, &wire, sizeof(wire), fds, 2);
}

bool ack(int fd, unsigned char frame) {
    unsigned char received;
    return read(fd, &received, 1) == 1 && received == frame;
}

// A class-wide vtable hook must not leak the flag onto unrelated private textures.
int descriptors(ID3D11Texture2D *tex, UINT expected) {
    Com<ID3D11Texture2D1> newer;
    CK(tex->QueryInterface(__uuidof(ID3D11Texture2D1), (void **)&newer), "Texture2D1");
    D3D11_TEXTURE2D_DESC base{}, alias{};
    D3D11_TEXTURE2D_DESC1 extended{};
    tex->GetDesc(&base);
    newer->GetDesc(&alias);
    newer->GetDesc1(&extended);
    if (base.MiscFlags != expected || alias.MiscFlags != expected || extended.MiscFlags != expected) {
        fprintf(stderr, "GetDesc/GetDesc/GetDesc1: %#x/%#x/%#x, expected %#x\n",
                base.MiscFlags, alias.MiscFlags, extended.MiscFlags, expected);
        return 1;
    }
    return 0;
}

int produce11(int fd) {
    Com<ID3D11Device> dev;
    Com<ID3D11DeviceContext> ctx;
    Com<ID3D11Device5> dev5;
    Com<ID3D11DeviceContext4> ctx4;
    CK(make_d3d11_device(dev, ctx, D3D11_CREATE_DEVICE_BGRA_SUPPORT), "device11");
    CK(dev->QueryInterface(__uuidof(ID3D11Device5), (void **)&dev5), "device5");
    CK(ctx->QueryInterface(__uuidof(ID3D11DeviceContext4), (void **)&ctx4), "context4");
    for (auto s : cases11) {
        D3D11_TEXTURE2D_DESC d{};
        d.Width = s.width; d.Height = s.height; d.Format = s.format;
        d.MipLevels = d.ArraySize = d.SampleDesc.Count = 1;
        d.BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;
        d.MiscFlags = s.flags;
        Com<ID3D11Texture2D> tex, control;
        CK(dev->CreateTexture2D(&d, nullptr, &tex), "shared texture");
        d.MiscFlags = 0;
        CK(dev->CreateTexture2D(&d, nullptr, &control), "private texture");
        if (descriptors(tex.ptr(), legacy) || descriptors(control.ptr(), 0)) return 1;
        Com<IDXGIResource> dxgi;
        CK(tex->QueryInterface(__uuidof(IDXGIResource), (void **)&dxgi), "DXGI resource");
        Com<ID3D11Fence> fence;
        CK(dev5->CreateFence(0, D3D11_FENCE_FLAG_SHARED, __uuidof(ID3D11Fence), (void **)&fence), "fence11");
        HANDLE th = nullptr, fh = nullptr;
        CK(dxgi->GetSharedHandle(&th), "legacy export");
        CK(fence->CreateSharedHandle(nullptr, 0, nullptr, &fh), "fence export");
        EXPECT(send_handles(fd, th, fh), "send11");
        EXPECT(dmn_shared_handle_close(fh) == DMN_SUCCESS, "close fence11"); // th is borrowed
        Com<ID3D11RenderTargetView> view;
        CK(dev->CreateRenderTargetView(tex.ptr(), nullptr, &view), "view");
        for (unsigned i = 0; i < frames; ++i) {
            ctx->ClearRenderTargetView(view.ptr(), colors[i % 3]);
            CK(ctx4->Signal(fence.ptr(), i + 1), "signal11");
            EXPECT(ack(fd, i), "peer did not confirm D3D11 pixels");
        }
        // No extra signal or Flush to make the final shared resource retire.
    }
    return 0;
}

int produce12(int fd) {
    Com<ID3D12Device> dev;
    Com<ID3D12CommandQueue> queue;
    CK(make_d3d12_device(dev), "device12");
    CK(make_d3d12_queue(dev.ptr(), queue), "queue");
    D3D12_HEAP_PROPERTIES heap{};
    heap.Type = D3D12_HEAP_TYPE_DEFAULT;
    auto flags = D3D12_HEAP_FLAGS(D3D12_HEAP_FLAG_SHARED | DXN_MISC_LINEAR_EXPORT);
    for (auto s : cases12) {
        D3D12_RESOURCE_DESC d{};
        d.Dimension = D3D12_RESOURCE_DIMENSION_TEXTURE2D;
        d.Width = s.width; d.Height = s.height; d.Format = s.format;
        d.MipLevels = d.DepthOrArraySize = d.SampleDesc.Count = 1;
        d.Flags = D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET;
        Com<ID3D12Resource> tex;
        CK(dev->CreateCommittedResource(&heap, flags, &d, D3D12_RESOURCE_STATE_COMMON, nullptr,
                                        __uuidof(ID3D12Resource), (void **)&tex), "presentation texture");
        Com<ID3D12Fence> fence;
        CK(dev->CreateFence(0, D3D12_FENCE_FLAG_SHARED, __uuidof(ID3D12Fence), (void **)&fence), "fence12");
        HANDLE th = nullptr, fh = nullptr;
        CK(dev->CreateSharedHandle(tex.ptr(), nullptr, 0, nullptr, &th), "texture export");
        CK(dev->CreateSharedHandle(fence.ptr(), nullptr, 0, nullptr, &fh), "fence export");
        EXPECT(send_handles(fd, th, fh), "send12");
        EXPECT(dmn_shared_handle_close(th) == DMN_SUCCESS && dmn_shared_handle_close(fh) == DMN_SUCCESS,
               "close handles12");
        Com<ID3D12DescriptorHeap> views;
        D3D12_DESCRIPTOR_HEAP_DESC hd{};
        hd.Type = D3D12_DESCRIPTOR_HEAP_TYPE_RTV; hd.NumDescriptors = 1;
        CK(dev->CreateDescriptorHeap(&hd, __uuidof(ID3D12DescriptorHeap), (void **)&views), "RTV heap");
        auto rtv = views->GetCPUDescriptorHandleForHeapStart();
        dev->CreateRenderTargetView(tex.ptr(), nullptr, rtv);
        Com<ID3D12CommandAllocator> alloc;
        Com<ID3D12GraphicsCommandList> list;
        constexpr auto direct = D3D12_COMMAND_LIST_TYPE_DIRECT;
        CK(dev->CreateCommandAllocator(direct, __uuidof(ID3D12CommandAllocator), (void **)&alloc), "allocator");
        CK(dev->CreateCommandList(0, direct, alloc.ptr(), nullptr, __uuidof(ID3D12GraphicsCommandList),
                                  (void **)&list), "list");
        for (unsigned i = 0; i < frames; ++i) {
            if (i) {
                CK(alloc->Reset(), "allocator reset");
                CK(list->Reset(alloc.ptr(), nullptr), "list reset");
            }
            D3D12_RESOURCE_BARRIER b{};
            b.Transition = {tex.ptr(), 0, D3D12_RESOURCE_STATE_COMMON, D3D12_RESOURCE_STATE_RENDER_TARGET};
            list->ResourceBarrier(1, &b);
            list->ClearRenderTargetView(rtv, colors[i % 3], 0, nullptr);
            b.Transition.StateBefore = D3D12_RESOURCE_STATE_RENDER_TARGET;
            b.Transition.StateAfter = D3D12_RESOURCE_STATE_COMMON;
            list->ResourceBarrier(1, &b);
            CK(list->Close(), "list close");
            ID3D12CommandList *commands[] = {list.ptr()};
            queue->ExecuteCommandLists(1, commands);
            CK(queue->Signal(fence.ptr(), i + 1), "signal12");
            EXPECT(ack(fd, i), "peer did not confirm D3D12 pixels");
        }
    }
    return 0;
}

template<class Fence>
int check_frames(int fd, const dxn_shared_texture &tex, Fence *fence) {
    auto pitch = tex.planes[0].pitch;
    EXPECT(tex.plane_count == 1 && !tex.planes[0].offset && pitch >= 4 * tex.meta.width &&
           pitch <= tex.size / tex.meta.height, "invalid committed texture layout");
    auto pixels = (const unsigned char *)mmap(nullptr, tex.size, PROT_READ, MAP_SHARED, tex.fd, 0);
    EXPECT(pixels != MAP_FAILED, "mmap");
    for (unsigned char i = 0; i < frames; ++i) {
        auto deadline = now_ms() + 5000;
        while (fence->GetCompletedValue() < i + 1u && now_ms() < deadline) sleep_ms(1);
        EXPECT(fence->GetCompletedValue() == i + 1u, "incorrect shared fence value");
        // Check the actual exported storage, not a local staging copy of the producer.
        for (unsigned y = 0; y < tex.meta.height; ++y) {
            auto row = pixels + y * pitch;
            for (unsigned x = 0; x < tex.meta.width; ++x) {
                auto p = row + x * 4;
                if (p[2 - i % 3] != 255 || p[3] != 255 || p[0] + p[1] + p[2] != 255) {
                    fprintf(stderr, "frame %u (%u,%u): BGRA %u,%u,%u,%u\n", i,x,y,p[0],p[1],p[2],p[3]);
                    return 1;
                }
            }
        }
        EXPECT(write(fd, &i, 1) == 1, "ack");
    }
    return munmap((void *)pixels, tex.size) != 0;
}

int consume(int fd, bool d11) {
    Com<ID3D11Device> dev11;
    Com<ID3D11DeviceContext> ctx;
    Com<ID3D11Device5> dev5;
    Com<ID3D12Device> dev12;
    if (d11) {
        CK(make_d3d11_device(dev11, ctx, D3D11_CREATE_DEVICE_BGRA_SUPPORT), "consumer11");
        CK(dev11->QueryInterface(__uuidof(ID3D11Device5), (void **)&dev5), "device5");
    } else {
        CK(make_d3d12_device(dev12), "consumer12");
    }
    for (auto s : d11 ? cases11 : cases12) {
        Wire w{};
        int fds[2];
        EXPECT(recv_with_fds(fd, &w, sizeof(w), fds, 2) && fds[0] >= 0 && fds[1] >= 0, "receive");
        w.tex.fd = fds[0]; w.fence.fd = fds[1];
        EXPECT(w.tex.magic == DXN_SHARED_TEXTURE_MAGIC && w.fence.magic == DXN_SHARED_FENCE_MAGIC &&
               w.tex.meta.width == s.width && w.tex.meta.height == s.height &&
               w.tex.meta.dxgi_format == s.format && (!d11 || w.tex.meta.misc_flags == s.flags),
               "wrong exported surface");
        TWatch *watch = t_watch_new();
        if (d11) {
            Com<ID3D11Texture2D> tex;
            Com<ID3D11Fence> fence;
            CK(dev11->OpenSharedResource(&w.tex, __uuidof(ID3D11Texture2D), (void **)&tex), "open11");
            CK(dev5->OpenSharedFence(&w.fence, __uuidof(ID3D11Fence), (void **)&fence), "open fence11");
            EXPECT(t_watch_plant_d3d11(watch, tex.ptr()) == T_PLANT_OK, "watch11");
            if (descriptors(tex.ptr(), legacy) || check_frames(fd, w.tex, fence.ptr())) return 1;
        } else {
            Com<ID3D12Resource> tex;
            Com<ID3D12Fence> fence;
            CK(dev12->OpenSharedHandle(&w.tex, __uuidof(ID3D12Resource), (void **)&tex), "open12");
            CK(dev12->OpenSharedHandle(&w.fence, __uuidof(ID3D12Fence), (void **)&fence), "open fence12");
            auto d = tex->GetDesc();
            EXPECT(d.Width == s.width && d.Height == s.height && d.Format == s.format, "imported texture");
            EXPECT(t_watch_plant_d3d12(watch, tex.ptr()) == T_PLANT_OK, "watch12");
            if (check_frames(fd, w.tex, fence.ptr())) return 1;
        }
        close(fds[0]); close(fds[1]);
        EXPECT(t_watch_wait(watch, 2000), "imported texture did not retire");
        delete watch;
        printf("%ux%u format=%u flags=%#x: %u frames and import retirement OK\n",
               s.width, s.height, s.format, s.flags, frames);
    }
    return 0;
}
} // namespace

int main(int argc, char **argv) {
    if (argc < 2 || (strcmp(argv[1], "11") && strcmp(argv[1], "12"))) return 2;
    alarm(30); // Bound both sides of the socket handshake, including driver stalls.
    bool d11 = !strcmp(argv[1], "11");
    if (argc == 3) return consume(atoi(argv[2]), d11);
    return run_exec_pair(T_TAG, argv[0], argv[1], d11 ? produce11 : produce12);
}
