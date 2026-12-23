/* Verify direct D3D11 through Neptune, with or without the extended payload. */
#define COBJMACROS
#define INITGUID
#include <windows.h>
#include <d3d11_3.h>
#include <stdio.h>
#include <string.h>

/* Exercise a map just beyond the 16 MiB pool, including the final partial page. */
static int check_staging(ID3D11Device *device, ID3D11DeviceContext *context)
{
    D3D11_BUFFER_DESC desc = {
        .ByteWidth = (17u << 20) + sizeof(DWORD),
        .Usage = D3D11_USAGE_STAGING,
        .CPUAccessFlags = D3D11_CPU_ACCESS_WRITE,
    };
    ID3D11Buffer *buffer = NULL, *copy = NULL;
    if (FAILED(ID3D11Device_CreateBuffer(device, &desc, NULL, &buffer)))
        return 0;

    ID3D11Resource *resource = (ID3D11Resource *)buffer;
    D3D11_MAPPED_SUBRESOURCE map;
    const UINT last = desc.ByteWidth / sizeof(DWORD) - 1;
    int ok = 0;
    if (FAILED(ID3D11DeviceContext_Map(context, resource, 0, D3D11_MAP_WRITE, 0, &map)))
        goto done;
    DWORD *words = map.pData;
    words[0] = 0x12345678;
    words[last] = 0x87654321;
    ID3D11DeviceContext_Unmap(context, resource, 0);
    desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    if (FAILED(ID3D11Device_CreateBuffer(device, &desc, NULL, &copy)))
        goto done;
    ID3D11DeviceContext_CopyResource(context, (ID3D11Resource *)copy, resource);
    if (FAILED(ID3D11DeviceContext_Map(context, (ID3D11Resource *)copy, 0, D3D11_MAP_READ, 0, &map)))
        goto done;
    words = map.pData;
    ok = words[0] == 0x12345678 && words[last] == 0x87654321;
    ID3D11DeviceContext_Unmap(context, (ID3D11Resource *)copy, 0);
done:
    if (copy) ID3D11Buffer_Release(copy);
    ID3D11Buffer_Release(buffer);
    return ok;
}

#define NPT_D3D11_MISC_LINEAR_EXPORT 0x40000000u

static const D3D11_TEXTURE2D_DESC bgra_desc = {
    .Width = 19,
    .Height = 7,
    .MipLevels = 1,
    .ArraySize = 1,
    .Format = DXGI_FORMAT_B8G8R8A8_UNORM,
    .SampleDesc = {1, 0},
    .Usage = D3D11_USAGE_DEFAULT,
    .BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE,
};

#define BGRA_DESC_MATCHES(d, flags, optional) \
    ((d).Width == bgra_desc.Width && (d).Height == bgra_desc.Height && \
     (d).MipLevels == bgra_desc.MipLevels && (d).ArraySize == bgra_desc.ArraySize && \
     (d).Format == bgra_desc.Format && (d).Usage == bgra_desc.Usage && \
     (d).BindFlags == bgra_desc.BindFlags && (d).CPUAccessFlags == 0 && \
     (d).SampleDesc.Count == 1 && (d).SampleDesc.Quality == 0 && \
     ((d).MiscFlags == (flags) || (d).MiscFlags == ((flags) | (optional))))

static int check_bgra_desc(ID3D11Texture2D *texture, UINT flags, UINT optional)
{
    D3D11_TEXTURE2D_DESC desc = {0};
    ID3D11Texture2D_GetDesc(texture, &desc);
    if (!BGRA_DESC_MATCHES(desc, flags, optional)) {
        printf("GetDesc mismatch (MiscFlags %#x, expected %#x)\n", desc.MiscFlags, flags);
        return 0;
    }

    ID3D11Texture2D1 *newer = NULL;
    HRESULT hr = ID3D11Texture2D_QueryInterface(texture, &IID_ID3D11Texture2D1, (void **)&newer);
    if (hr == E_NOINTERFACE) {
        puts("GetDesc1 unavailable");
        return 1;
    }
    if (FAILED(hr) || !newer) {
        printf("ID3D11Texture2D1 query failed: %#lx\n", (unsigned long)hr);
        return 0;
    }

    D3D11_TEXTURE2D_DESC1 desc1 = {0};
    ID3D11Texture2D1_GetDesc1(newer, &desc1);
    ID3D11Texture2D1_Release(newer);
    if (!BGRA_DESC_MATCHES(desc1, flags, optional)) {
        printf("GetDesc1 mismatch (MiscFlags %#x, expected %#x)\n", desc1.MiscFlags, flags);
        return 0;
    }
    return 1;
}

#undef BGRA_DESC_MATCHES

