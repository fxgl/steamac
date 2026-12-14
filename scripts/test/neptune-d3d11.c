/* Confirm that D3D11 still reaches Neptune directly with Dozen installed. */
#define COBJMACROS
#include <windows.h>
#include <d3d11.h>
#include <stdio.h>

int main(void)
{
    if (!freopen("d3d11-device.log", "w", stdout))
        return 1;
    ID3D11Device *device = NULL;
    D3D_FEATURE_LEVEL level = 0;
    HRESULT hr = D3D11CreateDevice(NULL, D3D_DRIVER_TYPE_HARDWARE, NULL, 0, NULL, 0,
                                   D3D11_SDK_VERSION, &device, &level, NULL);
    printf("D3D11 result %#lx, level %#x\n", (unsigned long)hr, level);
    if (FAILED(hr) || !device || !GetModuleHandleA("steamac-gptk.dll"))
        return 1;
    if (GetModuleHandleA("vulkan-1.dll") || GetModuleHandleA("vulkan_dzn.dll"))
        return 1;
    puts("D3D11 device created without Vulkan");
    ID3D11Device_Release(device);
    return 0;
}
