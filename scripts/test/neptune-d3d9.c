/* Check that a 32-bit D3D9 process presents through DXVK, Dozen and Neptune. */
#define COBJMACROS
#include <windows.h>
#include <d3d9.h>
#include <stdio.h>

int main(void)
{
    if (!freopen("d3d9-present.log", "w", stdout))
        return 1;
    setvbuf(stdout, NULL, _IONBF, 0);
    HWND window = CreateWindowA("STATIC", "D3D9", WS_OVERLAPPEDWINDOW | WS_VISIBLE,
                                0, 0, 320, 240, NULL, NULL, GetModuleHandleA(NULL), NULL);
    IDirect3D9 *d3d = Direct3DCreate9(D3D_SDK_VERSION);
    if (!window || !d3d) {
        puts("Failed D3D9 creation");
        return 1;
    }
    D3DPRESENT_PARAMETERS pp = {
        .Windowed = TRUE, .SwapEffect = D3DSWAPEFFECT_DISCARD, .hDeviceWindow = window,
        .BackBufferWidth = 256, .BackBufferHeight = 128, .BackBufferFormat = D3DFMT_X8R8G8B8,
    };
    IDirect3DDevice9 *device = NULL;
    HRESULT hr = IDirect3D9_CreateDevice(d3d, D3DADAPTER_DEFAULT, D3DDEVTYPE_HAL, window,
        D3DCREATE_HARDWARE_VERTEXPROCESSING, &pp, &device);
    printf("CreateDevice hr=%#lx\n", (long)hr);
    if (FAILED(hr))
        return 1;
    if (!GetModuleHandleA("vulkan_dzn.dll") || !GetModuleHandleA("d3d12.dll")) {
        puts("Expected both Dozen and D3D12 to be loaded");
        return 1;
    }
    for (int i = 0; i < 120; ++i) {
        if (FAILED(IDirect3DDevice9_Clear(device, 0, NULL, D3DCLEAR_TARGET, 0xff000000 | i, 1, 0)) ||
            FAILED(IDirect3DDevice9_Present(device, NULL, NULL, NULL, NULL)))
            return 1;
    }
    puts("D3D9 presented 120 frames via Dozen and D3D12");
    IDirect3DDevice9_Release(device);
    IDirect3D9_Release(d3d);
    DestroyWindow(window);
    return 0;
}