static int check_bgra_pixels(ID3D11DeviceContext *context, ID3D11Texture2D *texture,
                             ID3D11Texture2D *staging, BYTE green)
{
    /* ClearRenderTargetView takes RGBA; readback must contain BGRA bytes. */
    const BYTE expected[] = {0, green, 255, 255};
    ID3D11Resource *dst = (ID3D11Resource *)staging;
    ID3D11DeviceContext_CopyResource(context, dst, (ID3D11Resource *)texture);
    D3D11_MAPPED_SUBRESOURCE map;
    HRESULT hr = ID3D11DeviceContext_Map(context, dst, 0, D3D11_MAP_READ, 0, &map);
    if (FAILED(hr)) {
        printf("BGRA staging Map failed: %#lx\n", (unsigned long)hr);
        return 0;
    }

    int ok = map.pData && map.RowPitch >= bgra_desc.Width * sizeof(expected);
    if (!ok)
        printf("Invalid BGRA staging map (pitch %u)\n", map.RowPitch);
    for (UINT y = 0; ok && y < bgra_desc.Height; ++y) {
        const BYTE *row = (const BYTE *)map.pData + (size_t)y * map.RowPitch;
        for (UINT x = 0; x < bgra_desc.Width; ++x) {
            const BYTE *pixel = row + x * sizeof(expected);
            if (memcmp(pixel, expected, sizeof(expected))) {
                printf("BGRA pixel (%u, %u) = %u %u %u %u, expected 0 %u 255 255\n",
                       x, y, (unsigned)pixel[0], (unsigned)pixel[1],
                       (unsigned)pixel[2], (unsigned)pixel[3], (unsigned)green);
                ok = 0;
                break;
            }
        }
    }
    ID3D11DeviceContext_Unmap(context, dst, 0);
    return ok;
}

/* Neptune exports its presentation pool through virtio blobs. It must not
 * hand a native adapter pointer to either guest architecture. */
static int check_handle_policy(ID3D11Texture2D *texture)
{
    IDXGIResource *resource = NULL;
    HRESULT hr = ID3D11Texture2D_QueryInterface(texture, &IID_IDXGIResource, (void **)&resource);
    if (FAILED(hr) || !resource) {
        printf("BGRA IDXGIResource query failed: %#lx\n", (unsigned long)hr);
        return 0;
    }
    HANDLE handle = NULL;
    hr = IDXGIResource_GetSharedHandle(resource, &handle);
    IDXGIResource_Release(resource);
    if (hr != E_INVALIDARG || handle) {
        printf("Unexpected guest GetSharedHandle result: %#lx, %p\n", (unsigned long)hr, handle);
        return 0;
    }
    return 1;
}

static int check_bgra_case(ID3D11Device *device, ID3D11DeviceContext *context,
                           ID3D11Texture2D *staging, UINT misc, BYTE green)
{
    D3D11_TEXTURE2D_DESC desc = bgra_desc;
    desc.MiscFlags = misc;
    ID3D11Texture2D *texture = NULL;
    ID3D11RenderTargetView *rtv = NULL;
    int ok = 0;

    printf("Checking BGRA texture with MiscFlags %#x\n", misc);
    HRESULT hr = ID3D11Device_CreateTexture2D(device, &desc, NULL, &texture);
    if (FAILED(hr) || !texture) {
        printf("BGRA CreateTexture2D failed: %#lx\n", (unsigned long)hr);
        goto done;
    }
    /* Neptune may answer producer GetDesc from its original input cache.
     * The native peer test checks the adapter's public descriptors directly. */
    if (!check_bgra_desc(texture, misc & ~NPT_D3D11_MISC_LINEAR_EXPORT,
                         misc & NPT_D3D11_MISC_LINEAR_EXPORT))
        goto done;
    hr = ID3D11Device_CreateRenderTargetView(device, (ID3D11Resource *)texture, NULL, &rtv);
    if (FAILED(hr) || !rtv) {
        printf("BGRA CreateRenderTargetView failed: %#lx\n", (unsigned long)hr);
        goto done;
    }
    FLOAT clear[] = {1.0f, green / 255.0f, 0.0f, 1.0f};
    ID3D11DeviceContext_ClearRenderTargetView(context, rtv, clear);
    if (!check_bgra_pixels(context, texture, staging, green))
        goto done;

    ok = !misc || check_handle_policy(texture);
done:
    if (rtv) ID3D11RenderTargetView_Release(rtv);
    if (texture) ID3D11Texture2D_Release(texture);
    return ok;
}

static int check_legacy_bgra(ID3D11Device *device, ID3D11DeviceContext *context)
{
    D3D11_TEXTURE2D_DESC desc = bgra_desc;
    desc.Usage = D3D11_USAGE_STAGING;
    desc.BindFlags = 0;
    desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    ID3D11Texture2D *staging = NULL;
    HRESULT hr = ID3D11Device_CreateTexture2D(device, &desc, NULL, &staging);
    if (FAILED(hr) || !staging) {
        printf("BGRA staging texture creation failed: %#lx\n", (unsigned long)hr);
        return 0;
    }

    int ok = check_bgra_case(device, context, staging, D3D11_RESOURCE_MISC_SHARED, 64) &&
             check_bgra_case(device, context, staging,
                             D3D11_RESOURCE_MISC_SHARED | NPT_D3D11_MISC_LINEAR_EXPORT, 128) &&
             check_bgra_case(device, context, staging, 0, 192);
    ID3D11Texture2D_Release(staging);
    return ok;
}

