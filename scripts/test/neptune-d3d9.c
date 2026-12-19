/* Check that a D3D9 process presents through DXVK, Dozen and Neptune. */
#define COBJMACROS
#include <windows.h>
#include <d3d9.h>
#include <stdio.h>

/* Draw a blue square twice, then overwrite just the first triangle in red. */
static int check_draw_state(IDirect3DDevice9 *device)
{
    const DWORD red = 0xffff0000, blue = 0xff0000ff;
    const DWORD rgb = D3DCOLORWRITEENABLE_RED | D3DCOLORWRITEENABLE_GREEN | D3DCOLORWRITEENABLE_BLUE;
    const struct { float x, y, z, w; DWORD color; } vertices[] = {
        { 0,  0, 0, 1, ~0u}, { 0, 24, 0, 1, ~0u},
        {24,  0, 0, 1, ~0u}, {24, 24, 0, 1, ~0u},
        /* Degenerate second list triangle. A stale strip would fill the square. */
        {24, 24, 0, 1, ~0u}, {24, 24, 0, 1, ~0u},
    };
    IDirect3DSurface9 *target = NULL, *copy = NULL;
    D3DSURFACE_DESC desc;
    D3DLOCKED_RECT rect;
    int status = 1;

#define CHECK(call) do { \
    HRESULT hr = (call); \
    if (FAILED(hr)) { \
        printf(#call " failed (%#lx)\n", (unsigned long)hr); \
        goto done; \
    } \
} while (0)
    CHECK(IDirect3DDevice9_GetRenderTarget(device, 0, &target));
    CHECK(IDirect3DSurface9_GetDesc(target, &desc));
    CHECK(IDirect3DDevice9_CreateOffscreenPlainSurface(device, desc.Width, desc.Height, desc.Format,
                                                       D3DPOOL_SYSTEMMEM, &copy, NULL));
    CHECK(IDirect3DDevice9_SetFVF(device, D3DFVF_XYZRHW | D3DFVF_DIFFUSE));
    CHECK(IDirect3DDevice9_SetRenderState(device, D3DRS_CULLMODE, D3DCULL_NONE));
    CHECK(IDirect3DDevice9_SetRenderState(device, D3DRS_ALPHABLENDENABLE, TRUE));
    CHECK(IDirect3DDevice9_SetRenderState(device, D3DRS_SRCBLEND, D3DBLEND_BLENDFACTOR));
    CHECK(IDirect3DDevice9_SetRenderState(device, D3DRS_DESTBLEND, D3DBLEND_ZERO));
    CHECK(IDirect3DDevice9_BeginScene(device));
    CHECK(IDirect3DDevice9_SetRenderState(device, D3DRS_BLENDFACTOR, blue));
    CHECK(IDirect3DDevice9_DrawPrimitiveUP(device, D3DPT_TRIANGLESTRIP, 2, vertices, sizeof(*vertices)));
    CHECK(IDirect3DDevice9_SetRenderState(device, D3DRS_COLORWRITEENABLE, rgb));
    CHECK(IDirect3DDevice9_DrawPrimitiveUP(device, D3DPT_TRIANGLESTRIP, 2, vertices, sizeof(*vertices)));
    CHECK(IDirect3DDevice9_SetRenderState(device, D3DRS_BLENDFACTOR, red));
    CHECK(IDirect3DDevice9_DrawPrimitiveUP(device, D3DPT_TRIANGLELIST, 2, vertices, sizeof(*vertices)));
    CHECK(IDirect3DDevice9_EndScene(device));
    CHECK(IDirect3DDevice9_GetRenderTargetData(device, target, copy));
    CHECK(IDirect3DSurface9_LockRect(copy, &rect, NULL, D3DLOCK_READONLY));
    DWORD first = ((DWORD *)((BYTE *)rect.pBits + 4 * rect.Pitch))[4];
    DWORD second = ((DWORD *)((BYTE *)rect.pBits + 18 * rect.Pitch))[18];
    CHECK(IDirect3DSurface9_UnlockRect(copy));
#undef CHECK
    printf("D3D9 triangle colors %#lx and %#lx\n", first, second);
    /* The X8R8G8B8 backbuffer leaves the high byte undefined. */
    status = (first & 0xffffff) != (red & 0xffffff) || (second & 0xffffff) != (blue & 0xffffff);
done:
    if (copy) IDirect3DSurface9_Release(copy);
    if (target) IDirect3DSurface9_Release(target);
    return status;
}

int main(void)
{
    if (!freopen("d3d9-present.log", "w", stdout))
        return 1;
    setvbuf(stdout, NULL, _IONBF, 0);
    if (GetModuleHandleA("vulkan-1.dll")) {
        puts("Vulkan loaded before Direct3DCreate9");
        return 1;
    }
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
    if (!GetModuleHandleA("steamac-gptk.dll") ||
        !GetModuleHandleA("vulkan_dzn.dll") || !GetModuleHandleA("d3d12.dll")) {
        puts("Expected both Dozen and D3D12 to be loaded");
        return 1;
    }
    if (check_draw_state(device))
        return 1;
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
