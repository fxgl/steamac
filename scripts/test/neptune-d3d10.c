/* DXVK's D3D10 clients need a private D3D11 implementation in front of Dozen. */
#define COBJMACROS
#include <windows.h>
#include <d3d10_1.h>
#include <stdio.h>

static int check_readback(ID3D10Device *device)
{
    D3D10_TEXTURE2D_DESC desc = {
        .Width = 16, .Height = 16, .MipLevels = 1, .ArraySize = 1,
        .Format = DXGI_FORMAT_R8G8B8A8_UNORM, .SampleDesc.Count = 1,
        .BindFlags = D3D10_BIND_RENDER_TARGET,
    };
    ID3D10Texture2D *target = NULL, *copy = NULL;
    ID3D10RenderTargetView *view = NULL;
    D3D10_MAPPED_TEXTURE2D map;
    const float red[] = { 1, 0, 0, 1 };
    int ok = 0;
    if (FAILED(ID3D10Device_CreateTexture2D(device, &desc, NULL, &target)) ||
        FAILED(ID3D10Device_CreateRenderTargetView(device, (ID3D10Resource *)target, NULL, &view)))
        goto done;
    desc.BindFlags = 0;
    desc.Usage = D3D10_USAGE_STAGING;
    desc.CPUAccessFlags = D3D10_CPU_ACCESS_READ;
    if (FAILED(ID3D10Device_CreateTexture2D(device, &desc, NULL, &copy)))
        goto done;
    ID3D10Device_ClearRenderTargetView(device, view, red);
    ID3D10Device_CopyResource(device, (ID3D10Resource *)copy, (ID3D10Resource *)target);
    if (FAILED(ID3D10Texture2D_Map(copy, 0, D3D10_MAP_READ, 0, &map)))
        goto done;
    ok = *(const DWORD *)map.pData == 0xff0000ff;
    ID3D10Texture2D_Unmap(copy, 0);
done:
    if (copy) ID3D10Texture2D_Release(copy);
    if (view) ID3D10RenderTargetView_Release(view);
    if (target) ID3D10Texture2D_Release(target);
    return ok;
}

int main(void)
{
    if (!freopen("d3d10-device.log", "w", stdout))
        return 1;
    setvbuf(stdout, NULL, _IONBF, 0);
    ID3D10Device *device = NULL;
    HRESULT hr = D3D10CreateDevice(NULL, D3D10_DRIVER_TYPE_HARDWARE, NULL, 0,
                                   D3D10_SDK_VERSION, &device);
    printf("D3D10 result %#lx\n", (unsigned long)hr);
    if (FAILED(hr) || !device)
        return 1;
    if (!check_readback(device))
        return 1;
    puts("D3D10 GPU readback passed");
    ID3D10Device_Release(device);

    ID3D10Device1 *device1 = NULL;
    hr = D3D10CreateDevice1(NULL, D3D10_DRIVER_TYPE_HARDWARE, NULL, 0,
                            D3D10_FEATURE_LEVEL_10_0, D3D10_1_SDK_VERSION, &device1);
    printf("D3D10.1 result %#lx\n", (unsigned long)hr);
    if (FAILED(hr) || !device1)
        return 1;
    if (!GetModuleHandleA("gptk-d3d11.dll") || !GetModuleHandleA("vulkan_dzn.dll") ||
        !GetModuleHandleA("steamac-gptk.dll"))
        return 1;
    puts("D3D10 and D3D10.1 devices created via Dozen");
    ID3D10Device1_Release(device1);
    return 0;
}