static int check_present(IDXGISwapChain *chain, ID3D11Device *device, ID3D11DeviceContext *context)
{
    ID3D11Texture2D *back = NULL;
    ID3D11RenderTargetView *view = NULL;
    HRESULT hr = IDXGISwapChain_GetBuffer(chain, 0, &IID_ID3D11Texture2D, (void **)&back);
    if (SUCCEEDED(hr)) {
        hr = ID3D11Device_CreateRenderTargetView(device, (ID3D11Resource *)back, NULL, &view);
        ID3D11Texture2D_Release(back);
    }
    if (SUCCEEDED(hr)) {
        for (int i = 0; i < 6; ++i) {
            FLOAT color[] = {i % 2, 0, 1 - i % 2, 1};
            ID3D11DeviceContext_ClearRenderTargetView(context, view, color);
            hr = IDXGISwapChain_Present(chain, 1, 0);
            if (hr != S_OK) break;
        }
        ID3D11RenderTargetView_Release(view);
    }
    if (hr != S_OK) printf("D3D11 BGRA presentation failed: %#lx\n", (unsigned long)hr);
    return hr == S_OK;
}

int main(int argc, char **argv)
{
    BOOL unified = FALSE, legacy_bgra = FALSE;
    for (int i = 1; i < argc; ++i) {
        if (!unified && !strcmp(argv[i], "--unified"))
            unified = TRUE;
        else if (!legacy_bgra && !strcmp(argv[i], "--legacy-bgra"))
            legacy_bgra = TRUE;
        else {
            fputs("Usage: neptune-d3d11.exe [--unified] [--legacy-bgra]\n", stderr);
            return 1;
        }
    }
    if (!freopen("d3d11-device.log", "w", stdout))
        return 1;
    ID3D11Device *device = NULL;
    ID3D11DeviceContext *context = NULL;
    D3D_FEATURE_LEVEL level = 0;
    HWND window = NULL;
    IDXGISwapChain *chain = NULL;
    HRESULT hr;
    if (legacy_bgra) {
        window = CreateWindowA("STATIC", "BGRA", WS_POPUP | WS_VISIBLE, 0, 0, 256, 128,
                               NULL, NULL, GetModuleHandle(NULL), NULL);
        if (!window) {
            printf("BGRA window creation failed: %lu\n", GetLastError());
            return 1;
        }
        DXGI_SWAP_CHAIN_DESC desc = {
            .BufferDesc = {.Width = 256, .Height = 128, .Format = DXGI_FORMAT_B8G8R8A8_UNORM},
            .SampleDesc = {1, 0}, .BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT,
            .BufferCount = 2, .OutputWindow = window, .Windowed = TRUE,
            .SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD,
        };
        hr = D3D11CreateDeviceAndSwapChain(NULL, D3D_DRIVER_TYPE_HARDWARE, NULL, 0, NULL, 0,
                                          D3D11_SDK_VERSION, &desc, &chain, &device, &level, &context);
    } else {
        hr = D3D11CreateDevice(NULL, D3D_DRIVER_TYPE_HARDWARE, NULL, 0, NULL, 0,
                               D3D11_SDK_VERSION, &device, &level, &context);
    }
    printf("D3D11 result %#lx, level %#x\n", (unsigned long)hr, level);
    int ok = 0;
    if (FAILED(hr) || !device || !context)
        goto done;
    if (unified && !GetModuleHandleA("steamac-gptk.dll")) {
        puts("Expected the shared steamac-gptk.dll client");
        goto done;
    }
    if (GetModuleHandleA("vulkan-1.dll") || GetModuleHandleA("vulkan_dzn.dll")) {
        puts("Unexpected Vulkan driver in direct D3D11 probe");
        goto done;
    }
    puts("D3D11 device created without Vulkan");
    ok = check_staging(device, context);
    printf("D3D11 large staging map %s\n", ok ? "passed" : "failed");
    if (ok && legacy_bgra) {
        ok = chain && check_legacy_bgra(device, context) && check_present(chain, device, context);
        printf("D3D11 legacy BGRA %s\n", ok ? "passed" : "failed");
    }
done:
    if (chain) IDXGISwapChain_Release(chain);
    if (context) ID3D11DeviceContext_Release(context);
    if (device) ID3D11Device_Release(device);
    if (window) DestroyWindow(window);
    return ok ? 0 : 1;
}
