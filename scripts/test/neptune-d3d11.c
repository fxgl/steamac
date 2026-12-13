/* Confirm that D3D11 still reaches Neptune directly with Dozen installed. */
#define COBJMACROS
#include <windows.h>
#include <d3d11.h>
#include <stdio.h>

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

int main(void)
{
    if (!freopen("d3d11-device.log", "w", stdout))
        return 1;
    ID3D11Device *device = NULL;
    ID3D11DeviceContext *context = NULL;
    D3D_FEATURE_LEVEL level = 0;
    HRESULT hr = D3D11CreateDevice(NULL, D3D_DRIVER_TYPE_HARDWARE, NULL, 0, NULL, 0,
                                   D3D11_SDK_VERSION, &device, &level, &context);
    printf("D3D11 result %#lx, level %#x\n", (unsigned long)hr, level);
    int ok = 0;
    if (FAILED(hr) || !device || !context || !GetModuleHandleA("steamac-gptk.dll"))
        goto done;
    if (GetModuleHandleA("vulkan-1.dll") || GetModuleHandleA("vulkan_dzn.dll"))
        goto done;
    puts("D3D11 device created without Vulkan");
    ok = check_staging(device, context);
    printf("D3D11 large staging map %s\n", ok ? "passed" : "failed");
done:
    if (context) ID3D11DeviceContext_Release(context);
    if (device) ID3D11Device_Release(device);
    return ok ? 0 : 1;
}
